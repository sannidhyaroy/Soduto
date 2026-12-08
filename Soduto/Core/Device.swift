//
//  Device.swift
//  Soduto
//
//  Created by Admin on 2016-08-13.
//  Copyright © 2016 Soduto. All rights reserved.
//

import Foundation
import os

/// Supported device types.
///
/// - Unknown: Device type is not known. Unsupported device types default to this.
/// - Dektop: Device is desktop computer.
/// - Laptop: Device is laptop computer.
/// - Phone: Device is a mobile phone.
/// - Tablet: Device is a tablet.
public enum DeviceType: String, Sendable {
    case Unknown = "unknown"
    case Desktop = "desktop"
    case Laptop = "laptop"
    case Phone = "phone"
    case Tablet = "tablet"
    case TV = "tv"
}

/// Errors thrown by Device instances.
///
/// - InvalidConnection: provided connection has wrong state.
public enum DeviceError: Error {
    case InvalidConnection
}

/// Functionality for handling Device notifications.
public protocol DeviceDelegate: AnyObject {
    func device(_ device: Device, didChangePairingStatus pairingStatus: PairingStatus)
    func device(_ device: Device, didReceivePairingRequest pairingRequest: PairingRequest)
    func device(_ device: Device, pairingFailed error: Error)
    func device(_ device: Device, didChangeReachabilityStatus isReachable: Bool)
    func serviceActions(for device: Device) -> [ServiceAction]
}

/// Functionality for handling incoming data packets from devices.
public protocol DeviceDataPacketHandler: AnyObject {
    /// Handle a packet received on a Connection.
    func handleDataPacket(_ dataPacket: DataPacket, fromDevice device: Device, onConnection connection: Connection) -> Bool
}


/// Device class represents a remote device. Multiple connections to the device may be used,
/// but only one of the same kind (LAN, Bluetooth, etc.)
public class Device: ConnectionDelegate, ConnectionPairingDelegate, Pairable, CustomStringConvertible {
    
    // MARK: Types
    
    /// Type for unique device identifier
    public typealias Id = String
    
    private struct PendingDataPacket {
        let packet: DataPacket
        let completionHandler: Connection.SendingCompletionHandler?
    }
    
    
    // MARK: Properties
    
    public weak var delegate: DeviceDelegate? = nil
    
    public let id: Id
    public let name: String
    public let type: DeviceType
    public let incomingCapabilities: Set<Service.Capability>
    public let outgoingCapabilities: Set<Service.Capability>
    public let config: DeviceConfiguration
    
    /// Identity protocol extension fields (absent on standard KDE Connect clients).
    public private(set) var clientName: String?
    public private(set) var clientVersion: String?
    public let platformName: String?
    public private(set) var platformVersion: String?
    
    /// True only when the peer explicitly identifies as in our own clien family.
    public var isSiblingClient: Bool { clientName == Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String }
    
    /// True when the peer is the sibling client running specifically on Android.
    public var isAndroidCompanion: Bool { isSiblingClient && platformName == "Android" }
    
    /// True when the peer is the same client running specifically on macOS.
    public var isMacOSCompanion: Bool { isSiblingClient && platformName == "macOS" }
    
    public var peerCertificate: SecCertificate? {
        if let certificate = self.connections.first?.peerCertificate { return certificate }
        return self.config.certificate
    }
    public var hostCertificate: SecCertificate? {
        return self.config.hostCertificate?.certificate
    }
    
    /// The pair verification code for protocol v8+ pairing.
    /// This code is displayed to users during pairing so they can verify
    /// both devices show the same code (MITM protection).
    public var verificationCode: String? {
        return self.connections.first?.verificationCode
    }
    
    /// The peer's protocol version from the active connection.
    /// Returns nil if no connection is active.
    public var protocolVersion: UInt? {
        return self.connections.first?.peerProtocolVersion
    }
    
    public private(set) var isReachable: Bool = false {
        didSet {
            if oldValue != self.isReachable {
                self.delegate?.device(self, didChangeReachabilityStatus: self.isReachable)
            }
        }
    }
    
