//
//  Connection.swift
//  Soduto
//
//  Created by Sannidhya Roy on 15/02/26.
//  Copyright © 2026 Soduto. All rights reserved.
//

import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import NIOTLS
import NIOFoundationCompat
import os

// MARK: - Connection Configuration

public protocol ConnectionConfiguration: HostConfiguration {
    var hostCertificate: SecIdentity? { get }
    func deviceConfig(for deviceId: Device.Id) -> DeviceConfiguration
    func knownDeviceConfigs() -> [DeviceConfiguration]
}

// MARK: - Connection Delegate

/// Delegate protocol for Connection events.
public protocol ConnectionDelegate: AnyObject {
    func connection(_ connection: Connection, didSwitchToState state: Connection.State)
    func connection(_ connection: Connection, didSendPacket packet: DataPacket, uploadedPayload: Bool)
    func connection(_ connection: Connection, didReadPacket packet: DataPacket)
    func connectionCapacityChanged(_ connection: Connection)
    func connection(_ connection: Connection, uploadPayloadProgress bytesSent: Int64, totalBytes: Int64?, forPacket packet: DataPacket)
}

public extension ConnectionDelegate {
    func connection(_ connection: Connection, uploadPayloadProgress bytesSent: Int64, totalBytes: Int64?, forPacket packet: DataPacket) {}
}

// MARK: - Connection

/// Manages a TCP connection with TLS for KDE Connect protocol communication.
///
/// This class manages a TCP connection with TLS using SwiftNIO. It supports
/// STARTTLS with role reversal as required by KDE Connect protocol.
public class Connection: NSObject, PairingHandlerDelegate, UploadTaskDelegate {
    
    // MARK: Types
    
    public enum ConnectionError: Error {
        case channelNotAvailable
        case identityNotSet
        case initializationAlreadyFinished
        case tlsUpgradeFailed(Error)
        case serializationFailed
    }
    
    public enum State {
        case Initializing
        case Open
        case Closed
    }
    
    public typealias SendingCompletionHandler = ((_ packetSent: Bool, _ payloadSent: Bool) -> Void)
    
    public struct DataPacketSendingInfo {
        let dataPacket: DataPacket
        let uploadTask: UploadTask?
        let bluetoothUpload: BluetoothPayloadUpload?
        let completionHandler: SendingCompletionHandler?
        var packetSent: Bool? = nil
        var payloadSent: Bool? = nil

        init(dataPacket: DataPacket, uploadTask: UploadTask?, bluetoothUpload: BluetoothPayloadUpload? = nil, completionHandler: SendingCompletionHandler?) {
            self.dataPacket = dataPacket
            self.uploadTask = uploadTask
            self.bluetoothUpload = bluetoothUpload
            self.completionHandler = completionHandler
            if self.uploadTask == nil && self.bluetoothUpload == nil {
                self.payloadSent = false
            }
        }
    }
    
    // MARK: Properties
    
    public weak var delegate: ConnectionDelegate?
    public weak var pairingDelegate: ConnectionPairingDelegate?
    
