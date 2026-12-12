//
//  BluetoothIdentity.swift
//  Soduto
//
//  Created by Claude on 2026-12-07.
//  Copyright © 2026 Soduto. All rights reserved.
//

import Foundation

extension DataPacket {

    /// Identity packet for the Bluetooth transport: the regular identity
    /// packet, plus our certificate embedded as PEM in the `certificate`
    /// field.
    ///
    /// Bluetooth has no TLS handshake to carry the certificate the way the
    /// TCP/LAN transport does, so kdeconnect-kde's Bluetooth backend sends it
    /// directly in the identity packet instead; `Connection.trustBluetoothPeer()`
    /// reads it back out on the receiving end.
    static func bluetoothIdentityPacket(config: ConnectionConfiguration) -> DataPacket {
        var packet = identityPacket(config: config)
        if let hostCertificate = config.hostCertificate?.certificate {
            packet.body[IdentityProperty.certificate.rawValue] = CertificateUtils.pemString(for: hostCertificate) as AnyObject
        }
        return packet
    }
}
