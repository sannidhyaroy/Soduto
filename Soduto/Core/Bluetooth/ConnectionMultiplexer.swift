//
//  ConnectionMultiplexer.swift
//  Soduto
//
//  Created by Claude on 2026-12-07.
//  Copyright © 2026 Soduto. All rights reserved.
//

import Foundation

/// Receives events from a `ConnectionMultiplexer`: outgoing bytes to push to the
/// underlying Bluetooth RFCOMM socket, and data/lifecycle events for channels.
///
/// All calls happen synchronously, on whatever queue drives the multiplexer
/// (`didReceive(_:)` / `write(_:toChannel:)` / etc.) — this class does no
/// dispatching of its own.
public protocol ConnectionMultiplexerDelegate: AnyObject {

    /// The multiplexer encoded a protocol message that must be written to the
    /// underlying socket, in order, with nothing else interleaved ahead of it.
    func multiplexer(_ multiplexer: ConnectionMultiplexer, didProduceOutgoingData data: Data)

    /// The peer opened a new channel (e.g. for a payload transfer it is about to
    /// start). This never fires for the implicit default channel, which is always
    /// available at `BluetoothConstants.defaultChannelUUID` without any wire traffic.
    func multiplexer(_ multiplexer: ConnectionMultiplexer, didOpenChannel channelId: UUID)

    /// Data arrived on a channel. The delegate is expected to consume it
    /// synchronously (e.g. append to a line-based packet decoder, or a payload
    /// sink); read credit for more data is granted right after this call returns.
    func multiplexer(_ multiplexer: ConnectionMultiplexer, channel channelId: UUID, didReceiveData data: Data)

    /// A channel was closed, locally or by the peer. No further data will arrive
    /// or be deliverable for this channel id.
    func multiplexer(_ multiplexer: ConnectionMultiplexer, didCloseChannel channelId: UUID)

    /// Some previously-queued bytes for a channel were actually handed to the
    /// peer (subject to flow-control credit); write buffer shrank by `amount`.
    func multiplexer(_ multiplexer: ConnectionMultiplexer, channel channelId: UUID, didWriteBytes amount: Int)
}

/// A transport-agnostic implementation of KDE Connect's Bluetooth multiplexing
/// protocol (protocol version 1), used to run multiple independent, flow-controlled
/// byte streams ("channels") over a single Bluetooth RFCOMM connection.
///
/// This class has no IOBluetooth dependency: it only encodes/decodes bytes and
/// tracks channel/credit state, so it can run (and be unit-tested) on any
/// platform. The actual RFCOMM socket plumbing lives in a separate transport
/// class that feeds bytes in via `didReceive(_:)` and writes bytes out via
/// `didProduceOutgoingData`.
///
/// Wire format mirrors `kdeconnect-kde`'s `core/backends/bluetooth/connectionmultiplexer.cpp`
/// and the accompanying `Multiplexing protocol.md`, so real KDE Connect peers
/// (desktop Linux, Android) can talk to Soduto over Bluetooth.
public final class ConnectionMultiplexer {

    // MARK: Types

    private enum MessageType: UInt8 {
        case protocolVersion = 0
        case openChannel = 1
        case closeChannel = 2
        case read = 3
        case write = 4
    }

    private final class ChannelState {
        /// Bytes queued locally, waiting for write credit from the peer.
        var writeBuffer = Data()
        /// Bytes the peer has told us we may still send without more credit.
        var freeWriteAmount = 0
        /// Bytes we have told the peer it may still send us without asking again.
        var requestedReadAmount = 0
        /// False once the channel has been closed (locally or by the peer).
        var connected = true
        /// True once the local side asked to close, but writeBuffer wasn't empty yet.
        var closeAfterWrite = false
    }

    // MARK: Constants

    /// 1 byte message type + 2 bytes length (big-endian) + 16 bytes channel UUID.
    private static let headerSize = 19

    /// Matches kdeconnect-kde's `MultiplexChannelState::BUFFER_SIZE`: how much
    /// unread data (expressed as outstanding read credit) a channel keeps itself
    /// topped up to.
    private static let channelBufferSize = 4096

    /// The length field is 2 bytes, so a single `MESSAGE_WRITE` can carry at most this much payload.
    private static let maxMessageBodySize = Int(UInt16.max)

    // MARK: Properties

    public weak var delegate: ConnectionMultiplexerDelegate?

    /// Whether we've received the peer's `MESSAGE_PROTOCOL_VERSION`, and it's
    /// compatible with the version we speak. Informational only — matching real
    /// KDE Connect release builds, we don't gate message processing on this,
    /// since well-behaved peers always send it first anyway.
    public private(set) var receivedCompatibleProtocolVersion = false

    private var channels: [UUID: ChannelState] = [:]
    private var incomingBuffer = Data()
    private var didStart = false

    // MARK: Init

    public init() {
    }

    // MARK: Public API