    public private(set) var state: State {
        didSet {
            if oldValue != self.state {
                // Notify delegate on main queue
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.delegate?.connection(self, didSwitchToState: self.state)
                }
            }
            
            if self.state == .Open && self.pairingStatus == .Paired {
                self.rememberHwAddress()
            }
        }
    }
    
    public private(set) var identity: DataPacket? = nil
    public private(set) var peerCertificate: SecCertificate? = nil
    public private(set) var peerAddress: ConnectionPeerAddress
    
    /// The protocol version reported by the peer device.
    /// Defaults to 7 for backwards compatibility with older devices.
    public private(set) var peerProtocolVersion: UInt = 7
    
    /// The pair verification code for protocol v8+ pairing.
    /// This code should be displayed to users during pairing so they can verify
    /// both devices show the same code (MITM protection).
    public var verificationCode: String? {
        return pairingHandler?.verificationCode
    }
    
    public var hostCertificate: SecCertificate? { return self.config.hostCertificate?.certificate }
    
    /// The NIO channel for this connection.
    private var channel: Channel?
    
    /// The event loop group (shared).
    private let eventLoopGroup: EventLoopGroup
    
    private let config: ConnectionConfiguration
    private let hostIdentity: SecIdentity
    private let uploadQueue: DispatchQueue
    private let downloadQueue: DispatchQueue
    private var packetsSending: [DataPacketSendingInfo] = []
    private let packetsSendingLock = NSLock()
    private var packetsExpected: Int = 0
    private var waitingToSecure: Bool = false
    private var shouldFinishInitializationWhenSecured: Bool = false
    /// True while waiting for a v8 peer's post-TLS identity packet.
    /// ConnectionProvider reads this to defer handoff to DeviceManager.
    public private(set) var waitingForV8PostTLSIdentity: Bool = false
    private var pairingHandler: DefaultPairingHandler? = nil
    private var notificationObservers: [Any] = []
    
    /// Trust handler for TLS verification.
    private var trustHandler: TrustHandler?
    
    /// Reference to the packet handler in the pipeline.
    private var connectionHandler: ConnectionHandler?
    
    /// If true, connection will close after all pending uploads complete.
    private var shouldCloseAfterUploads: Bool = false

    // MARK: Properties - Bluetooth transport

    /// Set (and `channel` left nil) for a Bluetooth-backed connection; nil for
    /// a TCP-backed one. Owns the multiplexing-protocol state for the single
    /// RFCOMM socket this connection runs over.
    private var bluetoothMultiplexer: ConnectionMultiplexer?

    /// Bridges `bluetoothMultiplexer`'s delegate callbacks back into this
    /// connection; retained here since the multiplexer only holds it weakly.
    private var bluetoothMultiplexerHandler: BluetoothMultiplexerHandler?

    /// Payloads being received, by the multiplexer channel the peer sends them
    /// on. Held weakly: if no service keeps the task, it's released and closes
    /// its channel, which stops the peer sending.
    private var bluetoothDownloads: [UUID: WeakDownloadTask] = [:]

    /// Payloads being sent, by the multiplexer channel they're sent on.
    private var bluetoothUploads: [UUID: BluetoothPayloadUpload] = [:]

    /// Buffers partial data for the default channel's newline-delimited JSON
    /// packet stream, the same framing contract `KDEConnectPacketDecoder`
    /// provides for the TCP path (the multiplexer only guarantees channel-level
    /// framing, not packet-level framing).
    private var bluetoothIncomingBuffer = Data()

    /// Bytes queued on the default channel via `multiplexer.write(_:toChannel:)`,
    /// oldest first, tracked so `handleWriteComplete(tag:)` only fires once the
    /// multiplexer has actually reported those bytes written (`didWriteBytes`) -
    /// not as soon as they're merely queued, which the multiplexer may hold back
    /// for a while if the peer hasn't granted write credit yet.
    private var bluetoothDefaultChannelPendingWrites: [(tag: Int, remainingBytes: Int)] = []

    /// Guards `sendBluetoothIdentity()` against being called more than once.
    private var hasSentBluetoothIdentity = false

    /// Supplies the physical Bluetooth RFCOMM socket for a Bluetooth-backed
    /// connection. Set by whatever creates this connection over Bluetooth.
    public weak var bluetoothSocketDelegate: BluetoothSocketDelegate?

    // MARK: Initialization / Deinitialization
    
    /// Creates an outgoing connection to the specified address.
    ///
    /// - Parameters:
    ///   - address: The socket address to connect to.
    ///   - identityPacket: The identity packet received from the peer.
    ///   - config: The connection configuration.
    ///   - eventLoopGroup: The NIO event loop group to use.
    init?(address: SocketAddress, identityPacket packet: DataPacket, config: ConnectionConfiguration, eventLoopGroup: EventLoopGroup) {
        guard let hostIdentity = config.hostCertificate else { return nil }

        self.peerAddress = .ip(address)
        self.config = config
        self.hostIdentity = hostIdentity
        self.eventLoopGroup = eventLoopGroup
        self.state = .Initializing
        self.uploadQueue = Connection.createDispatchQueue(withLabel: "Payload upload queue")
        self.downloadQueue = Connection.createDispatchQueue(withLabel: "Payload download queue")
        
        super.init()
        
        do {
            try self.applyIdentity(packet: packet)
        } catch {
            Logger.network.error("Failed to apply identity: \(error, privacy: .public)")
            return nil
        }
        
        // Connect to peer
        self.connectToAddress(address)
    }
    
    /// Creates an incoming connection from an accepted NIO channel.
    ///
    /// - Parameters:
    ///   - channel: The accepted NIO channel.
    ///   - config: The connection configuration.
    ///   - eventLoopGroup: The NIO event loop group.
    init?(channel: Channel, config: ConnectionConfiguration, eventLoopGroup: EventLoopGroup) {
        guard let hostIdentity = config.hostCertificate else { return nil }
        guard let remoteAddress = channel.remoteAddress else { return nil }
        
        // Convert NIOCore.SocketAddress to SocketAddress
        let peerAddr: SocketAddress
        switch remoteAddress {
        case .v4(let addr):
            peerAddr = SocketAddress(addr: addr.address)
        case .v6(let addr):
            peerAddr = SocketAddress(addr: addr.address)
        default:
            return nil
        }
        
        self.peerAddress = .ip(peerAddr)
        self.config = config
        self.hostIdentity = hostIdentity
        self.eventLoopGroup = eventLoopGroup
        self.channel = channel
        self.state = .Initializing
        self.uploadQueue = Connection.createDispatchQueue(withLabel: "Payload upload queue")
        self.downloadQueue = Connection.createDispatchQueue(withLabel: "Payload download queue")
        super.init()

        // Set up the channel pipeline
        self.setupChannelPipeline(channel: channel).whenFailure { [weak self] error in
            Logger.network.error("Failed to set up connection pipeline: \(error, privacy: .public)")
            self?.close()
        }
    }

    /// Creates a connection over Bluetooth RFCOMM.
    ///
    /// The caller (which owns the physical RFCOMM channel) must, in order:
    /// set `bluetoothSocketDelegate`, call `startBluetoothMultiplexer()`, then
    /// feed every chunk it reads from the socket to
    /// `bluetoothSocketDidReceive(_:)`. Starting the multiplexer before a
    /// delegate is attached would silently drop its handshake bytes, the same
    /// way `ConnectionMultiplexer` itself separates `init()` from `start()`.
    ///
    /// Unlike the TCP path, there's no UDP-broadcast step that hands us the
    /// peer's identity before we connect, and no TLS handshake to sequence
    /// around: the caller drives identity exchange explicitly by calling
    /// `sendBluetoothIdentity()` (immediately, if the peer connected to us -
    /// kdeconnect-kde's Bluetooth backend has the RFCOMM acceptor speak first -
    /// or once the peer's identity has been read and applied, if we opened the
    /// connection ourselves) and `trustBluetoothPeer()` once that identity has
    /// been applied.
    public init?(bluetoothAddress: String, bluetoothDeviceName: String, config: ConnectionConfiguration, eventLoopGroup: EventLoopGroup) {
        guard let hostIdentity = config.hostCertificate else { return nil }

        self.peerAddress = .bluetooth(address: bluetoothAddress, name: bluetoothDeviceName)
        self.config = config
        self.hostIdentity = hostIdentity
        self.eventLoopGroup = eventLoopGroup
        self.state = .Initializing
        self.uploadQueue = Connection.createDispatchQueue(withLabel: "Payload upload queue")
        self.downloadQueue = Connection.createDispatchQueue(withLabel: "Payload download queue")

        super.init()

        let multiplexer = ConnectionMultiplexer()
        let handler = BluetoothMultiplexerHandler(connection: self)
        self.bluetoothMultiplexer = multiplexer
        self.bluetoothMultiplexerHandler = handler
        multiplexer.delegate = handler
        // Deliberately not started here: multiplexer.start() writes its
        // handshake immediately through the delegate, which the caller
        // hasn't attached yet (bluetoothSocketDelegate is set after this
        // initializer returns). Call startBluetoothMultiplexer() once it is.
    }

    deinit {
        self.notificationObservers.forEach { NotificationCenter.default.removeObserver($0) }
        self.notificationObservers.removeAll()
        self.state = .Closed
        self.channel?.close(promise: nil)
        self.bluetoothSocketDelegate?.bluetoothSocketClose()
    }
    
    // MARK: Public API
    
    public func applyIdentity(packet: DataPacket) throws {
        guard self.state == .Initializing else {
            throw ConnectionError.initializationAlreadyFinished
        }
        
        try packet.validateIdentityType()
        let deviceId = try packet.getDeviceId()
        let deviceConfig = self.config.deviceConfig(for: deviceId)
        
        self.identity = packet
        self.pairingHandler = DefaultPairingHandler(config: deviceConfig)
        self.pairingHandler!.delegate = self
        self.pairingHandler!.timeoutHandler = { [weak self] in
            guard let self = self else { return }
            DispatchQueue.main.async {
                self.pairingDelegate?.connection(self, pairingFailed: DefaultPairingHandler.Error.timedOut)
                self.pairingDelegate?.connection(self, pairingStatusChanged: .Unpaired)
            }
        }
        
        // Store peer's protocol version (default to 7 for backwards compatibility)
        self.peerProtocolVersion = (try? packet.getProtocolVersion()) ?? 7
        
        // Pass protocol version to pairing handler so it can generate correct verification codes
        self.pairingHandler!.setPeerProtocolVersion(self.peerProtocolVersion)
        
        // Note: pairingHandler's pairingDelegate and impersonateAs are NOT set because
        // Connection handles incoming pairing packets directly in handlePairingPacket(),
        // while outgoing pairing actions (requestPairing, acceptPairing, etc.) delegate
        // to pairingHandler. ConnectionPairingDelegate receives pairing events.
    }
    
    public func secureServer() {
        guard self.state == .Initializing else {
            Logger.network.error("secureServer called but connection initialization already finished (state: \(String(describing: self.state), privacy: .public))")
            return
        }
        guard !self.waitingToSecure && !self.shouldFinishInitializationWhenSecured else {
            Logger.network.debug("secureServer called but TLS already in progress or completed")
            return
        }
        guard self.identity != nil else {
            Logger.network.error("secureServer called but identity not set")
            assertionFailure("Identity expected to be known before securing connection")
            return
        }
        
        Logger.network.debug("Starting TLS handshake as SERVER for \(self, privacy: .public)")
        self.waitingToSecure = true
        self.performTLSUpgrade(role: .server)
    }
    
    public func secureClient() {
        guard self.state == .Initializing else {
            Logger.network.error("secureClient called but connection initialization already finished (state: \(String(describing: self.state), privacy: .public))")
            return
        }
        guard !self.waitingToSecure && !self.shouldFinishInitializationWhenSecured else {
            Logger.network.debug("secureClient called but TLS already in progress or completed")
            return
        }
        guard self.identity != nil else {
            Logger.network.error("secureClient called but identity not set")
            assertionFailure("Identity expected to be known before securing connection")
            return
        }
        
        Logger.network.debug("Starting TLS handshake as CLIENT for \(self, privacy: .public)")
        self.waitingToSecure = true
        self.performTLSUpgrade(role: .client)
    }
    
    public func finishInitialization() {
        guard self.state == .Initializing else {
            Logger.network.error("finishInitialization called but connection initialization already finished (state: \(String(describing: self.state), privacy: .public))")
            return
        }
        guard !self.shouldFinishInitializationWhenSecured else {
            Logger.network.debug("finishInitialization already called, ignoring duplicate")
            return
        }
        guard self.identity != nil else {
            Logger.network.error("finishInitialization called but identity not set")
            assertionFailure("Connection identity must be set before finishing initialization")
            return
        }

        if self.bluetoothMultiplexer != nil {
            // Bluetooth has no TLS handshake to wait for: trust was already
            // established from the identity packet's embedded certificate by
            // trustBluetoothPeer(), so open the connection right away.
            self.shouldFinishInitializationWhenSecured = true
            self.state = .Open
            Logger.network.debug("Connection \(self, privacy: .public) is now Open (Bluetooth)")
            return
        }

        guard self.waitingToSecure else {
            Logger.network.error("finishInitialization called before TLS was started for \(self, privacy: .public), closing connection")
            self.close()
            return
        }

        self.shouldFinishInitializationWhenSecured = true
        Logger.network.debug("Connection \(self, privacy: .public) waiting for TLS handshake to complete")

        self.observeNotifications()
    }

    /// Sends our identity over a Bluetooth connection, with our certificate
    /// embedded as PEM (there is no TLS handshake over Bluetooth to carry it
    /// instead, matching kdeconnect-kde's Bluetooth backend).
    public func sendBluetoothIdentity() {
        guard self.bluetoothMultiplexer != nil else { return }
        guard !self.hasSentBluetoothIdentity else { return }
        self.hasSentBluetoothIdentity = true
        _ = self.send(DataPacket.bluetoothIdentityPacket(config: self.config))
    }

    /// Establishes trust for a Bluetooth peer from the certificate embedded in
    /// its identity packet (already applied via `applyIdentity(packet:)`).
    /// Bluetooth's own link-layer encryption stands in for the TLS handshake
    /// TCP connections use, so this is the Bluetooth equivalent of
    /// `handleTLSEstablished()`. Returns false, and closes the connection, if
    /// a paired device's certificate does not match the one on file.
    @discardableResult
    public func trustBluetoothPeer() -> Bool {
        guard case .bluetooth = self.peerAddress else { return false }
        guard let identity = self.identity,
              let pem = identity.getCertificatePEM(),
              let peerCert = CertificateUtils.certificate(fromPEM: pem) else {
            Logger.network.error("trustBluetoothPeer called without a usable certificate in the peer's identity packet")
            return false
        }

        // KDE Connect certificates are issued to the device ID (CN = device id). Without
        // TLS, nothing else ties the certificate to the device ID the peer claims.
        var commonName: CFString?
        guard let deviceId = try? identity.getDeviceId(),
              SecCertificateCopyCommonName(peerCert, &commonName) == errSecSuccess,
              let commonName = commonName as String?, commonName == deviceId else {
            Logger.network.error("Bluetooth peer's certificate is not issued to the device ID it claims — closing connection")
            self.close()
            return false
        }

        self.peerCertificate = peerCert
        self.pairingHandler?.updateVerificationCode()

        if self.pairingHandler?.pairingStatus == .Paired {
            let deviceConfig = self.config.deviceConfig(for: deviceId)
            guard let savedCertificate = deviceConfig.certificate,
                  CertificateUtils.compareCertificates(savedCertificate, peerCert) else {
                Logger.network.error("Paired Bluetooth device certificate mismatch — closing connection")
                self.close()
                return false
            }

            // The certificate is public (the device shows it to anyone who connects), so
            // matching it doesn't prove this peer is the paired device. Pin the Bluetooth
            // address the paired device first connects from, and refuse any other address
            // claiming it. Bluetooth addresses are tied to the OS-level pairing, which needs
            // the user's confirmation on both devices.
            guard case .bluetooth(let address, _) = self.peerAddress else { return false }
            let normalizedAddress = address.lowercased()
            if deviceConfig.bluetoothAddress.isEmpty {
                deviceConfig.bluetoothAddress = normalizedAddress
                Logger.network.info("Pinned Bluetooth address \(normalizedAddress, privacy: .public) for paired device \(deviceId, privacy: .public)")
            } else if deviceConfig.bluetoothAddress != normalizedAddress {
                Logger.network.error("Bluetooth connection claiming paired device \(deviceId, privacy: .public) came from \(normalizedAddress, privacy: .public), not its pinned address — closing connection")
                self.close()
                return false
            }
        }

        return true
    }

    /// Try sending a packet with completion handler.
    public func send(_ dataPacket: DataPacket, whenCompleted: SendingCompletionHandler? = nil) -> Bool {
        if dataPacket.hasPayload() {
            return self.sendPayloadPacket(dataPacket, whenCompleted: whenCompleted)
        } else {
            return self.sendSimplePacket(dataPacket, whenCompleted: whenCompleted)
        }
    }
    
    public func send(_ dataPacket: DataPacket) -> Bool {
        return self.send(dataPacket, whenCompleted: nil)
    }
    
    public func readOnePacket() {
        self.packetsExpected = 1
        // NIO reads automatically via pipeline - just track expected count
    }
    
    public func readPackets() {
        self.packetsExpected = -1
        // NIO reads automatically via pipeline
    }
    
    public func reclaimUnsentPackets() -> [(dataPacket: DataPacket, completionHandler: SendingCompletionHandler?)] {
        assert(self.state == .Closed)
        return self.discardUnsentPackets(silently: true)
    }
    
    public func close() {
        self.channel?.close(promise: nil)
        self.bluetoothSocketDelegate?.bluetoothSocketClose()
    }

    public func closeAfterWriting() {
        if self.hasActiveUploadTasks {
            // Don't close yet - set flag to close after uploads complete
            Logger.network.debug("Connection: deferring close until uploads complete")
            self.shouldCloseAfterUploads = true
        } else if let channel = self.channel {
            channel.close(mode: .output, promise: nil)
        } else {
            // RFCOMM has no clean TCP-style half-close, so just close.
            self.bluetoothSocketDelegate?.bluetoothSocketClose()
        }
    }
    
    /// Returns true if there are active upload tasks that haven't completed yet.
    public var hasActiveUploadTasks: Bool {
        self.packetsSendingLock.lock()
        defer { self.packetsSendingLock.unlock() }
        return self.packetsSending.contains { info in
            if info.bluetoothUpload != nil {
                return info.payloadSent == nil
            }
            guard let uploadTask = info.uploadTask else { return false }
            return uploadTask.isStarted && info.payloadSent == nil
        }
    }
    
    /// Extracts active upload tasks from this connection for transfer to another owner.
    /// The tasks are removed from this connection and returned.
    /// This prevents the upload tasks from being closed when this connection closes.
    public func extractActiveUploadTasks() -> [UploadTask] {
        self.packetsSendingLock.lock()
        defer { self.packetsSendingLock.unlock() }
        
        var activeTasks: [UploadTask] = []
        var indicesToRemove: [Int] = []
        
        for (index, info) in self.packetsSending.enumerated() {
            if let uploadTask = info.uploadTask, uploadTask.isStarted && info.payloadSent == nil {
                activeTasks.append(uploadTask)
                indicesToRemove.append(index)
            }
        }
        
        // Remove extracted tasks from packetsSending (in reverse order to preserve indices)
        for index in indicesToRemove.reversed() {
            self.packetsSending.remove(at: index)
        }
        
        return activeTasks
    }
    
    /// Cancels the upload task for the given packet ID, if it is still in flight.
    /// Calling this triggers `uploadTask(_:finishedWithSuccess:false)` on the delegate.
    public func cancelUpload(forPacketId packetId: Int64) {
        packetsSendingLock.lock()
        let info = packetsSending.first(where: { $0.dataPacket.id == packetId })
        packetsSendingLock.unlock()
        info?.uploadTask?.cancel()
        info?.bluetoothUpload?.cancel()
    }
    
    /// Helper function to validate peer certificate.
    public func shouldTrustPeerCertificate(_ peerCertificate: SecCertificate) -> Bool {
        assert(self.identity != nil, "Identity expected to be known before securing connection")
        
        guard let deviceId = try? self.identity!.getDeviceId() else { return false }
        guard let savedCertificate = self.config.deviceConfig(for: deviceId).certificate else { return false }
        return CertificateUtils.compareCertificates(savedCertificate, peerCertificate)
    }
    
    // MARK: UploadTaskDelegate
    
    public func uploadTask(_ task: UploadTask, finishedWithSuccess payloadSent: Bool) {
        Logger.network.debug("uploadTask finishedWithSuccess:<\(payloadSent, privacy: .public)>")
        
        var packetInfoToFinalize: DataPacketSendingInfo?
        var packetSentValue: Bool?
        
        self.packetsSendingLock.lock()
        if let index = self.packetsSending.firstIndex(where: { $0.uploadTask === task }) {
            self.packetsSending[index].payloadSent = payloadSent
            
            if let packetSent = self.packetsSending[index].packetSent {
                packetInfoToFinalize = self.packetsSending.remove(at: index)
                packetSentValue = packetSent
            }
        }
        self.packetsSendingLock.unlock()
        
        if let packetInfo = packetInfoToFinalize, let packetSent = packetSentValue {
            self.finalizeSending(packet: packetInfo.dataPacket, completionHandler: packetInfo.completionHandler, packetSent: packetSent, payloadSent: payloadSent)
        }
        
        // If we were waiting to close and no more active uploads, close now
        if self.shouldCloseAfterUploads && !self.hasActiveUploadTasks {
            Logger.network.debug("Connection: all uploads complete, closing now")
            self.channel?.close(mode: .output, promise: nil)
        }
    }

    fileprivate func bluetoothUpload(_ upload: BluetoothPayloadUpload, finishedWithSuccess payloadSent: Bool) {
        Logger.network.debug("Bluetooth upload on channel \(upload.channelId, privacy: .public) finished, success: \(payloadSent, privacy: .public)")
        self.bluetoothUploads.removeValue(forKey: upload.channelId)

        var packetInfoToFinalize: DataPacketSendingInfo?
        var packetSentValue: Bool?

        self.packetsSendingLock.lock()
        if let index = self.packetsSending.firstIndex(where: { $0.bluetoothUpload === upload }) {
            self.packetsSending[index].payloadSent = payloadSent
            if let packetSent = self.packetsSending[index].packetSent {
                packetInfoToFinalize = self.packetsSending.remove(at: index)
                packetSentValue = packetSent
            }
        }
        self.packetsSendingLock.unlock()

        if let packetInfo = packetInfoToFinalize, let packetSent = packetSentValue {
            self.finalizeSending(packet: packetInfo.dataPacket, completionHandler: packetInfo.completionHandler, packetSent: packetSent, payloadSent: payloadSent)
        }

        if self.shouldCloseAfterUploads && !self.hasActiveUploadTasks {
            Logger.network.debug("Connection: all uploads complete, closing now")
            self.bluetoothSocketDelegate?.bluetoothSocketClose()
        }
    }

    fileprivate func bluetoothUpload(_ upload: BluetoothPayloadUpload, bytesSent: Int64, totalBytes: Int64?) {
        self.packetsSendingLock.lock()
        let packetInfo = self.packetsSending.first { $0.bluetoothUpload === upload }
        self.packetsSendingLock.unlock()

        guard let packetInfo = packetInfo else { return }
        self.delegate?.connection(self, uploadPayloadProgress: bytesSent, totalBytes: totalBytes, forPacket: packetInfo.dataPacket)
    }
    
    public func uploadTask(_ task: UploadTask, bytesSent: Int64, totalBytes: Int64?) {
        self.packetsSendingLock.lock()
        let packetInfo = self.packetsSending.first { $0.uploadTask === task }
        self.packetsSendingLock.unlock()
        
        guard let packetInfo = packetInfo else { return }
        self.delegate?.connection(self, uploadPayloadProgress: bytesSent, totalBytes: totalBytes, forPacket: packetInfo.dataPacket)
    }
    
    
    // MARK: Pairable
    
    public var pairingStatus: PairingStatus {
        guard self.state == .Open, let handler = self.pairingHandler else {
            return .Unpaired
        }
        return handler.pairingStatus
    }
    
    public func requestPairing() {
        guard self.state == .Open, let handler = self.pairingHandler else {
            Logger.network.error("requestPairing called but connection not open or pairingHandler not set")
            assertionFailure("Connection expected to be open with pairingHandler set")
            return
        }
        let previousStatus = handler.pairingStatus
        handler.requestPairing()
        
        // Notify delegate about pairing status change
        let newStatus = handler.pairingStatus
        if newStatus != previousStatus {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.pairingDelegate?.connection(self, pairingStatusChanged: newStatus)
            }
        }
    }
    
    public func acceptPairing() {
        guard self.state == .Open, let handler = self.pairingHandler else {
            Logger.network.error("acceptPairing called but connection not open or pairingHandler not set")
            assertionFailure("Connection expected to be open with pairingHandler set")
            return
        }
        handler.acceptPairing()
        
        // Notify delegate about pairing status change
        // (DefaultPairingHandler.pairingDelegate is nil for Connection, so we handle it here)
        if handler.pairingStatus == .Paired {
            self.rememberHwAddress()
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.pairingDelegate?.connection(self, pairingStatusChanged: .Paired)
            }
        }
    }
    
    public func declinePairing() {
        guard self.state == .Open, let handler = self.pairingHandler else {
            Logger.network.error("declinePairing called but connection not open or pairingHandler not set")
            assertionFailure("Connection expected to be open with pairingHandler set")
            return
        }
        handler.declinePairing()
        
        // Notify delegate about pairing status change
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.pairingDelegate?.connection(self, pairingStatusChanged: .Unpaired)
        }
    }
    
    public func unpair() {
        guard self.state == .Open, let handler = self.pairingHandler else {
            Logger.network.error("unpair called but connection not open or pairingHandler not set")
            assertionFailure("Connection expected to be open with pairingHandler set")
            return
        }
        handler.unpair()
        
        // Notify delegate about pairing status change
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.pairingDelegate?.connection(self, pairingStatusChanged: .Unpaired)
        }
    }
    
    public func updatePairingStatus(globalStatus: PairingStatus) {
        guard self.state == .Open, let handler = self.pairingHandler else {
            Logger.network.error("updatePairingStatus called but connection not open or pairingHandler not set")
            assertionFailure("Connection expected to be open with pairingHandler set")
            return
        }
        handler.updatePairingStatus(globalStatus: globalStatus)
    }
    
    // MARK: CustomStringConvertible
    
    public override var description: String {
        let id: String = (try? self.identity?.getDeviceId() ?? "") ?? ""
        let name: String = (try? self.identity?.getDeviceName() ?? "") ?? ""
        return "<Connection:\(self.peerAddress):\(id):\(name)>"
    }
    
    // MARK: Private - Connection Setup
    
    private func connectToAddress(_ address: SocketAddress) {
        let bootstrap = ClientBootstrap(group: self.eventLoopGroup)
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .withTCPKeepalive()
            .channelInitializer { [weak self] channel in
                guard let self = self else {
                    return channel.eventLoop.makeSucceededVoidFuture()
                }
                self.channel = channel
                return self.setupChannelPipeline(channel: channel)
            }
        
        // Convert to NIOCore.SocketAddress
        let targetAddress: NIOCore.SocketAddress
        let ipString: String
        if address.isIPv4 {
            // address.description for IPv4 is "ip:port", extract just the IP
            let desc = address.description
            ipString = String(desc.split(separator: ":").first ?? "")
        } else if address.isIPv6 {
            // address.description for IPv6 is "[ip]:port", extract just the IP
            // May include scope ID for link-local (e.g., "fe80::1234%en0")
            let desc = address.description
            if let start = desc.firstIndex(of: "["), let end = desc.firstIndex(of: "]") {
                ipString = String(desc[desc.index(after: start)..<end])
            } else {
                Logger.network.error("Failed to parse IPv6 address")
                return
            }
        } else {
            Logger.network.error("Unsupported address type")
            return
        }
        
        // Use NetworkUtils helper which supports IPv6 link-local addresses with scope IDs
        guard let socketAddress = NetworkUtils.createSocketAddress(address: ipString, port: Int(address.port)) else {
            Logger.network.error("Failed to create socket address for: \(ipString, privacy: .public)")
            return
        }
        targetAddress = socketAddress
        
        bootstrap.connect(to: targetAddress).whenComplete { [weak self] result in
            switch result {
            case .success(let channel):
                self?.channel = channel
                Logger.network.debug("Connection connected to \(String(describing: channel.remoteAddress), privacy: .public)")
            case .failure(let error):
                Logger.network.error("Connection failed to connect: \(error, privacy: .public)")
                self?.state = .Closed
            }
        }
    }
    
    @discardableResult
    private func setupChannelPipeline(channel: Channel) -> EventLoopFuture<Void> {
        // Create handlers - wrap decoder/encoder protocols in their handler types
        let decoder = ByteToMessageHandler(KDEConnectPacketDecoder())
        let encoder = MessageToByteHandler(RawDataEncoder())
        self.connectionHandler = ConnectionHandler(connection: self)
        
        // Add handlers to pipeline.
        do {
            try channel.pipeline.syncOperations.addHandler(decoder)
            try channel.pipeline.syncOperations.addHandler(encoder)
            try channel.pipeline.syncOperations.addHandler(self.connectionHandler!)
            return channel.eventLoop.makeSucceededVoidFuture()
        } catch {
            return channel.eventLoop.makeFailedFuture(error)
        }
    }
    
    // MARK: Private - TLS
    
    private func performTLSUpgrade(role: TLSRole) {
        guard let channel = self.channel else {
            Logger.network.error("Cannot upgrade to TLS: no channel")
            return
        }
        
        // Determine if this is a paired device
        let isPaired: Bool
        if let deviceId = try? self.identity?.getDeviceId() {
            isPaired = self.config.deviceConfig(for: deviceId).isPaired
        } else {
            isPaired = false
        }
        
        // Create trust handler
        self.trustHandler = TrustHandler(isPaired: isPaired)
        
        channel.eventLoop.execute { [weak self, weak channel] in
            guard let self = self, let channel = channel else { return }
            
            do {
                let sslHandler = try self.createSSLHandler(role: role)
                // Add SSL handler at the front of the pipeline.
                try channel.pipeline.syncOperations.addHandler(sslHandler, position: .first)
                Logger.network.debug("TLS handler added to pipeline as \(String(describing: role), privacy: .public), waiting for handshake...")
            } catch {
                Logger.network.error("Failed to add/create TLS handler: \(error, privacy: .public)")
                self.state = .Closed
                channel.close(promise: nil)
            }
        }
    }
    
    private func createSSLHandler(role: TLSRole) throws -> NIOSSLHandler {
        let tlsConfig = try createTLSConfiguration(role: role)
        let sslContext = try NIOSSLContext(configuration: tlsConfig)
        
        switch role {
        case .server:
            return NIOSSLServerHandler(
                context: sslContext,
                customVerificationCallback: trustHandler!.verificationCallback
            )
        case .client:
            return try NIOSSLClientHandler(
                context: sslContext,
                serverHostname: nil,
                customVerificationCallback: trustHandler!.verificationCallback
            )
        }
    }
    
    private func createTLSConfiguration(role: TLSRole) throws -> TLSConfiguration {
        // Extract certificate and private key from SecIdentity
        var certificate: SecCertificate?
        let certStatus = SecIdentityCopyCertificate(hostIdentity, &certificate)
        guard certStatus == errSecSuccess, let cert = certificate else {
            throw NIOSSLError.failedToLoadCertificate
        }
        
        var privateKey: SecKey?
        let keyStatus = SecIdentityCopyPrivateKey(hostIdentity, &privateKey)
        guard keyStatus == errSecSuccess, let key = privateKey else {
            throw NIOSSLError.failedToLoadPrivateKey
        }
        
        // Convert to NIOSSLCertificate and NIOSSLPrivateKey
        let certData = SecCertificateCopyData(cert) as Data
        let sslCert = try NIOSSLCertificate(bytes: Array(certData), format: .der)
        
        var error: Unmanaged<CFError>?
        guard let keyData = SecKeyCopyExternalRepresentation(key, &error) as Data? else {
            throw NIOSSLError.failedToLoadPrivateKey
        }
        
        let sslKey = try NIOSSLPrivateKey(bytes: Array(keyData), format: .der)
        
        var config: TLSConfiguration
        switch role {
        case .server:
            config = TLSConfiguration.makeServerConfiguration(
                certificateChain: [.certificate(sslCert)],
                privateKey: .privateKey(sslKey)
            )
            config.certificateVerification = .noHostnameVerification
        case .client:
            config = TLSConfiguration.makeClientConfiguration()
            config.certificateChain = [.certificate(sslCert)]
            config.privateKey = .privateKey(sslKey)
            config.certificateVerification = .noHostnameVerification
        }
        
        config.minimumTLSVersion = .tlsv12
        return config
    }
    
    // MARK: Private - Packet Handling
    
    fileprivate func handleReceivedData(_ data: Data) {
        guard var mutablePacket = DataPacket(data: data) else {
            Logger.network.error("Could not deserialize received data packet")
            return
        }
        
        if mutablePacket.payloadInfo != nil {
            switch self.peerAddress {
            case .ip:
                // Create DownloadTask for packets with payload
                // Extract host IP from peer address
                // IPv4 format: "ip:port", IPv6 format: "[ip]:port"
                let peerHost: String
                let addressDesc = self.peerAddress.description
                if addressDesc.hasPrefix("[") {
                    // IPv6: extract between brackets
                    if let endBracket = addressDesc.firstIndex(of: "]") {
                        peerHost = String(addressDesc[addressDesc.index(after: addressDesc.startIndex)..<endBracket])
                    } else {
                        peerHost = addressDesc
                    }
                } else {
                    // IPv4: extract before last colon
                    if let lastColon = addressDesc.lastIndex(of: ":") {
                        peerHost = String(addressDesc[..<lastColon])
                    } else {
                        peerHost = addressDesc
                    }
                }

                mutablePacket.downloadTask = DownloadTask(
                    packet: mutablePacket,
                    peerHost: peerHost,
                    hostIdentity: self.hostIdentity,
                    expectedPeerCertificate: self.peerCertificate,
                    eventLoopGroup: self.eventLoopGroup,
                    writeQueue: self.downloadQueue,
                    delegateQueue: .main
                )
            case .bluetooth:
                // The peer sends the payload on its own multiplexer channel,
                // named by payloadTransferInfo's "uuid", after this packet.
                if let multiplexer = self.bluetoothMultiplexer,
                   let uuidString = mutablePacket.payloadInfo?["uuid"] as? String,
                   let channelId = UUID(uuidString: uuidString) {
                    let task = DownloadTask(
                        bluetoothPacket: mutablePacket,
                        hostIdentity: self.hostIdentity,
                        eventLoopGroup: self.eventLoopGroup,
                        writeQueue: self.downloadQueue,
                        delegateQueue: .main,
                        closeChannel: { [weak multiplexer] in multiplexer?.closeChannel(channelId) }
                    )
                    self.bluetoothDownloads[channelId] = WeakDownloadTask(task)
                    mutablePacket.downloadTask = task
                } else {
                    Logger.network.error("Bluetooth packet type \(mutablePacket.type, privacy: .public) has a payload but no usable channel UUID, ignoring the payload")
                }
            }
        }
        
        self.handle(packet: mutablePacket)
        
        if self.packetsExpected > 0 {
            self.packetsExpected -= 1
        }
    }
    
    private func handle(packet: DataPacket) {
        // Never log the full packet, even in DEBUG - its body can carry SMS text,
        // notification content or other sensitive data, and os_log persists to disk.
        Logger.network.debug("handle(packet type: \(packet.type, privacy: .public), id: \(packet.id, privacy: .public)) [\(self, privacy: .public)]")
        
        // For protocol v8: intercept the peer's post-TLS identity packet.
        // After TLS, v8 connections stay in .Initializing until this arrives.
        // We must handle it BEFORE the .Initializing guard (which would forward
        // it to ConnectionProvider as a pre-TLS identity). Once we have the full
        // identity, transition to .Open
        if self.waitingForV8PostTLSIdentity && packet.isIdentityPacket {
            // Validate that deviceId and protocolVersion match the pre-TLS identity.
            /// Per the KDE Connect protocol spec: "If the `deviceId` or the `protocolVersion` don't match those used earlier to determine if the device is paired or not, the connection must be aborted."
            let preTLSDeviceId = try? self.identity?.getDeviceId()
            let postTLSDeviceId = try? packet.getDeviceId()
            if preTLSDeviceId != nil && postTLSDeviceId != preTLSDeviceId {
                Logger.network.error("v8 post-TLS deviceId mismatch: pre-TLS=\(preTLSDeviceId ?? "nil", privacy: .public) post-TLS=\(postTLSDeviceId ?? "nil", privacy: .public) — aborting connection")
                self.waitingForV8PostTLSIdentity = false
                self.close()
                return
            }
            let postTLSProtocolVersion = (try? packet.getProtocolVersion()) ?? self.peerProtocolVersion
            if postTLSProtocolVersion != self.peerProtocolVersion {
                Logger.network.error("v8 post-TLS protocolVersion mismatch: pre-TLS=\(self.peerProtocolVersion) post-TLS=\(postTLSProtocolVersion) — aborting connection")
                self.waitingForV8PostTLSIdentity = false
                self.close()
                return
            }
            
            self.identity = packet
            self.waitingForV8PostTLSIdentity = false
            self.peerProtocolVersion = postTLSProtocolVersion
            Logger.network.debug("Updated identity from v8 post-TLS packet for \(self, privacy: .public)")
            // Transition to Open now that we have the full identity.
            self.state = .Open
            Logger.network.debug("Connection \(self, privacy: .public) is now Open (v8 post-TLS identity received)")
            return
        }
        
        // During initialization, pass all packets to delegate (e.g., identity packet)
        // The delegate (ConnectionProvider) will call applyIdentity() and finish initialization
        if self.state == .Initializing {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.delegate?.connection(self, didReadPacket: packet)
            }
            return
        }
        
        // Handle pairing packets directly
        if packet.isPairingPacket {
            self.handlePairingPacket(packet)
            return
        }
        
        // Ignore duplicate identity packets after connection is already Open
        if packet.isIdentityPacket {
            Logger.network.debug("Ignoring identity packet on already-open connection \(self, privacy: .public)")
            return
        }
        
        // If not paired (but connection is Open), send unpair notification and don't process further
        // This prevents service packets from being processed on unpaired connections
        if self.pairingStatus != .Paired {
            if self.pairingStatus == .Unpaired {
                Logger.network.debug("Dropping packet from unpaired device, sending unpair notification")
                _ = self.send(DataPacket.unpairPacket())
            }
            return
        }
        
        // Pass to delegate for external handling
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.delegate?.connection(self, didReadPacket: packet)
        }
    }
    
    /// Handles pairing packets directly without using ConnectionDataPacketHandler.
    ///
    /// This replaces DefaultPairingHandler.handleDataPacket for Connection.
    private func handlePairingPacket(_ packet: DataPacket) {
        guard let pairingHandler = self.pairingHandler else { return }
        
        do {
            let pairFlag = try packet.getPairFlag()
            if pairFlag {
                switch pairingHandler.pairingStatus {
                case .Unpaired:
                    // Always call setPairingTimestamp to trigger verification code generation
                    // v7: timestamp is nil (packet doesn't include it) → generates code without timestamp
                    // v8: timestamp is required; missing/invalid timestamp is a protocol error
                    let requestTimestamp: Int64?
                    if self.peerProtocolVersion >= 8 {
                        // For protocol v8, a missing/invalid timestamp is a protocol error — reject pairing
                        requestTimestamp = try packet.getPairingTimestamp()
                    } else {
                        requestTimestamp = nil
                    }
                    pairingHandler.setPairingTimestamp(requestTimestamp)
                    
                    // Peer initiates pairing - notify delegate with PairingRequest
                    pairingHandler.setStatus(.RequestedByPeer)
                    let request = PairingRequest(connection: self)
                    DispatchQueue.main.async { [weak self] in
                        guard let self = self else { return }
                        self.pairingDelegate?.connection(self, receivedPairingRequest: request)
                    }
                    
                case .Requested:
                    // Peer accepted our request - store certificate and set paired
                    if let deviceId = try? self.identity?.getDeviceId() {
                        let deviceConfig = self.config.deviceConfig(for: deviceId)
                        if deviceConfig.certificate == nil {
                            deviceConfig.certificate = self.peerCertificate
                        }
                    }
                    pairingHandler.setStatus(.Paired)
                    if pairingHandler.pairingStatus != .Paired {
                        _ = self.send(DataPacket.unpairPacket())
                    } else {
                        self.rememberHwAddress()
                        DispatchQueue.main.async { [weak self] in
                            guard let self = self else { return }
                            self.pairingDelegate?.connection(self, pairingStatusChanged: .Paired)
                        }
                    }
                    
                case .Paired:
                    // Already paired - confirm to peer
                    self.acceptPairing()
                    
                case .RequestedByPeer:
                    // Already waiting for response
                    break
                }
            } else {
                // Peer declined or unpaired
                if pairingHandler.pairingStatus == .Requested {
                    DispatchQueue.main.async { [weak self] in
                        guard let self = self else { return }
                        self.pairingDelegate?.connection(self, pairingFailed: DefaultPairingHandler.Error.declinedByPeer)
                    }
                }
                pairingHandler.setStatus(.Unpaired)
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.pairingDelegate?.connection(self, pairingStatusChanged: .Unpaired)
                }
            }
        } catch {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.pairingDelegate?.connection(self, pairingFailed: error)
            }
        }
    }
    
    fileprivate func handleTLSEstablished() {
        Logger.network.debug("TLS handshake completed for \(self, privacy: .public)")
        self.waitingToSecure = false
        
        // Extract and store peer certificate for pairing
        if let trustHandler = self.trustHandler,
           let peerCert = trustHandler.peerCertificates.first {
            self.peerCertificate = SSLCertificateUtils.createSecCertificate(from: peerCert)
            
            // Generate protocol v8 pair verification code now that we have both certificates
            self.pairingHandler?.updateVerificationCode()
        }
        
        // Perform post-handshake certificate validation for paired devices
        // Note: We do NOT send unsolicited pair packets - TLS certificate validation is sufficient
        // to confirm pairing. Sending pair:true can confuse remote devices and cause them to unpair.
        if let trustHandler = self.trustHandler, self.pairingHandler?.pairingStatus == .Paired {
            guard let deviceId = try? self.identity?.getDeviceId(),
                  let savedCertificate = self.config.deviceConfig(for: deviceId).certificate else {
                Logger.network.error("Paired device has no saved certificate to verify against - closing connection")
                self.close()
                return
            }
            let validator = PostHandshakeValidator(expectedCertificate: savedCertificate)
            if !validator.validate(peerCertificates: trustHandler.peerCertificates) {
                Logger.network.error("Post-handshake certificate validation failed - closing connection")
                self.close()
                return
            }
            Logger.network.debug("Post-handshake certificate validation succeeded for paired device")
        }
        
        if self.shouldFinishInitializationWhenSecured {
            if self.peerProtocolVersion >= 8 {
                // Protocol v8 requires both sides to exchange identity again over TLS.
                // Send our full identity now. Stay in .Initializing — the peer's
                // post-TLS identity (with capabilities, deviceName, etc.) will arrive
                // shortly and handle(packet:) will transition to .Open.
                Logger.network.debug("Sending post-TLS identity for v8, waiting for peer's full identity")
                self.waitingForV8PostTLSIdentity = true
                _ = self.send(DataPacket.identityPacket(config: self.config))
            } else {
                self.state = .Open
                Logger.network.debug("Connection \(self, privacy: .public) is now Open (after TLS)")
            }
        }
    }
    
    fileprivate func handleChannelInactive() {
        self.state = .Closed
        _ = self.discardUnsentPackets(silently: true)
        // Nothing will ever drain these now; discardUnsentPackets already
        // finalized their packetsSending entries as unsent.
        self.bluetoothDefaultChannelPendingWrites.removeAll()
    }

    // MARK: Public - Bluetooth transport

    /// Starts the Bluetooth multiplexing handshake. Call this only after
    /// `bluetoothSocketDelegate` is set - see the Bluetooth initializer's
    /// doc comment for why.
    public func startBluetoothMultiplexer() {
        self.bluetoothMultiplexer?.start()
    }

    /// Feeds raw bytes read from the underlying RFCOMM socket into the
    /// multiplexing protocol. Called by the Bluetooth socket wrapper
    /// (`bluetoothSocketDelegate`'s counterpart) as data arrives.
    public func bluetoothSocketDidReceive(_ data: Data) {
        self.bluetoothMultiplexer?.didReceive(data)
    }

    /// Notifies the connection that the underlying RFCOMM socket has closed.
    /// Called by the Bluetooth socket wrapper; mirrors `handleChannelInactive()`.
    public func bluetoothSocketDidClose() {
        self.bluetoothMultiplexer?.handleUnderlyingConnectionClosed()
        self.handleChannelInactive()
    }

    /// Splits the default channel's raw byte stream into newline-delimited
    /// packets, mirroring `KDEConnectPacketDecoder`'s framing for the TCP path.
    fileprivate func handleBluetoothChannelData(_ data: Data) {
        self.bluetoothIncomingBuffer.append(data)

        while let newlineIndex = self.bluetoothIncomingBuffer.firstIndex(of: 0x0A) {
            let packetData = self.bluetoothIncomingBuffer[self.bluetoothIncomingBuffer.startIndex..<newlineIndex]
            self.bluetoothIncomingBuffer.removeSubrange(self.bluetoothIncomingBuffer.startIndex...newlineIndex)
            self.handleReceivedData(Data(packetData))
        }
    }
    
    fileprivate func handleWriteComplete(tag: Int) {
        var packetInfoToFinalize: DataPacketSendingInfo?
        var payloadSentValue: Bool?
        
        self.packetsSendingLock.lock()
        if let index = self.packetsSending.firstIndex(where: { Int($0.dataPacket.id) == tag }) {
            self.packetsSending[index].packetSent = true
            
            if let payloadSent = self.packetsSending[index].payloadSent {
                packetInfoToFinalize = self.packetsSending.remove(at: index)
                payloadSentValue = payloadSent
            }
        }
        self.packetsSendingLock.unlock()
        
        if let packetInfo = packetInfoToFinalize, let payloadSent = payloadSentValue {
            self.finalizeSending(packet: packetInfo.dataPacket, completionHandler: packetInfo.completionHandler, packetSent: true, payloadSent: payloadSent)
        }
    }
    
    // MARK: Private - Sending
    
    private func sendSimplePacket(_ packet: DataPacket, whenCompleted: SendingCompletionHandler? = nil) -> Bool {
        guard let bytes = try? packet.serialize() else {
            Logger.network.error("Failed to serialize packet type: \(packet.type, privacy: .public)")
            self.finalizeSending(packet: packet, completionHandler: whenCompleted, packetSent: false, payloadSent: false)
            return true
        }
        let data = Data(bytes)

        if let multiplexer = self.bluetoothMultiplexer {
            #if DEBUG
                Logger.network.debug("send(:\(String(describing: packet), privacy: .public) whenCompleted:\(String(describing: whenCompleted), privacy: .public)) [\(String(describing: self), privacy: .public)]")
            #else
                Logger.network.debug("send(type: \(packet.type, privacy: .public), id: \(packet.id, privacy: .public)) [\(String(describing: self), privacy: .public)]")
            #endif

            let info = DataPacketSendingInfo(dataPacket: packet, uploadTask: nil, completionHandler: whenCompleted)
            self.packetsSendingLock.lock()
            self.packetsSending.append(info)
            self.packetsSendingLock.unlock()

            // Queueing into the multiplexer doesn't mean the bytes reached the
            // peer - it may hold them back for a while waiting on write credit.
            // Wait for didWriteBytes (routed to handleBluetoothDefaultChannelWriteProgress
            // below) before reporting this packet sent, the same way the TCP
            // path below waits for writeAndFlush's own completion.
            self.bluetoothDefaultChannelPendingWrites.append((tag: Int(packet.id), remainingBytes: data.count))
            multiplexer.write(data, toChannel: BluetoothConstants.defaultChannelUUID)
            return true
        }

        guard let channel = self.channel else {
            self.finalizeSending(packet: packet, completionHandler: whenCompleted, packetSent: false, payloadSent: false)
            return true
        }

        #if DEBUG
            Logger.network.debug("send(:\(String(describing: packet), privacy: .public) whenCompleted:\(String(describing: whenCompleted), privacy: .public)) [\(String(describing: self), privacy: .public)]")
        #else
            Logger.network.debug("send(type: \(packet.type, privacy: .public), id: \(packet.id, privacy: .public)) [\(String(describing: self), privacy: .public)]")
        #endif

        let info = DataPacketSendingInfo(dataPacket: packet, uploadTask: nil, completionHandler: whenCompleted)
        self.packetsSendingLock.lock()
        self.packetsSending.append(info)
        self.packetsSendingLock.unlock()

        // Write Data directly so RawDataEncoder can process it
        channel.writeAndFlush(data).whenComplete { [weak self] result in
            switch result {
            case .success:
                self?.handleWriteComplete(tag: Int(packet.id))
            case .failure(let error):
                Logger.network.error("Failed to write packet: \(error, privacy: .public)")
            }
        }

        return true
    }
    
    private func sendPayloadPacket(_ packet: DataPacket, whenCompleted: SendingCompletionHandler? = nil) -> Bool {
        if let multiplexer = self.bluetoothMultiplexer {
            return self.sendBluetoothPayloadPacket(packet, multiplexer: multiplexer, whenCompleted: whenCompleted)
        }
        guard self.channel != nil else {
            self.finalizeSending(packet: packet, completionHandler: whenCompleted, packetSent: false, payloadSent: false)
            return true
        }
        
        // Get the peer certificate for verification during payload transfer
        let peerCertificate: SecCertificate?
        if let deviceId = try? self.identity?.getDeviceId() {
            peerCertificate = self.config.deviceConfig(for: deviceId).certificate
        } else {
            peerCertificate = nil
        }
        
        // Create upload task
        guard let uploadTask = UploadTask(
            packet: packet,
            hostIdentity: self.hostIdentity,
            expectedPeerCertificate: peerCertificate,
            eventLoopGroup: self.eventLoopGroup,
            delegateQueue: .main
        ) else {
            Logger.network.error("Failed to create upload task for packet type: \(packet.type, privacy: .public)")
            self.finalizeSending(packet: packet, completionHandler: whenCompleted, packetSent: false, payloadSent: false)
            return true
        }
        
        uploadTask.delegate = self
        
        // Add payload info to the packet
        var payloadPacket = packet
        payloadPacket.payloadInfo = uploadTask.payloadInfo
        
        // Serialize and send the packet
        guard let bytes = try? payloadPacket.serialize() else {
            Logger.network.error("Failed to serialize payload packet type: \(packet.type, privacy: .public)")
            uploadTask.close()
            self.finalizeSending(packet: packet, completionHandler: whenCompleted, packetSent: false, payloadSent: false)
            return true
        }
        
        let data = Data(bytes)
        let info = DataPacketSendingInfo(dataPacket: payloadPacket, uploadTask: uploadTask, completionHandler: whenCompleted)
        self.packetsSendingLock.lock()
        self.packetsSending.append(info)
        self.packetsSendingLock.unlock()
        
        Logger.network.debug("Sending payload packet type: \(packet.type, privacy: .public) with payload on port \(uploadTask.payloadInfo["port"] as? UInt16 ?? 0, privacy: .public)")
        
        self.channel!.writeAndFlush(data).whenComplete { [weak self] result in
            switch result {
            case .success:
                self?.handleWriteComplete(tag: Int(payloadPacket.id))
            case .failure(let error):
                Logger.network.error("Failed to write payload packet: \(error, privacy: .public)")
                uploadTask.close()
            }
        }
        
        return true
    }
    
    /// Sends a packet with a payload over Bluetooth, the way KDE Connect does:
    /// open a new multiplexer channel, name it in the packet's
    /// payloadTransferInfo, send the packet, then stream the payload on that
    /// channel and close it.
    private func sendBluetoothPayloadPacket(_ packet: DataPacket, multiplexer: ConnectionMultiplexer, whenCompleted: SendingCompletionHandler?) -> Bool {
        guard let payload = packet.payload else {
            self.finalizeSending(packet: packet, completionHandler: whenCompleted, packetSent: false, payloadSent: false)
            return true
        }

        let channelId = multiplexer.openChannel()
        var payloadPacket = packet
        payloadPacket.payloadInfo = ["uuid": channelId.uuidString.lowercased() as AnyObject]

        guard let bytes = try? payloadPacket.serialize() else {
            Logger.network.error("Failed to serialize payload packet type: \(packet.type, privacy: .public)")
            multiplexer.closeChannel(channelId)
            self.finalizeSending(packet: packet, completionHandler: whenCompleted, packetSent: false, payloadSent: false)
            return true
        }

        let upload = BluetoothPayloadUpload(channelId: channelId, payload: payload, payloadSize: packet.payloadSize, multiplexer: multiplexer)
        upload.onProgress = { [weak self, weak upload] sent, total in
            guard let self = self, let upload = upload else { return }
            self.bluetoothUpload(upload, bytesSent: sent, totalBytes: total)
        }
        upload.onFinished = { [weak self, weak upload] success in
            guard let self = self, let upload = upload else { return }
            self.bluetoothUpload(upload, finishedWithSuccess: success)
        }
        self.bluetoothUploads[channelId] = upload

        let info = DataPacketSendingInfo(dataPacket: payloadPacket, uploadTask: nil, bluetoothUpload: upload, completionHandler: whenCompleted)
        self.packetsSendingLock.lock()
        self.packetsSending.append(info)
        self.packetsSendingLock.unlock()

        Logger.network.debug("Sending payload packet type: \(packet.type, privacy: .public) with payload on Bluetooth channel \(channelId, privacy: .public)")
        multiplexer.write(Data(bytes), toChannel: BluetoothConstants.defaultChannelUUID)
        self.handleWriteComplete(tag: Int(payloadPacket.id))
        upload.start()
        return true
    }

    fileprivate func handleBluetoothPayloadChannelData(_ data: Data, channelId: UUID) {
        guard let task = self.bluetoothDownloads[channelId]?.task else {
            // Nobody kept the download; closing the channel stops the peer sending.
            self.bluetoothDownloads.removeValue(forKey: channelId)
            self.bluetoothMultiplexer?.closeChannel(channelId)
            return
        }
        task.handleBluetoothData(data)
    }

    fileprivate func handleBluetoothPayloadChannelClosed(_ channelId: UUID) {
        if let download = self.bluetoothDownloads.removeValue(forKey: channelId) {
            download.task?.handleBluetoothChannelClosed()
        }
        self.bluetoothUploads[channelId]?.channelClosed()
    }

    fileprivate func handleBluetoothPayloadChannelWrite(_ amount: Int, channelId: UUID) {
        self.bluetoothUploads[channelId]?.didWrite(amount)
    }

    /// The multiplexer actually wrote `amount` bytes of the default channel's
    /// queued data to the peer. Drains that many bytes off the front of
    /// `bluetoothDefaultChannelPendingWrites` (oldest first, matching the order
    /// bytes were queued in), firing `handleWriteComplete` for each packet
    /// whose bytes have now fully gone out.
    fileprivate func handleBluetoothDefaultChannelWriteProgress(_ amount: Int) {
        var remaining = amount
        while remaining > 0, !self.bluetoothDefaultChannelPendingWrites.isEmpty {
            if self.bluetoothDefaultChannelPendingWrites[0].remainingBytes <= remaining {
                let entry = self.bluetoothDefaultChannelPendingWrites.removeFirst()
                remaining -= entry.remainingBytes
                self.handleWriteComplete(tag: entry.tag)
            } else {
                self.bluetoothDefaultChannelPendingWrites[0].remainingBytes -= remaining
                remaining = 0
            }
        }
    }

    private func finalizeSending(packet: DataPacket, completionHandler: SendingCompletionHandler?, packetSent: Bool, payloadSent: Bool) {
        DispatchQueue.main.async { [weak self] in
            completionHandler?(packetSent, payloadSent)
            if packetSent, let self = self {
                self.delegate?.connection(self, didSendPacket: packet, uploadedPayload: payloadSent)
            }
        }
    }
    
    /// Sends a keepalive packet.
    public func sendKeepAlivePacket() {
        let packet = DataPacket(type: "soduto.keepalive", body: [:])
        _ = send(packet)
    }
    
    // MARK: Private - Utilities
    
    private func rememberHwAddress() {
        guard self.pairingStatus == .Paired else { return }
        guard let deviceId = (try? self.identity?.getDeviceId()) ?? nil else { return }
        // Only IP connections have an ARP-table hardware address to look up;
        // Bluetooth connections already have a stable address of their own.
        guard case .ip(let ipAddress) = self.peerAddress else { return }
        guard let hwAddress = NetworkUtils.hwAddress(for: ipAddress) else { return }

        self.config.deviceConfig(for: deviceId).addHwAddress(hwAddress)
    }
    
    private func observeNotifications() {
        let portObserver = NotificationCenter.default.addObserver(forName: PayloadPortRegistry.portReleaseNotification, object: nil, queue: nil) { [weak self] _ in
            if let self = self {
                DispatchQueue.main.async {
                    self.delegate?.connectionCapacityChanged(self)
                }
            }
        }
        let networkObserver = NotificationCenter.default.addObserver(forName: ConnectionProvider.networkBecameReachableNotification, object: nil, queue: nil) { [weak self] _ in
            self?.sendKeepAlivePacket()
        }
        self.notificationObservers = [portObserver, networkObserver]
    }
    
    private func discardUnsentPackets(silently: Bool) -> [(dataPacket: DataPacket, completionHandler: SendingCompletionHandler?)] {
        var results: [(dataPacket: DataPacket, completionHandler: SendingCompletionHandler?)] = []
        var infosToDiscard: [DataPacketSendingInfo] = []
        
        self.packetsSendingLock.lock()
        for info in self.packetsSending {
            guard info.packetSent == nil && info.uploadTask?.isStarted != true else { continue }
            infosToDiscard.append(info)
            results.append((dataPacket: info.dataPacket, completionHandler: info.completionHandler))
        }
        self.packetsSending = self.packetsSending.filter { $0.packetSent != nil || $0.uploadTask?.isStarted == true }
        self.packetsSendingLock.unlock()
        
        // Process outside the lock
        for info in infosToDiscard {
            info.uploadTask?.close()
            if !silently {
                self.finalizeSending(packet: info.dataPacket, completionHandler: info.completionHandler, packetSent: false, payloadSent: false)
            }
        }
        
        return results
    }
    
    private class func createDispatchQueue(withLabel label: String) -> DispatchQueue {
        return DispatchQueue(label: label, qos: .background, autoreleaseFrequency: .workItem)
    }
}