    private var connections: [Connection] = [] // Active connections
    private var lingeringConnections: [Connection] = [] // Dismissed connections, waiting to finish work
    private var packetHandlers: [DeviceDataPacketHandler] = []
    private var pendingPackets: [PendingDataPacket] = []
    
    
    // MARK: Initialization / Deinitialization
    
    /// Initialize Device with connection object. Device properties are initialized with connection
    /// identity property values.
    ///
    /// - parameters:
    ///     - connection: Fully initialized (i.e. in Open state) connection to the device.
    ///     - config: Configuration instance for particular device
    ///
    /// - throws:
    ///     `DeviceError.InvalidConnection` if connection state is not `.Open` or identity property is nil.
    ///     `DataPacket.IdentityError` if connections identity property is invalid.
    public init(connection: Connection, config: DeviceConfiguration) throws {
        guard connection.state == .Open else { throw DeviceError.InvalidConnection }
        guard let identity = connection.identity else { throw DeviceError.InvalidConnection }
        
        self.id = try identity.getDeviceId()
        self.name = try identity.getDeviceName()
        self.type = DeviceType(rawValue: try identity.getDeviceType()) ?? DeviceType.Unknown
        self.incomingCapabilities = try identity.getIncomingCapabilities()
        self.outgoingCapabilities = try identity.getOutgoingCapabilities()
        self.clientName = identity.getClientName()
        self.clientVersion = identity.getClientVersion()
        self.platformName = identity.getPlatformName()
        self.platformVersion = identity.getPlatformVersion()
        self.config = config
        self.pairingStatus = self.config.isPaired ? .Paired : .Unpaired
        
        self.addConnection(connection)
        
        // update config with latest device name and type
        config.name = self.name
        config.type = self.type
    }
    
    /// Initialize Device only with configuration. This is mostly useful to create device instances for
    /// unavailable devices
    ///
    /// - parameters:
    ///     - config: Configuration instance for particular device
    public init(config: DeviceConfiguration) {
        self.id = config.deviceId
        self.name = config.name
        self.type = config.type
        self.incomingCapabilities = Set<Service.Capability>()
        self.outgoingCapabilities = Set<Service.Capability>()
        self.clientName = nil
        self.clientVersion = nil
        self.platformName = nil
        self.platformVersion = nil
        self.config = config
        self.pairingStatus = self.config.isPaired ? .Paired : .Unpaired
    }
    
    deinit {
        self.discardPendingPackets()
    }
    
    
    // MARK Public API
    
    /// Add additional connection to the device. If the device has already contained a connection
    /// of the same kind, the old one is removed.
    ///
    /// - Parameter connection: Fully initialized (i.e. in Open state) connection to the device.
    public func addConnection(_ connection: Connection) {
        connection.delegate = self
        connection.pairingDelegate = self
        // Refresh identity extension fields unconditionally so they always reflect the
        // peer's current build (e.g. after updating the peer app).
        if let identity = connection.identity {
            self.clientName    = identity.getClientName()
            self.clientVersion = identity.getClientVersion()
            self.platformVersion = identity.getPlatformVersion()
        }
        self.connections.append(connection)
        
        // remove connection of the same type if present
        // do it after new connection added to avoid unnecessary device state switches
        let index = self.connections.firstIndex { c in
            guard c !== connection else { return false }
            return Swift.type(of: c) == Swift.type(of: connection)
        }
        if let index = index {
            let dismissedConnection = self.connections.remove(at: index)
            self.lingeringConnections.append(dismissedConnection)
            dismissedConnection.closeAfterWriting()
        }
        
        self.updatePairingStatus()
        self.updateReachabilityStatus()
        NotificationCenter.default.post(name: Device.connectionTransportDidChangeNotification, object: self)
    }

    /// Register handler for incoming data packets. Most common handler would be Service instances
    public func addDataPacketHandler(_ handler: DeviceDataPacketHandler) {
        self.packetHandlers.append(handler)
    }
    
    /// Register multiple handlers for incoming data packets. Most common handlers would be Service instances
    public func addDataPacketHandlers<S : Sequence>(_ handlers: S) where S.Iterator.Element == DeviceDataPacketHandler {
        for handler in handlers {
            self.addDataPacketHandler(handler)
        }
    }
    
