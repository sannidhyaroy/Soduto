//
//  ConnectionPeerAddress.swift
//  Soduto
//
//  Created by Claude on 2026-12-07.
//  Copyright © 2026 Soduto. All rights reserved.
//

import Foundation

/// Identifies the peer a `Connection` is talking to, independent of transport.
///
/// `SocketAddress` on its own can only represent an IPv4/IPv6 socket, so this
/// wraps it alongside a Bluetooth case for RFCOMM-backed connections.
public enum ConnectionPeerAddress: CustomStringConvertible {
    case ip(SocketAddress)
    case bluetooth(address: String, name: String)

    public var description: String {
        switch self {
        case .ip(let address):
            return address.description
        case .bluetooth(let address, let name):
            return "bluetooth:\(address) (\(name))"
        }
    }
}