// MARK: - Connection Handler

/// Channel handler for Connection that receives decoded packets.
private final class ConnectionHandler: ChannelInboundHandler {
    typealias InboundIn = Data
    
    private weak var connection: Connection?
    
    init(connection: Connection) {
        self.connection = connection
    }
    
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let packetData = unwrapInboundIn(data)
        connection?.handleReceivedData(packetData)
    }
    
    func channelInactive(context: ChannelHandlerContext) {
        connection?.handleChannelInactive()
    }
    
    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let tlsEvent = event as? TLSUserEvent {
            switch tlsEvent {
            case .handshakeCompleted:
                connection?.handleTLSEstablished()
            case .shutdownCompleted:
                break
            }
        }
        context.fireUserInboundEventTriggered(event)
    }
    
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        Logger.network.error("Connection error: \(error, privacy: .public)")
        context.close(promise: nil)
    }
}

/// Bridges `ConnectionMultiplexer`'s callbacks to `Connection`, the Bluetooth
/// counterpart of `ConnectionHandler` above.
private final class BluetoothMultiplexerHandler: ConnectionMultiplexerDelegate {

    private weak var connection: Connection?

    init(connection: Connection) {
        self.connection = connection
    }

    func multiplexer(_ multiplexer: ConnectionMultiplexer, didProduceOutgoingData data: Data) {
        connection?.bluetoothSocketDelegate?.bluetoothSocketWrite(data)
    }