    /// Unregister data packet handler which was registered with such methods as
    /// `addDataPacketHandler(_:)` or `addDataPacketHandlers(_:)`
    public func removeDataPacketHandler(_ handler: DeviceDataPacketHandler) {
        let index = self.packetHandlers.firstIndex { $0 === handler }
        if index != nil {
            self.packetHandlers.remove(at: index!)
        }
    }
    
    /// Return all service actions available to this device
    public func serviceActions() -> [ServiceAction] {
        guard self.pairingStatus == .Paired else { return [] }
        return self.delegate?.serviceActions(for: self) ?? []
    }
    
    /// Send a data packet to remote device. A most appropriate connection for the task
    /// would be chosen automatically. Completion block may be provided - it would be called
    /// when packet is successfully sent. On failure completion handler would not be called -
    /// whole connection would be closed instead.
    public func send(_ packet: DataPacket, whenCompleted: Connection.SendingCompletionHandler? = nil) {
        if let connection = self.connectionForSending() {
            let accepted = connection.send(packet, whenCompleted: whenCompleted)
            if !accepted {
                let pendingPacket = PendingDataPacket(packet: packet, completionHandler: whenCompleted)
                self.pendingPackets.append(pendingPacket)
            }
        } else {
            whenCompleted?(false, false)
        }
    }
    
    /// Cancels the upload for a specific packet ID across all active and lingering connections.
    /// No-op if the packet ID is not found or the task has already finished.
    public func cancelUpload(forPacketId packetId: Int64) {
        (connections + lingeringConnections).forEach { $0.cancelUpload(forPacketId: packetId) }
    }
    
    /// Sends a keepalive on every active connection to test liveness.
    /// A write to a dead peer fails at kernel level (RST or retransmission drop), closing the connection through the normal teardown path and making the device available for rediscovery.
    public func probeConnections() {
        for connection in self.connections {
            connection.sendKeepAlivePacket()
        }
    }
    
    /// Cleanup all pending to send packets, executing their completion handlers if any.
    public func discardPendingPackets() {
        for pendingPacket in self.pendingPackets {
            pendingPacket.completionHandler?(false, false)
        }
        self.pendingPackets = []
    }
    
    
    // MARK: ConnectionDelegate
    
    public func connection(_ connection: Connection, didSwitchToState state: Connection.State) {
        Logger.device.debug("connection(<\(String(describing: connection), privacy: .public)> didSwitchToState:<\(String(describing: state), privacy: .public)>)")
        switch state {
        case .Closed:
            if let index = self.connections.firstIndex(of: connection) {
                let connection = self.connections.remove(at: index)
                self.reclaimUnsentPackets(from: connection)
                self.updateReachabilityStatus()
                NotificationCenter.default.post(name: Device.connectionTransportDidChangeNotification, object: self)
            }
            else if let index = self.lingeringConnections.firstIndex(of: connection) {
                if connection.hasActiveUploadTasks {
                    Logger.device.debug("Device: keeping closed lingering connection for active uploads")
                } else {
                    let connection = self.lingeringConnections.remove(at: index)
                    self.reclaimUnsentPackets(from: connection)
                }
            }
            else {
                assertionFailure("Connection not found in device connections list")
            }
        default:
            assertionFailure("Unexpected connection state switch: \(connection) -> \(state)")
        }
    }
    
    /// Forward upload progress events to services that explicitly opt-in by conforming to `ConnectionDelegate`.
    public func connection(_ connection: Connection, uploadPayloadProgress bytesSent: Int64, totalBytes: Int64?, forPacket packet: DataPacket) {
        for handler in packetHandlers {
            if let delegate = handler as? ConnectionDelegate {
                delegate.connection(connection, uploadPayloadProgress: bytesSent, totalBytes: totalBytes, forPacket: packet)
            }
        }
    }
    
    /// Forward upload completion events to services that explicitly opt-in by conforming to `ConnectionDelegate`.
    public func connection(_ connection: Connection, didSendPacket packet: DataPacket, uploadedPayload: Bool) {
        for handler in packetHandlers {
            if let delegate = handler as? ConnectionDelegate {
                delegate.connection(connection, didSendPacket: packet, uploadedPayload: uploadedPayload)
            }
        }
        
        // If this was a lingering connection and all uploads are now done, clean it up
        if let index = self.lingeringConnections.firstIndex(of: connection), !connection.hasActiveUploadTasks {
            Logger.device.debug("Device: lingering connection uploads complete, removing")
            self.lingeringConnections.remove(at: index)
        }
    }
    
