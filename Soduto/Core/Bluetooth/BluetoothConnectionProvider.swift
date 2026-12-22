//
//  BluetoothConnectionProvider.swift
//  Soduto
//
//  Created by Claude on 2026-12-07.
//  Copyright © 2026 Soduto. All rights reserved.
//

import Foundation
import IOBluetooth
import NIOCore
import NIOPosix
import os

/// Delegate for `BluetoothConnectionProvider`, mirroring `ConnectionProviderDelegate`'s
/// shape for the TCP/UDP/mDNS path (`ConnectionProvider.swift`).
///
/// Kept as its own protocol for now rather than reusing `ConnectionProviderDelegate`
/// directly, since that protocol's methods are typed to the concrete `ConnectionProvider`
/// class. Unifying the two (so `DeviceManager` can implement one protocol covering
/// both providers) is a later stage's job, once both providers exist to design the
/// shared shape against.
public protocol BluetoothConnectionProviderDelegate: AnyObject {
    func isNewConnectionNeeded(byBluetoothProvider provider: BluetoothConnectionProvider, deviceId: String) -> Bool
    func bluetoothConnectionProvider(_ provider: BluetoothConnectionProvider, didCreateConnection connection: Connection)
}

/// Discovers and accepts KDE Connect Bluetooth RFCOMM connections, and turns
/// them into `Connection` instances - the Bluetooth counterpart of
/// `ConnectionProvider` (TCP/UDP/mDNS).
///
/// macOS's classic Bluetooth stack only lets two devices open an RFCOMM
/// channel once they're already paired at the OS level (Bluetooth's own
/// PIN/passkey exchange) - that pairing is what `Connection.trustBluetoothPeer()`
/// leans on as a stand-in for TLS, so this provider only ever looks at
/// `IOBluetoothDevice.pairedDevices()`, never general nearby-device discovery.
///
/// Tested on-device against KDE Connect for Android: discovery, connecting,
/// pairing (initiated from the phone) and packet exchange all work. Pairing
/// requested from the Mac right as a connection opens races KDE Connect's
/// automatic "pair: false" for an unpaired peer, so nothing here requests
/// pairing on its own.
public class BluetoothConnectionProvider: NSObject, ConnectionDelegate {

    /// How often already-paired devices are re-scanned for the KDE Connect
    /// SDP service (SDP queries are cheap enough locally, but the peer has
    /// to be awake and have Soduto/KDE Connect running - periodic polling is
    /// the only option, there's no push notification for "a paired device
    /// started advertising a service").
    private static let scanInterval: TimeInterval = 15.0

    /// How long to wait for `sdpQueryComplete(_:status:)` before reading the
    /// device's service records anyway. Shorter than `scanInterval`, so a
    /// query is always resolved before the next scan.
    private static let sdpQueryTimeout: TimeInterval = 10.0

    /// How long an outgoing attempt may take to open its channel and finish
    /// the identity exchange before it is dropped.
    private static let connectTimeout: TimeInterval = 20.0

    public weak var delegate: BluetoothConnectionProviderDelegate?

    /// Whether the KDE Connect RFCOMM service is actually being advertised
    /// right now - true only once `start()` has both published the SDP
    /// record and registered for incoming channels, not merely once asked
    /// to start. Meant for a status indicator in preferences: `start()`
    /// quietly does nothing useful if, say, the Mac's Bluetooth radio is off
    /// or IOBluetooth refuses the service record, and this is how that shows up.
    public var isAdvertising: Bool {
        return self.publishedServiceRecord != nil && self.incomingChannelNotification != nil
    }