    func multiplexer(_ multiplexer: ConnectionMultiplexer, didOpenChannel channelId: UUID) {
        // The peer opens a channel just before sending a packet whose payload
        // goes on it; the payload's DownloadTask is set up when that packet
        // arrives, which is always before any data on the channel.
    }

    func multiplexer(_ multiplexer: ConnectionMultiplexer, channel channelId: UUID, didReceiveData data: Data) {
        if channelId == BluetoothConstants.defaultChannelUUID {
            connection?.handleBluetoothChannelData(data)
        } else {
            connection?.handleBluetoothPayloadChannelData(data, channelId: channelId)
        }
    }

    func multiplexer(_ multiplexer: ConnectionMultiplexer, didCloseChannel channelId: UUID) {
        if channelId == BluetoothConstants.defaultChannelUUID {
            connection?.handleChannelInactive()
        } else {
            connection?.handleBluetoothPayloadChannelClosed(channelId)
        }
    }

    func multiplexer(_ multiplexer: ConnectionMultiplexer, channel channelId: UUID, didWriteBytes amount: Int) {
        if channelId == BluetoothConstants.defaultChannelUUID {
            connection?.handleBluetoothDefaultChannelWriteProgress(amount)
        } else {
            connection?.handleBluetoothPayloadChannelWrite(amount, channelId: channelId)
        }
    }
}

