import XCTest
@testable import Soduto

/// Records every event the multiplexer produces, in order, for assertions.
private final class RecordingDelegate: ConnectionMultiplexerDelegate {
    var outgoing: [Data] = []
    var opened: [UUID] = []
    var received: [(UUID, Data)] = []
    var closed: [UUID] = []
    var written: [(UUID, Int)] = []

    func multiplexer(_ multiplexer: ConnectionMultiplexer, didProduceOutgoingData data: Data) {
        outgoing.append(data)
    }
    func multiplexer(_ multiplexer: ConnectionMultiplexer, didOpenChannel channelId: UUID) {
        opened.append(channelId)
    }
    func multiplexer(_ multiplexer: ConnectionMultiplexer, channel channelId: UUID, didReceiveData data: Data) {
        received.append((channelId, data))
    }
    func multiplexer(_ multiplexer: ConnectionMultiplexer, didCloseChannel channelId: UUID) {
        closed.append(channelId)
    }
    func multiplexer(_ multiplexer: ConnectionMultiplexer, channel channelId: UUID, didWriteBytes amount: Int) {
        written.append((channelId, amount))
    }
}

/// Forwards one multiplexer's outgoing bytes straight into a peer's
/// `didReceive`, exactly as a real RFCOMM pipe would carry them, while also
/// recording every event for assertions.
private final class Link: ConnectionMultiplexerDelegate {
    let recorder = RecordingDelegate()
    var peer: ConnectionMultiplexer?

    func multiplexer(_ m: ConnectionMultiplexer, didProduceOutgoingData data: Data) {
        recorder.outgoing.append(data)
        peer?.didReceive(data)
    }
    func multiplexer(_ m: ConnectionMultiplexer, didOpenChannel channelId: UUID) {
        recorder.opened.append(channelId)
    }
    func multiplexer(_ m: ConnectionMultiplexer, channel channelId: UUID, didReceiveData data: Data) {
        recorder.received.append((channelId, data))
    }
    func multiplexer(_ m: ConnectionMultiplexer, didCloseChannel channelId: UUID) {
        recorder.closed.append(channelId)
    }
    func multiplexer(_ m: ConnectionMultiplexer, channel channelId: UUID, didWriteBytes amount: Int) {
        recorder.written.append((channelId, amount))
    }
}

/// Builds raw wire messages by hand (independent of ConnectionMultiplexer's own
/// `send` implementation) so tests of incoming data don't just check the code
/// against itself.
private func rawMessage(type: UInt8, channel: UUID, body: Data) -> Data {
    var message = Data()
    message.append(type)
    let length = UInt16(body.count)
    message.append(UInt8(length >> 8))
    message.append(UInt8(length & 0xFF))
    message.append(channel.bluetoothWireBytes)
    message.append(body)
    return message
}

private func parseHeader(_ data: Data) -> (type: UInt8, length: Int, channel: UUID) {
    let base = data.startIndex
    let type = data[base]
    let length = Int(data[base + 1]) << 8 | Int(data[base + 2])
    let channel = UUID(bluetoothWireBytes: data.subdata(in: (base + 3)..<(base + 19)))!
    return (type, length, channel)
}

/// Wires two fresh ConnectionMultiplexer instances together bidirectionally,
/// capturing each side's init-time messages (protocol version + default
/// channel read grant) and replaying them to the peer so both sides end up in
/// the same state a real connected RFCOMM pair would reach.
private func makeConnectedPair() -> (a: ConnectionMultiplexer, b: ConnectionMultiplexer, aLink: Link, bLink: Link) {
    let a = ConnectionMultiplexer()
    let b = ConnectionMultiplexer()
    let linkA = Link()
    let linkB = Link()
    a.delegate = linkA
    a.start()
    b.delegate = linkB
    b.start()
    linkA.peer = b
    linkB.peer = a

    let aInit = linkA.recorder.outgoing
    let bInit = linkB.recorder.outgoing
    for msg in aInit { b.didReceive(msg) }
    for msg in bInit { a.didReceive(msg) }

    return (a, b, linkA, linkB)
}

final class ConnectionMultiplexerTests: XCTestCase {

    // MARK: Wire format

    func testUUIDRoundTripsThroughWireBytes() {
        let id = UUID()
        let bytes = id.bluetoothWireBytes
        XCTAssertEqual(bytes.count, 16)
        XCTAssertEqual(UUID(bluetoothWireBytes: bytes), id)
    }

    func testDefaultChannelUUIDWireBytesMatchSpecHex() {
        // a0d0aaf4-1072-4d81-aa35-902a954b1266, byte-for-byte, matching the
        // "16 bytes (Big-Endian)" wire layout the protocol spec documents.
        let expected: [UInt8] = [0xa0, 0xd0, 0xaa, 0xf4, 0x10, 0x72, 0x4d, 0x81,
                                  0xaa, 0x35, 0x90, 0x2a, 0x95, 0x4b, 0x12, 0x66]
        XCTAssertEqual([UInt8](BluetoothConstants.defaultChannelUUID.bluetoothWireBytes), expected)
    }