    private let config: ConnectionConfiguration
    /// Bluetooth connections don't use NIO's networking stack at all (no
    /// sockets of their own), but `Connection` still stores an `EventLoopGroup`
    /// for parity with the TCP path - owned here, one thread is plenty.
    private let eventLoopGroup: MultiThreadedEventLoopGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)

    private var isStarted = false
    private var scanTimer: Timer?

    /// Keeps the incoming-channel registration alive; unregistering drops it.
    private var incomingChannelNotification: IOBluetoothUserNotification?

    /// Keeps the advertised SDP record alive; removing it drops it.
    private var publishedServiceRecord: IOBluetoothSDPServiceRecord?

    /// Connections still exchanging identity (mirrors ConnectionProvider's
    /// own `pendingConnections`).
    private var pendingConnections: Set<Connection> = []

    /// Connections that finished the identity exchange, until they're seen
    /// closed. Tracked so the periodic scan doesn't open a second connection
    /// to a device it's already connected to - observed on-device, that second
    /// attempt to the same RFCOMM channel hangs, and cleaning it up closed
    /// the working connection too. Once open, `Device` takes over as the
    /// connection's delegate, so the close never reaches this provider:
    /// `pruneClosedConnections()` drops them instead.
    private var openConnections: Set<Connection> = []

    /// The RFCOMM socket wrapper backing each connection this provider owns,
    /// keyed by the connection's identity (Connection has no simpler key).
    /// Keeping this alive here is what keeps `BluetoothRFCOMMSocket` itself
    /// alive, since `Connection.bluetoothSocketDelegate` only holds it weakly.
    private var sockets: [ObjectIdentifier: BluetoothRFCOMMSocket] = [:]

    /// Addresses with an SDP query or RFCOMM open already in flight, so the
    /// periodic scan doesn't pile up duplicate attempts to the same device.
    private var addressesInProgress: Set<String> = []

    /// When the latest SDP query to each address was started. A service
    /// record macOS last updated before this is cached from an earlier query,
    /// and its RFCOMM channel may belong to a listener that no longer exists.
    private var sdpQueryStartTimes: [String: Date] = [:]

    /// KDE Connect device id last seen at each Bluetooth address, so scans can
    /// skip a device the delegate doesn't need a connection to (e.g. one
    /// already connected over Wi-Fi) without opening a channel to find out.
    private var deviceIdsByAddress: [String: String] = [:]

    /// Addresses whose cached KDE Connect record led to something other than
    /// KDE Connect; see `scanPairedDevices()`.
    private var addressesNeedingFreshServices: Set<String> = []

    public init(config: ConnectionConfiguration) {
        self.config = config
        super.init()
    }

    deinit {
        self.stop()
        try? self.eventLoopGroup.syncShutdownGracefully()
    }

    public func start() {
        guard !self.isStarted else { return }
        self.isStarted = true

        self.publishService()
        self.registerForIncomingChannels()

        // Timer.scheduledTimer's convenience initializer only schedules on the run loop's
        // .default mode, which AppKit stops servicing while a menu is tracking (the status
        // bar's own dropdown included) - so this would silently stop rescanning for the KDE
        // Connect Bluetooth service for as long as that menu stayed open. .common keeps it
        // firing regardless.
        let timer = Timer(timeInterval: Self.scanInterval, repeats: true) { [weak self] _ in
            self?.scanPairedDevices()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.scanTimer = timer
        self.scanPairedDevices()
    }

    public func stop() {
        guard self.isStarted else { return }
        self.isStarted = false

        self.scanTimer?.invalidate()
        self.scanTimer = nil

        self.incomingChannelNotification?.unregister()
        self.incomingChannelNotification = nil

        self.publishedServiceRecord?.remove()
        self.publishedServiceRecord = nil

        // Close every connection we own, not just ones still mid-handshake -
        // otherwise a connection that's already open when Bluetooth is turned
        // off leaks its RFCOMM channel and the device keeps showing as connected.
        for connection in self.pendingConnections.union(self.openConnections) {
            connection.close()
        }
        self.pendingConnections.removeAll()
        self.openConnections.removeAll()
        self.sockets.removeAll()
        self.addressesInProgress.removeAll()
        self.sdpQueryStartTimes.removeAll()
        self.addressesNeedingFreshServices.removeAll()
    }

    // MARK: - Advertising (acceptor side)

    /// Builds the KDE Connect service's `IOBluetoothSDPUUID` from
    /// `BluetoothConstants.serviceUUID`'s raw 16 bytes (the same wire-order
    /// bytes `ConnectionMultiplexer` uses for its own channel UUIDs).
    private func makeServiceUUID() -> IOBluetoothSDPUUID? {
        let uuidBytes = BluetoothConstants.serviceUUID.bluetoothWireBytes
        return uuidBytes.withUnsafeBytes { rawBuffer in
            IOBluetoothSDPUUID(bytes: rawBuffer.baseAddress, length: rawBuffer.count)
        }
    }

    /// Publishes an SDP service record advertising the KDE Connect RFCOMM
    /// service, so other paired devices can find us. Attribute keys start
    /// with the hex attribute ID; values follow `IOBluetoothSDPDataElement`'s
    /// dictionary format.
    private func publishService() {
        guard let serviceRecord = self.publishServiceRecord(preferredChannel: Self.preferredRFCOMMChannel) else { return }

        var channelID: BluetoothRFCOMMChannelID = 0
        guard serviceRecord.getRFCOMMChannelID(&channelID) == kIOReturnSuccess else {
            Logger.network.error("Bluetooth: published service record has no RFCOMM channel ID")
            serviceRecord.remove()
            return
        }

        // When the requested channel is taken, macOS listens on another one but can
        // keep advertising the requested number in the record it serves to peers
        // (seen on-device: peers kept dialing channel 3, which belongs to macOS's
        // own Bluetooth-Incoming-Port serial service, while our listener sat on 1).
        // Republish asking for the channel we actually got, so the two agree.
        if channelID != Self.preferredRFCOMMChannel {
            Logger.network.info("Bluetooth: RFCOMM channel \(Self.preferredRFCOMMChannel, privacy: .public) unavailable, republishing on assigned channel \(channelID, privacy: .public)")
            serviceRecord.remove()
            guard let republished = self.publishServiceRecord(preferredChannel: channelID) else { return }
            var republishedChannelID: BluetoothRFCOMMChannelID = 0
            guard republished.getRFCOMMChannelID(&republishedChannelID) == kIOReturnSuccess else {
                Logger.network.error("Bluetooth: republished service record has no RFCOMM channel ID")
                republished.remove()
                return
            }
            if republishedChannelID != channelID {
                Logger.network.error("Bluetooth: republished record moved to channel \(republishedChannelID, privacy: .public), peers may not reach us")
            }
            self.publishedServiceRecord = republished
            channelID = republishedChannelID
        } else {
            self.publishedServiceRecord = serviceRecord
        }

        Logger.network.info("Bluetooth: advertising KDE Connect service on RFCOMM channel \(channelID, privacy: .public)")
    }

    /// RFCOMM channel requested for our service. Channels 1-3 are commonly
    /// claimed by macOS's own services (Bluetooth-Incoming-Port among them),
    /// so ask for one further up; macOS picks another if it's taken.
    private static let preferredRFCOMMChannel: BluetoothRFCOMMChannelID = 12

    private func publishServiceRecord(preferredChannel: BluetoothRFCOMMChannelID) -> IOBluetoothSDPServiceRecord? {
        guard let sdpUUID = self.makeServiceUUID() else {
            Logger.network.error("Bluetooth: failed to build service UUID for SDP record")
            return nil
        }

        let serviceDictionary: [String: Any] = [
            "0001 - ServiceClassIDList": [sdpUUID],
            "0100 - ServiceName": BluetoothConstants.serviceName,
            // L2CAP, then RFCOMM with the channel. In IOBluetoothSDPDataElement's
            // dictionary format a bare Data is a UUID, and the channel is a
            // 1-byte unsigned integer (type 1, size 1).
            "0004 - ProtocolDescriptorList": [
                [Data([0x01, 0x00])],
                [Data([0x00, 0x03]), ["DataElementType": 1, "DataElementSize": 1, "DataElementValue": Int(preferredChannel)]]
            ]
        ]

        guard let serviceRecord = IOBluetoothSDPServiceRecord.publishedServiceRecord(with: serviceDictionary) else {
            Logger.network.error("Bluetooth: failed to publish KDE Connect SDP service record")
            return nil
        }
        return serviceRecord
    }

    /// Bluetooth being switched off drops every published SDP record and channel
    /// registration, and nothing restores them when it comes back on - peers'
    /// SDP lookups then find no KDE Connect service at all. Called from each
    /// scan: re-advertises after the controller comes back on.
    private var wasPoweredOn = true
    private func readvertiseIfPowerCycled() {
        let poweredOn = IOBluetoothHostController.default()?.powerState == kBluetoothHCIPowerStateON
        defer { self.wasPoweredOn = poweredOn }
        guard poweredOn, !self.wasPoweredOn else { return }
        Logger.network.info("Bluetooth: controller powered back on, re-advertising KDE Connect service")
        self.incomingChannelNotification?.unregister()
        self.incomingChannelNotification = nil
        self.publishedServiceRecord?.remove()
        self.publishedServiceRecord = nil
        self.publishService()
        self.registerForIncomingChannels()
    }

    /// Registers to be notified whenever a peer opens an RFCOMM channel to
    /// the channel number `publishService()` was assigned.
    private func registerForIncomingChannels() {
        var channelID: BluetoothRFCOMMChannelID = 0
        guard let serviceRecord = self.publishedServiceRecord,
              serviceRecord.getRFCOMMChannelID(&channelID) == kIOReturnSuccess else {
            Logger.network.error("Bluetooth: cannot listen for incoming channels without a published service record")
            return
        }

        self.incomingChannelNotification = IOBluetoothRFCOMMChannel.register(
            forChannelOpenNotifications: self,
            selector: #selector(BluetoothConnectionProvider.rfcommChannelOpened(_:channel:)),
            withChannelID: channelID,
            direction: kIOBluetoothUserNotificationChannelDirectionIncoming
        )
    }

    /// Called by IOBluetooth when a peer opens an RFCOMM channel to our
    /// advertised service. We're the acceptor for this channel, so per the
    /// handshake design in `Connection`'s Bluetooth initializer, we speak
    /// first.
    @objc private func rfcommChannelOpened(_ notification: IOBluetoothUserNotification!, channel: IOBluetoothRFCOMMChannel!) {
        guard let channel = channel else { return }
        let device = channel.getDevice()
        let address = device?.addressString ?? "unknown"
        Logger.network.debug("Bluetooth: incoming RFCOMM channel opened from \(address, privacy: .public)")

        // Only devices paired with this Mac at the OS level (which needs the user's
        // confirmation on both sides) may connect - the same set outgoing scans use.
        // Don't rely on macOS refusing RFCOMM from unpaired devices on its own.
        guard let device, device.isPaired() else {
            Logger.network.error("Bluetooth: refusing incoming channel from \(address, privacy: .public), not paired with this Mac")
            channel.close()
            return
        }

        guard let connection = Connection(
            bluetoothAddress: address,
            bluetoothDeviceName: device.name ?? "Unknown device",
            config: self.config,
            eventLoopGroup: self.eventLoopGroup
        ) else {
            Logger.network.error("Bluetooth: failed to create connection for incoming channel")
            channel.close()
            return
        }

        let socket = BluetoothRFCOMMSocket(channel: channel)
        socket.connection = connection
        connection.delegate = self
        connection.bluetoothSocketDelegate = socket
        self.sockets[ObjectIdentifier(connection)] = socket
        self.pendingConnections.insert(connection)

        connection.startBluetoothMultiplexer()
        connection.sendBluetoothIdentity()
    }

    // MARK: - Discovery (initiator side)

    /// Re-scans already-paired devices, performing an SDP query against each
    /// one we're not already talking to or querying, to see if any of them
    /// are running KDE Connect's Bluetooth service right now.
    private func scanPairedDevices() {
        self.readvertiseIfPowerCycled()
        guard let pairedDevices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else { return }

        for device in pairedDevices {
            guard let address = device.addressString else { continue }
            // On current macOS an SDP query becomes a bluetoothd "connect services"
            // request, queued one device at a time - querying every paired headset,
            // keyboard and out-of-range gadget each scan kept that queue busy retrying
            // absent devices, so the phone's records were never actually re-read (and
            // it pokes audio devices to connect). Same filter as KDE Connect Android.
            guard Self.canRunKDEConnect(device) else { continue }
            guard !self.addressesInProgress.contains(address) else { continue }
            guard !self.hasConnection(toAddress: address) else { continue }
            if let deviceId = self.deviceIdsByAddress[address],
               let delegate = self.delegate,
               !delegate.isNewConnectionNeeded(byBluetoothProvider: self, deviceId: deviceId) {
                continue
            }

            // The last channel we tried for this device didn't lead to KDE Connect, so
            // the cached record is stale. macOS only re-reads a device's services when
            // the baseband link to it is (re)established - the SDP query below doesn't
            // while it's up, and our own retries keep it up. Drop the link, then query
            // on the next scan once it's down.
            if self.addressesNeedingFreshServices.contains(address) {
                if device.isConnected() {
                    Logger.network.info("Bluetooth: KDE Connect record for \(address, privacy: .public) looks stale, dropping the link so macOS re-reads its services")
                    device.closeConnection()
                    continue
                }
                self.addressesNeedingFreshServices.remove(address)
            }

            self.addressesInProgress.insert(address)
            self.sdpQueryStartTimes[address] = Date()
            // A full query, so every cached record for the device is replaced - KDE
            // Connect gets a new RFCOMM channel each time it restarts its listener.
            let result = device.performSDPQuery(self)
            guard result == kIOReturnSuccess else {
                Logger.network.debug("Bluetooth: SDP query to \(address, privacy: .public) failed to start, status \(result, privacy: .public)")
                self.addressesInProgress.remove(address)
                continue
            }

            // macOS doesn't always call back (it logs "This currently won't
            // trigger SDP delegate"), which would leave the address stuck.
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.sdpQueryTimeout) { [weak self] in
                guard let self = self, self.addressesInProgress.remove(address) != nil else { return }
                self.connectIfServiceAdvertised(by: device)
            }
        }
    }

    /// Phones and computers only, by Bluetooth major device class.
    private static func canRunKDEConnect(_ device: IOBluetoothDevice) -> Bool {
        let majorClass = device.deviceClassMajor
        return majorClass == BluetoothDeviceClassMajor(kBluetoothDeviceClassMajorPhone)
            || majorClass == BluetoothDeviceClassMajor(kBluetoothDeviceClassMajorComputer)
    }

    /// Forgets open connections that have since closed, along with their sockets.
    private func pruneClosedConnections() {
        for connection in self.openConnections where connection.state == .Closed {
            self.openConnections.remove(connection)
            self.sockets.removeValue(forKey: ObjectIdentifier(connection))
        }
    }

    private func hasConnection(toAddress address: String) -> Bool {
        self.pruneClosedConnections()
        for connection in self.pendingConnections.union(self.openConnections) {
            if case .bluetooth(let connectionAddress, _) = connection.peerAddress, connectionAddress == address {
                return true
            }
        }
        return false
    }

    /// IOBluetoothDevice's informal SDP-query-completion callback: called
    /// back on whatever object `performSDPQuery(_:)` was given, if (and only
    /// if) that object implements this exact selector - there is no formal
    /// Swift protocol to conform to. On current macOS this often never fires
    /// (macOS logs "This currently won't trigger SDP delegate"), so
    /// `scanPairedDevices()` falls back to a timeout.
    @objc fileprivate func sdpQueryComplete(_ device: IOBluetoothDevice!, status: IOReturn) {
        // Ignore a callback arriving after the timeout already handled it.
        guard let device = device, let address = device.addressString,
              self.addressesInProgress.remove(address) != nil else { return }
        guard status == kIOReturnSuccess else { return }
        self.connectIfServiceAdvertised(by: device)
    }

    /// Opens a connection if the device's service records, refreshed by the
    /// latest SDP query, include KDE Connect's service.
    private func connectIfServiceAdvertised(by device: IOBluetoothDevice) {
        guard self.isStarted, let address = device.addressString else { return }
        guard !self.hasConnection(toAddress: address) else { return }
        guard let sdpUUID = self.makeServiceUUID() else { return }
        let matchingRecords = ((device.services as? [IOBluetoothSDPServiceRecord]) ?? []).filter { $0.matchesUUIDArray([sdpUUID]) }
        let channels: [String] = matchingRecords.map { record in
            var channel: BluetoothRFCOMMChannelID = 0
            return record.getRFCOMMChannelID(&channel) == kIOReturnSuccess ? String(channel) : "?"
        }
        Logger.network.debug("Bluetooth: \(address, privacy: .public) advertises \(matchingRecords.count, privacy: .public) KDE Connect record(s), channels \(channels.joined(separator: ","), privacy: .public)")
        // If macOS kept an old record next to the fresh one, the fresh one was
        // added last.
        guard let serviceRecord = matchingRecords.last else {
            // Paired, but not currently running KDE Connect's Bluetooth service.
            return
        }

        // Don't trust a record the latest query didn't refresh: KDE Connect
        // re-creates its listener on a new RFCOMM channel when it restarts,
        // and connecting to the old channel either fails or reaches a socket
        // nothing reads from anymore.
        guard let lastUpdate = device.getLastServicesUpdate(),
              let queryStart = self.sdpQueryStartTimes[address],
              lastUpdate >= queryStart else {
            Logger.network.debug("Bluetooth: KDE Connect service record for \(address, privacy: .public) wasn't refreshed by the latest SDP query, skipping")
            return
        }

        var channelID: BluetoothRFCOMMChannelID = 0
        guard serviceRecord.getRFCOMMChannelID(&channelID) == kIOReturnSuccess else { return }

        Logger.network.debug("Bluetooth: found KDE Connect service on paired device \(address, privacy: .public), opening RFCOMM channel \(channelID, privacy: .public)")
        self.openConnection(to: device, channelID: channelID)
    }

    /// Opens an outgoing RFCOMM connection to a paired device's advertised
    /// KDE Connect channel. We're the RFCOMM initiator here, so per the
    /// handshake design in `Connection`'s Bluetooth initializer, we wait for
    /// the peer to speak first (handled in `connection(_:didReadPacket:)`
    /// below).
    private func openConnection(to device: IOBluetoothDevice, channelID: BluetoothRFCOMMChannelID) {
        guard let address = device.addressString else { return }
        guard let connection = Connection(
            bluetoothAddress: address,
            bluetoothDeviceName: device.name ?? "Unknown device",
            config: self.config,
            eventLoopGroup: self.eventLoopGroup
        ) else {
            Logger.network.error("Bluetooth: failed to create outgoing connection")
            return
        }

        let socket = BluetoothRFCOMMSocket()
        socket.connection = connection
        connection.delegate = self
        connection.bluetoothSocketDelegate = socket
        self.sockets[ObjectIdentifier(connection)] = socket
        self.pendingConnections.insert(connection)
        // The multiplexer isn't started here: it sends as soon as it starts,
        // so the socket starts it once the channel has finished opening.

        var channel: IOBluetoothRFCOMMChannel?
        let result = device.openRFCOMMChannelAsync(&channel, withChannelID: channelID, delegate: socket)
        guard result == kIOReturnSuccess, let openedChannel = channel else {
            Logger.network.error("Bluetooth: openRFCOMMChannelAsync failed with status \(result, privacy: .public)")
            self.pendingConnections.remove(connection)
            self.sockets.removeValue(forKey: ObjectIdentifier(connection))
            return
        }
        socket.didOpen(channel: openedChannel)

        // A failed open isn't always reported back (macOS can log "Failed to
        // open RFCOMM channel" and never call the delegate), which would leave
        // the attempt pending and stop later scans from retrying the device.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.connectTimeout) { [weak self, weak connection] in
            guard let self = self, let connection = connection,
                  connection.state == .Initializing,
                  self.pendingConnections.remove(connection) != nil else { return }
            Logger.network.debug("Bluetooth: connection attempt to \(address, privacy: .public) timed out")
            self.sockets.removeValue(forKey: ObjectIdentifier(connection))?.abandon()
            connection.bluetoothSocketDidClose()
        }
    }

    // MARK: - ConnectionDelegate

    public func connection(_ connection: Connection, didSwitchToState state: Connection.State) {
        switch state {
        case .Open:
            self.pendingConnections.remove(connection)
            self.openConnections.insert(connection)
            connection.readPackets()
            self.delegate?.bluetoothConnectionProvider(self, didCreateConnection: connection)
        case .Closed:
            // Closed before the peer ever sent its identity: whatever answered on that
            // channel wasn't KDE Connect (seen on-device: Google Play Services took the
            // channel after KDE Connect restarted its listener on a new one).
            if connection.identity == nil, case .bluetooth(let address, _) = connection.peerAddress {
                self.addressesNeedingFreshServices.insert(address)
            }
            self.pendingConnections.remove(connection)
            self.openConnections.remove(connection)
            self.sockets.removeValue(forKey: ObjectIdentifier(connection))
        case .Initializing:
            break
        }
    }

    public func connection(_ connection: Connection, didSendPacket packet: DataPacket, uploadedPayload: Bool) {
        // Bluetooth has no TLS-upgrade step to drive from here, unlike
        // ConnectionProvider's TCP path - the identity/trust handshake is
        // driven entirely from didReadPacket below.
    }

    public func connection(_ connection: Connection, didReadPacket packet: DataPacket) {
        guard connection.state == .Initializing else { return }
        guard packet.isIdentityPacket else { return }
        guard connection.identity == nil else { return }

        do {
            try connection.applyIdentity(packet: packet)
        } catch {
            Logger.network.error("Bluetooth: failed to apply peer identity: \(error, privacy: .public)")
            connection.close()
            return
        }

        guard let deviceId = try? connection.identity?.getDeviceId() else {
            connection.close()
            return
        }
        if case .bluetooth(let address, _) = connection.peerAddress {
            self.deviceIdsByAddress[address] = deviceId
        }
        guard self.delegate?.isNewConnectionNeeded(byBluetoothProvider: self, deviceId: deviceId) ?? true else {
            Logger.network.debug("Bluetooth: connection to \(deviceId, privacy: .public) not needed, closing")
            connection.close()
            return
        }

        guard connection.trustBluetoothPeer() else {
            connection.close()
            return
        }

        connection.finishInitialization()
        // No-op if we already sent ours (we were the acceptor); sends now,
        // for the first time, if we were the initiator waiting on the
        // peer's identity before responding with our own.
        connection.sendBluetoothIdentity()
    }

    public func connectionCapacityChanged(_ connection: Connection) { }
}