/// Weak reference to a Bluetooth `DownloadTask`, for `Connection.bluetoothDownloads`.
private struct WeakDownloadTask {
    weak var task: DownloadTask?
    init(_ task: DownloadTask) { self.task = task }
}

/// Streams one payload to the peer over a Bluetooth multiplexer channel, the
/// Bluetooth counterpart of `UploadTask`. Reads the payload in pieces, keeping
/// only a bounded amount queued in the multiplexer while it waits for the
/// peer's flow-control credit, and closes the channel once everything is read.
/// Runs on the main queue, like the rest of the Bluetooth transport.
public final class BluetoothPayloadUpload {

    private static let chunkSize = 16 * 1024
    private static let maxQueuedBytes: Int64 = 64 * 1024
    private static let progressInterval: TimeInterval = 0.5

    let channelId: UUID
    var onProgress: ((_ bytesSent: Int64, _ totalBytes: Int64?) -> Void)?
    var onFinished: ((_ success: Bool) -> Void)?

    private let payload: InputStream
    private let payloadSize: Int64?
    private weak var multiplexer: ConnectionMultiplexer?

    /// Bytes read from the payload and handed to the multiplexer.
    private var bytesQueued: Int64 = 0
    /// Bytes the multiplexer has actually written to the peer.
    private var bytesSent: Int64 = 0
    private var reachedEnd = false
    private var isFinished = false
    private var isFilling = false
    private var lastProgressReport = Date.distantPast
    private var readBuffer = [UInt8](repeating: 0, count: BluetoothPayloadUpload.chunkSize)