    func testInitSendsProtocolVersionThenDefaultChannelReadGrant() {
        let delegate = RecordingDelegate()
        let mux = ConnectionMultiplexer()
        mux.delegate = delegate
        mux.start()
        // mux's init already ran before `delegate` was attached (it's not
        // possible to attach a delegate before `init` runs), so drive a fresh
        // instance whose delegate is set first via a Link-style capture instead.
        let link = Link()
        let mux2 = ConnectionMultiplexer()
        mux2.delegate = link
        mux2.start()
        _ = mux

        XCTAssertEqual(link.recorder.outgoing.count, 2)

        let versionMsg = link.recorder.outgoing[0]
        XCTAssertEqual(versionMsg.count, 23)
        let header = parseHeader(versionMsg)
        XCTAssertEqual(header.type, 0) // MESSAGE_PROTOCOL_VERSION
        XCTAssertEqual(header.length, 4)
        XCTAssertEqual(header.channel, BluetoothConstants.ignoredChannelUUID)
        let body = versionMsg.suffix(4)
        XCTAssertEqual([UInt8](body), [0x00, 0x01, 0x00, 0x01]) // lowest=1, highest=1

        let readMsg = link.recorder.outgoing[1]
        let readHeader = parseHeader(readMsg)
        XCTAssertEqual(readHeader.type, 3) // MESSAGE_READ
        XCTAssertEqual(readHeader.length, 2)
        XCTAssertEqual(readHeader.channel, BluetoothConstants.defaultChannelUUID)
        let readBody = readMsg.suffix(2)
        XCTAssertEqual(UInt16([UInt8](readBody)[0]) << 8 | UInt16([UInt8](readBody)[1]), 4096)
    }

    func testOpenChannelSendsOpenThenReadGrant() {
        let link = Link()
        let mux = ConnectionMultiplexer()
        mux.delegate = link
        mux.start()
        link.recorder.outgoing.removeAll() // drop init's protocol-version/default-channel messages

        let channelId = mux.openChannel()

        XCTAssertEqual(link.recorder.outgoing.count, 2)
        let openHeader = parseHeader(link.recorder.outgoing[0])
        XCTAssertEqual(openHeader.type, 1) // MESSAGE_OPEN_CHANNEL
        XCTAssertEqual(openHeader.length, 0)
        XCTAssertEqual(openHeader.channel, channelId)

        let readHeader = parseHeader(link.recorder.outgoing[1])
        XCTAssertEqual(readHeader.type, 3) // MESSAGE_READ
        XCTAssertEqual(readHeader.channel, channelId)
    }

    // MARK: Receiving hand-crafted messages

    func testReceivingProtocolVersionMarksCompatible() {
        let mux = ConnectionMultiplexer()
        XCTAssertFalse(mux.receivedCompatibleProtocolVersion)
        let body = Data([0x00, 0x01, 0x00, 0x01])
        mux.didReceive(rawMessage(type: 0, channel: BluetoothConstants.ignoredChannelUUID, body: body))
        XCTAssertTrue(mux.receivedCompatibleProtocolVersion)

        // An incompatible future version (e.g. lowest=2) should not be marked compatible.
        let mux2 = ConnectionMultiplexer()
        let body2 = Data([0x00, 0x02, 0x00, 0x02])
        mux2.didReceive(rawMessage(type: 0, channel: BluetoothConstants.ignoredChannelUUID, body: body2))
        XCTAssertFalse(mux2.receivedCompatibleProtocolVersion)
    }

    func testReceivingOpenChannelFromPeerNotifiesDelegateAndGrantsCredit() {
        let mux = ConnectionMultiplexer()
        let link = Link()
        mux.delegate = link
        mux.start()

        let peerChannel = UUID()
        mux.didReceive(rawMessage(type: 1, channel: peerChannel, body: Data()))

        XCTAssertEqual(link.recorder.opened, [peerChannel])
        let readMsgs = link.recorder.outgoing.filter { parseHeader($0).type == 3 && parseHeader($0).channel == peerChannel }
        XCTAssertEqual(readMsgs.count, 1)
    }

    func testReceivingWriteDeliversDataAndRegrantsCredit() {
        let mux = ConnectionMultiplexer()
        let link = Link()
        mux.delegate = link
        mux.start()
        link.recorder.outgoing.removeAll()

        let payload = Data("hello from peer\n".utf8)
        mux.didReceive(rawMessage(type: 4, channel: BluetoothConstants.defaultChannelUUID, body: payload))

        XCTAssertEqual(link.recorder.received.count, 1)
        XCTAssertEqual(link.recorder.received[0].0, BluetoothConstants.defaultChannelUUID)
        XCTAssertEqual(link.recorder.received[0].1, payload)

        // requestedReadAmount dropped by payload.count, so credit should be re-granted
        // to top back up to 4096 - i.e. another MESSAGE_READ should have gone out.
        let readMsgs = link.recorder.outgoing.filter { parseHeader($0).type == 3 }
        XCTAssertEqual(readMsgs.count, 1)
        let amount = readMsgs[0].suffix(2)
        XCTAssertEqual(UInt16([UInt8](amount)[0]) << 8 | UInt16([UInt8](amount)[1]), UInt16(payload.count))
    }