    /// Begins the protocol: sends `MESSAGE_PROTOCOL_VERSION` and opens the
    /// implicit default channel.
    ///
    /// Must be called once, after `delegate` has been set - which rules out
    /// doing this from `init` itself: a caller cannot assign `delegate` until
    /// after `init` has already returned, so anything sent from `init` would
    /// silently go nowhere. Safe to call only once; later calls are ignored.
    public func start() {
        guard !didStart else { return }
        didStart = true
        sendProtocolVersion()
        // The default channel needs no OPEN_CHANNEL handshake on either side.
        addChannel(BluetoothConstants.defaultChannelUUID, sendsOpenMessage: false)
    }

    /// Feed bytes freshly read from the underlying RFCOMM socket. Parses as many
    /// complete protocol messages as are available, dispatching to `delegate`.
    public func didReceive(_ data: Data) {
        incomingBuffer.append(data)
        while tryParseMessage() {}
    }

    /// Opens a new channel (e.g. to start a payload transfer) and tells the peer
    /// about it. Returns the randomly-chosen channel id to use with `write`/`closeChannel`.
    @discardableResult
    public func openChannel() -> UUID {
        let channelId = UUID()
        addChannel(channelId, sendsOpenMessage: true)
        return channelId
    }

    /// Queues data to send on a channel. Subject to flow-control credit: data
    /// may be held locally (and sent in pieces) until the peer grants enough
    /// `MESSAGE_READ` credit. Silently dropped if the channel is unknown or closed.
    public func write(_ data: Data, toChannel channelId: UUID) {
        guard let channel = channels[channelId], channel.connected else { return }
        channel.writeBuffer.append(data)
        flushWrite(channelId: channelId, channel: channel)
    }

    /// Requests that a channel be closed. If there's still unsent data queued for
    /// it, the actual `MESSAGE_CLOSE_CHANNEL` is deferred until that data has been
    /// flushed (matching upstream's "don't lose the tail of a quickly-closed channel" behavior).
    public func closeChannel(_ channelId: UUID) {
        guard let channel = channels[channelId] else { return }
        channel.closeAfterWrite = true
        guard channel.writeBuffer.isEmpty else { return }
        finishClosingChannel(channelId, channel: channel)
    }

    /// Call when the underlying RFCOMM connection itself has closed. Tears down
    /// every channel without attempting to send any more wire messages.
    public func handleUnderlyingConnectionClosed() {
        let ids = Array(channels.keys)
        channels.removeAll()
        for id in ids {
            delegate?.multiplexer(self, didCloseChannel: id)
        }
    }

    // MARK: Private - receiving

    /// Tries to parse and dispatch a single message from `incomingBuffer`.
    /// Returns true (and consumes the message) only if a complete message was available.
    private func tryParseMessage() -> Bool {
        guard incomingBuffer.count >= Self.headerSize else { return false }

        let base = incomingBuffer.startIndex
        let rawType = incomingBuffer[base]
        let length = Int(incomingBuffer[base + 1]) << 8 | Int(incomingBuffer[base + 2])

        guard incomingBuffer.count >= Self.headerSize + length else { return false }

        let uuidData = incomingBuffer.subdata(in: (base + 3)..<(base + 19))
        let body = length > 0 ? incomingBuffer.subdata(in: (base + 19)..<(base + 19 + length)) : Data()
        incomingBuffer.removeFirst(Self.headerSize + length)

        guard let channelId = UUID(bluetoothWireBytes: uuidData) else { return true }
        guard let messageType = MessageType(rawValue: rawType) else {
            // Unknown message type: the protocol doc asks implementers to tolerate
            // future message types rather than desync, so just drop it.
            return true
        }

        switch messageType {
        case .protocolVersion:
            handleProtocolVersion(body)
        case .openChannel:
            handleOpenChannel(channelId)
        case .closeChannel:
            handleCloseChannel(channelId)
        case .read:
            handleRead(channelId, body: body)
        case .write:
            handleWrite(channelId, body: body)
        }
        return true
    }

    private func handleProtocolVersion(_ body: Data) {
        guard body.count >= 4 else { return }
        let base = body.startIndex
        let lowest = UInt16(body[base]) << 8 | UInt16(body[base + 1])
        let highest = UInt16(body[base + 2]) << 8 | UInt16(body[base + 3])
        receivedCompatibleProtocolVersion = lowest <= BluetoothConstants.multiplexerProtocolVersion
            && highest >= BluetoothConstants.multiplexerProtocolVersion
    }

    private func handleOpenChannel(_ channelId: UUID) {
        // Per spec, an OPEN_CHANNEL for any UUID is accepted unconditionally,
        // even one we already know - there's nothing sensible to reject here.
        guard channels[channelId] == nil else { return }
        addChannel(channelId, sendsOpenMessage: false)
        delegate?.multiplexer(self, didOpenChannel: channelId)
    }

    private func handleCloseChannel(_ channelId: UUID) {
        guard let channel = channels[channelId] else { return }
        channels.removeValue(forKey: channelId)
        channel.connected = false
        delegate?.multiplexer(self, didCloseChannel: channelId)
    }

    private func handleRead(_ channelId: UUID, body: Data) {
        guard body.count >= 2 else { return }
        guard let channel = channels[channelId], channel.connected else { return }
        let base = body.startIndex
        let additional = Int(UInt16(body[base]) << 8 | UInt16(body[base + 1]))
        channel.freeWriteAmount += additional
        flushWrite(channelId: channelId, channel: channel)
    }

