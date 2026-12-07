//
//  BluetoothSocketDelegate.swift
//  Soduto
//
//  Created by Claude on 2026-12-07.
//  Copyright © 2026 Soduto. All rights reserved.
//

import Foundation

/// Supplies the physical Bluetooth RFCOMM socket for a Bluetooth-backed
/// `Connection`.
///
/// Implemented by whatever owns the real IOBluetooth RFCOMM channel (a later
/// stage of Bluetooth support, not yet part of this codebase) - `Connection`
/// depends only on this narrow interface and never references IOBluetooth
/// directly, so its multiplexing/packet-framing logic can be written and
/// reasoned about independent of IOBluetooth's API.
public protocol BluetoothSocketDelegate: AnyObject {

    /// Write raw bytes to the physical RFCOMM channel, in order.
    func bluetoothSocketWrite(_ data: Data)

    /// Close the physical RFCOMM channel. `Connection` itself only transitions
    /// to `.Closed` once the caller reports back via `bluetoothSocketDidClose()`.
    func bluetoothSocketClose()
}