    init(channelId: UUID, payload: InputStream, payloadSize: Int64?, multiplexer: ConnectionMultiplexer) {
        self.channelId = channelId
        self.payload = payload
        self.payloadSize = payloadSize
        self.multiplexer = multiplexer
    }

    func start() {
        self.payload.open()
        self.fill()
    }

    func cancel() {
        guard !self.isFinished else { return }
        self.finish(success: false)
        self.multiplexer?.closeChannel(self.channelId)
    }

    func didWrite(_ amount: Int) {
        self.bytesSent += Int64(amount)
        let now = Date()
        if now.timeIntervalSince(self.lastProgressReport) >= Self.progressInterval {
            self.lastProgressReport = now
            self.onProgress?(self.bytesSent, self.payloadSize)
        }
        self.fill()
    }

    /// The channel closed: after the last byte was flushed if we closed it,
    /// or early if the peer or connection went away.
    func channelClosed() {
        guard !self.isFinished else { return }
        self.finish(success: self.reachedEnd && self.bytesSent >= self.bytesQueued)
    }

    private func fill() {
        // write(_:toChannel:) can report writes synchronously, which calls back in here.
        guard !self.isFilling else { return }
        self.isFilling = true
        defer { self.isFilling = false }

        while !self.isFinished && !self.reachedEnd && self.bytesQueued - self.bytesSent < Self.maxQueuedBytes {
            var toRead = Self.chunkSize
            if let payloadSize = self.payloadSize {
                toRead = Int(min(Int64(toRead), payloadSize - self.bytesQueued))
            }
            let read = toRead > 0 ? self.payload.read(&self.readBuffer, maxLength: toRead) : 0
            if read < 0 {
                Logger.network.error("Bluetooth upload: payload read failed: \(String(describing: self.payload.streamError), privacy: .public)")
                self.cancel()
                return
            }
            if read == 0 {
                self.reachedEnd = true
                self.payload.close()
                // Sent once everything queued has been written.
                self.multiplexer?.closeChannel(self.channelId)
                return
            }
            self.bytesQueued += Int64(read)
            self.multiplexer?.write(Data(self.readBuffer[0..<read]), toChannel: self.channelId)
        }
    }

    private func finish(success: Bool) {
        self.isFinished = true
        self.payload.close()
        self.onProgress?(self.bytesSent, self.payloadSize)
        self.onFinished?(success)
    }
}