    private func handleWrite(_ channelId: UUID, body: Data) {
        guard !body.isEmpty else { return }
        guard let channel = channels[channelId], channel.connected else { return }
        channel.requestedReadAmount = max(0, channel.requestedReadAmount - body.count)
        delegate?.multiplexer(self, channel: channelId, didReceiveData: body)
        // We deliver data upward immediately rather than keeping our own read
        // buffer, so the channel is always "fully drained": top the peer's
        // write credit back up right away.
        grantReadCredit(for: channelId, channel: channel)
    }

    // MARK: Private - channel lifecycle

    @discardableResult
    private func addChannel(_ channelId: UUID, sendsOpenMessage: Bool) -> ChannelState {
        let channel = ChannelState()
        channels[channelId] = channel
        if sendsOpenMessage {
            send(type: .openChannel, channel: channelId, body: Data())
        }
        grantReadCredit(for: channelId, channel: channel)
        return channel
    }

    private func finishClosingChannel(_ channelId: UUID, channel: ChannelState) {
        channels.removeValue(forKey: channelId)
        channel.connected = false
        send(type: .closeChannel, channel: channelId, body: Data())
        delegate?.multiplexer(self, didCloseChannel: channelId)
    }

    // MARK: Private - flow control

    /// Tops up a channel's outstanding read credit to `channelBufferSize` and
    /// tells the peer about the increase, if any. Since we deliver received data
    /// upward synchronously (no local read buffer), the available room is simply
    /// `channelBufferSize - requestedReadAmount`.
    private func grantReadCredit(for channelId: UUID, channel: ChannelState) {
        let available = Self.channelBufferSize - channel.requestedReadAmount
        guard available > 0 else { return }
        channel.requestedReadAmount += available
        // available is always <= channelBufferSize (4096), well within UInt16 range.
        sendRead(channelId: channelId, amount: UInt16(available))
    }

    /// Sends as much of a channel's queued write buffer as current credit (and
    /// the single-message length limit) allow. May need multiple calls (one per
    /// incoming MESSAGE_READ) to drain a large write.
    private func flushWrite(channelId: UUID, channel: ChannelState) {
        guard !channel.writeBuffer.isEmpty, channel.freeWriteAmount > 0 else { return }

        let amount = min(channel.writeBuffer.count, channel.freeWriteAmount, Self.maxMessageBodySize)
        let chunk = channel.writeBuffer.prefix(amount)
        channel.writeBuffer.removeFirst(amount)
        channel.freeWriteAmount -= amount

        send(type: .write, channel: channelId, body: chunk)
        delegate?.multiplexer(self, channel: channelId, didWriteBytes: amount)

        if channel.writeBuffer.isEmpty && channel.closeAfterWrite {
            finishClosingChannel(channelId, channel: channel)
        }
    }

    // MARK: Private - sending

    private func sendProtocolVersion() {
        var body = Data(count: 4)
        body[body.startIndex] = UInt8(BluetoothConstants.multiplexerProtocolVersion >> 8)
        body[body.startIndex + 1] = UInt8(BluetoothConstants.multiplexerProtocolVersion & 0xFF)
        body[body.startIndex + 2] = UInt8(BluetoothConstants.multiplexerProtocolVersion >> 8)
        body[body.startIndex + 3] = UInt8(BluetoothConstants.multiplexerProtocolVersion & 0xFF)
        send(type: .protocolVersion, channel: BluetoothConstants.ignoredChannelUUID, body: body)
    }

    private func sendRead(channelId: UUID, amount: UInt16) {
        var body = Data(count: 2)
        body[body.startIndex] = UInt8(amount >> 8)
        body[body.startIndex + 1] = UInt8(amount & 0xFF)
        send(type: .read, channel: channelId, body: body)
    }

    private func send(type: MessageType, channel: UUID, body: Data) {
        precondition(body.count <= Self.maxMessageBodySize, "message body exceeds protocol's 16-bit length field")

        var message = Data(capacity: Self.headerSize + body.count)
        message.append(type.rawValue)
        let length = UInt16(body.count)
        message.append(UInt8(length >> 8))
        message.append(UInt8(length & 0xFF))
        message.append(channel.bluetoothWireBytes)
        message.append(body)

        delegate?.multiplexer(self, didProduceOutgoingData: message)
    }
}

// MARK: - UUID wire encoding

extension UUID {

    /// The 16 raw bytes of this UUID in RFC 4122 (big-endian / network) byte
    /// order — the same order as its string form with the hyphens stripped,
    /// which is how the multiplexing protocol's channel UUID field is defined.
    var bluetoothWireBytes: Data {
        withUnsafeBytes(of: self.uuid) { Data($0) }
    }

    /// Reconstructs a UUID from its 16-byte RFC 4122 wire representation.
    init?(bluetoothWireBytes data: Data) {
        guard data.count == 16 else { return nil }
        let bytes = [UInt8](data)
        self = UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}
