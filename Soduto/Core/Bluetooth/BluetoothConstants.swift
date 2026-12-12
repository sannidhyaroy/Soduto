//
//  BluetoothConstants.swift
//  Soduto
//
//  Created by Claude on 2026-12-07.
//  Copyright © 2026 Soduto. All rights reserved.
//

import Foundation

/// Constants for KDE Connect's Bluetooth backend.
///
/// These values match `kdeconnect-kde`'s `core/backends/bluetooth` implementation
/// (service UUID, service name, default channel UUID, multiplexer protocol version),
/// so Soduto can interoperate with real KDE Connect peers (desktop Linux, Android)
/// over Bluetooth RFCOMM rather than speaking a Soduto-only dialect.
public enum BluetoothConstants {

    /// RFCOMM service UUID that KDE Connect registers (via SDP) and searches for during discovery.
    public static let serviceUUID = UUID(uuidString: "185F3DF4-3268-4E3F-9FCA-D4D5059915BD")!

    /// SDP service name KDE Connect peers register and look for.
    public static let serviceName = "KDE Connect"

    /// The multiplexer's implicit main channel. Opened on both ends without any wire
    /// handshake and used to carry the regular (non-payload) KDE Connect packet stream.
    public static let defaultChannelUUID = UUID(uuidString: "A0D0AAF4-1072-4D81-AA35-902A954B1266")!

    /// All-zero UUID used as a placeholder in the `MESSAGE_PROTOCOL_VERSION` message,
    /// whose channel field is defined by the protocol to be ignored.
    public static let ignoredChannelUUID = UUID(uuid: (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0))

    /// Multiplexing protocol version Soduto speaks. Only version 1 exists as of this
    /// writing (and is the only version any known KDE Connect client supports).
    public static let multiplexerProtocolVersion: UInt16 = 1
}
