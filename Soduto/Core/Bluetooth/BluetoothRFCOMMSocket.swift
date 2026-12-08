//
//  BluetoothRFCOMMSocket.swift
//  Soduto
//
//  Created by Claude on 2026-12-07.
//  Copyright © 2026 Soduto. All rights reserved.
//

import Foundation
import IOBluetooth
import os

/// Wraps a single `IOBluetoothRFCOMMChannel`, bridging it to the
/// `BluetoothSocketDelegate` seam `Connection` depends on, and implementing
/// `IOBluetoothRFCOMMChannelDelegate` to receive the channel's own callbacks.
///
/// Tested on-device against KDE Connect for Android.
final class BluetoothRFCOMMSocket: NSObject, BluetoothSocketDelegate {

    /// nil until the channel this socket was opened *for* (as the RFCOMM
    /// initiator) actually comes into being - see `didOpen(channel:)`.
    private var channel: IOBluetoothRFCOMMChannel?

    /// The `Connection` this socket feeds; set by whoever constructs both.
    weak var connection: Connection?

    /// Used for an incoming channel: the channel already exists by the time
    /// we're notified of it.
    init(channel: IOBluetoothRFCOMMChannel) {
        self.channel = channel
        super.init()
        self.channel?.setDelegate(self)
    }

    /// Used for an outgoing channel: this socket must exist (and be handed
    /// in as the delegate) *before* the channel does - IOBluetoothDevice's
    /// openRFCOMMChannelAsync(_:withChannelID:delegate:) takes the delegate
    /// as a parameter of the very call that creates the channel. Call
    /// `didOpen(channel:)` once that call hands the channel back.
    override init() {
        super.init()
    }

    /// Completes construction of an outgoing socket once the channel it was
    /// opened for exists. Does NOT call `setDelegate` again - the delegate
    /// was already provided to `openRFCOMMChannelAsync` itself.
    func didOpen(channel: IOBluetoothRFCOMMChannel) {
        self.channel = channel
    }

    /// Closes a channel this socket is giving up on, detaching first so no
    /// later callback reaches a socket that has been released.
    func abandon() {
        self.channel?.setDelegate(nil)
        self.channel?.close()
        self.channel = nil
    }

    var deviceAddressString: String? {
        return self.channel?.getDevice()?.addressString
    }

    var deviceName: String {
        return self.channel?.getDevice()?.name ?? "Unknown Bluetooth device"
    }

    // MARK: BluetoothSocketDelegate

    func bluetoothSocketWrite(_ data: Data) {
        guard let channel = self.channel else { return }
        let mtu = Int(channel.getMTU())
        guard mtu > 0 else {
            Logger.network.error("Bluetooth: channel has no usable MTU, dropping \(data.count, privacy: .public) byte(s)")
            return
        }

        var offset = 0
        while offset < data.count {
            let chunkLength = min(mtu, data.count - offset)
            var chunk = data.subdata(in: offset..<(offset + chunkLength))
            let result = chunk.withUnsafeMutableBytes { rawBuffer -> IOReturn in
                channel.writeAsync(rawBuffer.baseAddress, length: UInt16(chunkLength), refcon: nil)
            }
            if result != kIOReturnSuccess {
                Logger.network.error("Bluetooth: writeAsync failed with status \(result, privacy: .public)")
                break
            }
            offset += chunkLength
        }
    }

    func bluetoothSocketClose() {
        self.channel?.close()
    }
}

extension BluetoothRFCOMMSocket: IOBluetoothRFCOMMChannelDelegate {

    func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        guard let dataPointer = dataPointer, dataLength > 0 else { return }
        self.connection?.bluetoothSocketDidReceive(Data(bytes: dataPointer, count: dataLength))
    }

    func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
        self.connection?.bluetoothSocketDidClose()
    }

    func rfcommChannelOpenComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        guard error == kIOReturnSuccess else {
            Logger.network.error("Bluetooth: RFCOMM channel failed to open, status \(error, privacy: .public)")
            self.connection?.bluetoothSocketDidClose()
            return
        }
        Logger.network.debug("Bluetooth: RFCOMM channel open, starting multiplexer")
        self.channel = rfcommChannel
        // No-op for incoming channels, which already started it.
        self.connection?.startBluetoothMultiplexer()
    }
}