    public func connection(_ connection: Connection, didReadPacket packet: DataPacket) {
        self.handle(packet: packet, onConnection: connection)
    }
    
    public func connectionCapacityChanged(_ connection: Connection) {
        self.sendPendingPackets()
    }
    
    
    // MARK: ConnectionPairingDelegate
    
    public func connection(_ connection: Connection, receivedPairingRequest request: PairingRequest) {
        Logger.device.debug("Connection received pairing request from \(connection.peerAddress.description, privacy: .public)")
        self.updatePairingStatus()
        self.delegate?.device(self, didReceivePairingRequest: request)
    }
    
    public func connection(_ connection: Connection, pairingFailed error: Error) {
        Logger.device.debug("Connection pairing failed: \(error, privacy: .public)")
        self.delegate?.device(self, pairingFailed: error)
    }
    
    public func connection(_ connection: Connection, pairingStatusChanged status: PairingStatus) {
        self.updatePairingStatus()
    }
    
    
    // MARK: Pairable
    
    /// Not used - present only to comply Pairable protocol
    public var pairingDelegate: ConnectionPairingDelegate? = nil
    
    public var pairingStatus: PairingStatus {
        didSet {
            if pairingStatus != oldValue {
                self.delegate?.device(self, didChangePairingStatus: self.pairingStatus)
            }
        }
    }
    
    public func requestPairing() {
        if let connection = self.connectionForPairing() {
            if connection.pairingStatus == .RequestedByPeer {
                connection.acceptPairing()
            } else {
                connection.requestPairing()
            }
        }
    }
    
    public func acceptPairing() {
        guard let connection = self.connectionForPairing() else {
            Logger.device.error("acceptPairing: no connection found for pairing")
            return
        }
        guard connection.pairingStatus == .RequestedByPeer else {
            Logger.device.error("acceptPairing: connection status is \(String(describing: connection.pairingStatus), privacy: .public), expected RequestedByPeer")
            return
        }
        Logger.device.debug("acceptPairing: accepting pairing on connection")
        connection.acceptPairing()
    }
    
    public func declinePairing() {
        for connection in self.connections {
            switch connection.pairingStatus {
            case .RequestedByPeer:
                connection.declinePairing()
                break
            case .Paired, .Requested:
                connection.unpair()
                break
            default:
                break
            }
        }
    }
    
    public func unpair() {
        for connection in self.connections {
            switch connection.pairingStatus {
            case .Paired, .Requested:
                connection.unpair()
                break
            case .RequestedByPeer:
                connection.declinePairing()
                break
            default:
                break
            }
        }
        
        // Device might be unavailable and no connections present - update status once more to be sure
        self.updatePairingStatus(globalStatus: .Unpaired)
    }
    
    /// Close all TCP connections (force reconnect)
    public func closeAllConnections() {
        // Create a copy to avoid modifying array while iterating
        // (connection close handlers remove from self.connections)
        let connectionsCopy = self.connections
        for connection in connectionsCopy {
            connection.close()
        }
    }
    
    public func updatePairingStatus(globalStatus: PairingStatus) {
        for connection in self.connections {
            connection.updatePairingStatus(globalStatus: globalStatus)
        }
        self.config.isPaired = globalStatus == .Paired
        if !self.config.isPaired {
            self.config.certificate = nil
        }
        self.pairingStatus = globalStatus
    }
    
    
    // MARK: CustomStringConvertible
    
    public var description: String {
        return "<Device:\(self.id):\(self.name)>"
    }
    
    
    // MARK: Private
    
    private func updateReachabilityStatus() {
        self.isReachable = self.connections.count != 0
    }
    
    private func updatePairingStatus() {
        var status: PairingStatus = .Unpaired
        let hasConnections = self.connections.count > 0
        
        if hasConnections {
            for connection in self.connections {
                if connection.pairingStatus == .Paired {
                    status = connection.pairingStatus
                    break
                }
                if (connection.pairingStatus == .Requested || connection.pairingStatus == .RequestedByPeer) &&
                    status == .Unpaired {
                    status = connection.pairingStatus
                }
            }
        } else {
            status = self.config.isPaired ? .Paired : .Unpaired
        }
        
        self.updatePairingStatus(globalStatus: status)
    }
    