    func testMessageSpanningMultipleDidReceiveCallsIsBuffered() {
        let mux = ConnectionMultiplexer()
        let link = Link()
        mux.delegate = link
        mux.start()

        let payload = Data("split across calls".utf8)
        let full = rawMessage(type: 4, channel: BluetoothConstants.defaultChannelUUID, body: payload)

        // Feed it byte by byte - the multiplexer must not try to parse a
        // header/body until enough bytes have actually arrived.
        for byte in full {
            XCTAssertTrue(link.recorder.received.isEmpty)
            mux.didReceive(Data([byte]))
        }
        XCTAssertEqual(link.recorder.received.count, 1)
        XCTAssertEqual(link.recorder.received[0].1, payload)
    }

    func testCloseChannelDefersUntilWriteBufferDrainsThenSendsCloseMessage() {
        let mux = ConnectionMultiplexer()
        let link = Link()
        mux.delegate = link
        mux.start()

        let channelId = mux.openChannel()
        link.recorder.outgoing.removeAll()

        // No MESSAGE_READ has been received from the "peer" yet, so freeWriteAmount
        // is 0 and this data can't be sent yet.
        mux.write(Data("queued".utf8), toChannel: channelId)
        XCTAssertTrue(link.recorder.outgoing.isEmpty)

        mux.closeChannel(channelId)
        // Close is deferred: nothing should go out, and the channel shouldn't be
        // reported closed yet, since 6 bytes are still sitting unsent.
        XCTAssertTrue(link.recorder.outgoing.isEmpty)
        XCTAssertTrue(link.recorder.closed.isEmpty)

        // Now the "peer" grants credit.
        mux.didReceive(rawMessage(type: 3, channel: channelId, body: Data([0x00, 0x40])))

        // The queued write should flush, then the deferred close should fire.
        XCTAssertEqual(link.recorder.written.count, 1)
        XCTAssertEqual(link.recorder.written[0].1, 6)
        XCTAssertEqual(link.recorder.closed, [channelId])

        let types = link.recorder.outgoing.map { parseHeader($0).type }
        XCTAssertEqual(types, [4, 2]) // MESSAGE_WRITE, then MESSAGE_CLOSE_CHANNEL
    }

    // MARK: End-to-end: two multiplexers talking to each other in memory

    func testDefaultChannelSmallRoundTrip() {
        let (a, b, aLink, bLink) = makeConnectedPair()
        _ = aLink

        XCTAssertTrue(a.receivedCompatibleProtocolVersion)
        XCTAssertTrue(b.receivedCompatibleProtocolVersion)

        let message = Data("{\"id\":1,\"type\":\"kdeconnect.ping\",\"body\":{}}\n".utf8)
        a.write(message, toChannel: BluetoothConstants.defaultChannelUUID)

        XCTAssertEqual(bLink.recorder.received.count, 1)
        XCTAssertEqual(bLink.recorder.received[0].0, BluetoothConstants.defaultChannelUUID)
        XCTAssertEqual(bLink.recorder.received[0].1, message)
    }

    func testLargeWriteExceedingInitialCreditDrainsAcrossMultipleGrants() {
        let (a, _, aLink, bLink) = makeConnectedPair()
        _ = aLink

        // 10000 bytes is more than one 4096-byte credit grant can cover, so this
        // must take several MESSAGE_READ/MESSAGE_WRITE round trips to fully arrive.
        let big = Data((0..<10_000).map { UInt8($0 % 256) })
        a.write(big, toChannel: BluetoothConstants.defaultChannelUUID)

        let reassembled = bLink.recorder.received
            .filter { $0.0 == BluetoothConstants.defaultChannelUUID }
            .map { $0.1 }
            .reduce(Data(), +)
        XCTAssertEqual(reassembled, big)
        // Sanity check this genuinely needed more than one write message
        // (i.e. the credit-limited path was actually exercised).
        let writeCount = bLink.recorder.received.filter { $0.0 == BluetoothConstants.defaultChannelUUID }.count
        XCTAssertGreaterThan(writeCount, 1)
    }

    func testPeerOpenedChannelCanBeWrittenToAndClosedBothWays() {
        let (a, b, aLink, bLink) = makeConnectedPair()

        let channelId = a.openChannel()
        XCTAssertEqual(bLink.recorder.opened, [channelId])

        let payload = Data("payload chunk".utf8)
        a.write(payload, toChannel: channelId)
        XCTAssertEqual(bLink.recorder.received.last?.0, channelId)
        XCTAssertEqual(bLink.recorder.received.last?.1, payload)

        // b replies on the same channel.
        let reply = Data("ack".utf8)
        b.write(reply, toChannel: channelId)
        XCTAssertEqual(aLink.recorder.received.last?.0, channelId)
        XCTAssertEqual(aLink.recorder.received.last?.1, reply)

        a.closeChannel(channelId)
        XCTAssertEqual(aLink.recorder.closed, [channelId])
        XCTAssertEqual(bLink.recorder.closed, [channelId])
    }
}