    /// Choose a connection most appropriate for pairing. Return `nil` if pairing seems inappropriate.
    private func connectionForPairing() -> Connection? {
        var bestConnection: Connection? = nil
        
        for connection in self.connections {
            switch connection.pairingStatus {
            case .Unpaired:
                if bestConnection == nil {
                    bestConnection = connection
                }
            case .RequestedByPeer:
                return connection
            case .Requested:
                return nil
            case .Paired:
                return nil
            }
        }
        
        return bestConnection
    }
    
    /// Whether the device is currently connected over the network (Wi-Fi/LAN),
    /// as opposed to only over Bluetooth or not at all.
    public var hasNetworkConnection: Bool {
        return self.connections.contains { connection in
            if case .ip = connection.peerAddress { return true }
            return false
        }
    }

    /// Which transport is currently carrying traffic to this device, for
    /// display (e.g. the dashboard's connection indicator). Wi-Fi always wins
    /// when both are present, matching `DeviceManager`'s own preference.
    public enum ConnectionTransport {
        case none
        case wifi
        case bluetooth
    }

    /// Posted (with `object: self`) whenever which transport carries this
    /// device's traffic may have changed (a connection was added or closed) -
    /// `isReachable`'s own notification only fires on true/false transitions,
    /// so a Bluetooth → Wi-Fi handover (which stays reachable the whole time)
    /// wouldn't otherwise tell anyone to re-check `connectionTransport`.
    public static let connectionTransportDidChangeNotification = Notification.Name("Device.connectionTransportDidChange")

    public var connectionTransport: ConnectionTransport {
        var sawBluetooth = false
        for connection in self.connections {
            switch connection.peerAddress {
            case .ip: return .wifi
            case .bluetooth: sawBluetooth = true
            }
        }
        return sawBluetooth ? .bluetooth : .none
    }

    /// Choose a connection most appropriate for sending packets. Connection may be chosen
    /// according its availability, reliability, speed, etc.
    private func connectionForSending() -> Connection? {
        for connection in self.connections {
            if connection.pairingStatus == .Paired {
                return connection
            }
        }
        return nil
    }
    
    /// Pass received data packet to the handlers, registered with methods such as
    /// `addDataPacketHandler(_:)` or `addDataPacketHandlers(_:)`
    private func handle(packet: DataPacket, onConnection connection: Connection) {
        for handler in self.packetHandlers {
            let handled = handler.handleDataPacket(packet, fromDevice: self, onConnection: connection)
            if handled {
                return
            }
        }
    }
    
    /// Try sending packets from pendingPackets list, send as many as possible until no connection accepts any.
    /// Packets are always appended on arrival (whether newly rejected or reclaimed from a closed
    /// connection) and sent oldest-first here, so a reclaimed packet can't jump ahead of one that
    /// was already waiting.
    private func sendPendingPackets() {
        while !self.pendingPackets.isEmpty {
            let pendingPacket = self.pendingPackets.removeFirst()
            guard let connection = self.connectionForSending() else {
                self.pendingPackets.append(pendingPacket)
                break
            }
            let accepted = connection.send(pendingPacket.packet, whenCompleted: pendingPacket.completionHandler)
            if !accepted {
                self.pendingPackets.append(pendingPacket)
                break
            }
        }
    }
    
    /// Take unsent packets from a closed connection, put them into pendingPackets list and try resend them if possible.
    private func reclaimUnsentPackets(from connection: Connection) {
        assert(connection.state == .Closed, "Connection needs to be closed in order to reclaim its packets: \(connection)")
        
        let unsentPackets = connection.reclaimUnsentPackets()
        for unsentPacket in unsentPackets {
            let pendingPacket = PendingDataPacket(packet: unsentPacket.dataPacket, completionHandler: unsentPacket.completionHandler)
            self.pendingPackets.append(pendingPacket)
        }
        
        self.sendPendingPackets()
    }
}
