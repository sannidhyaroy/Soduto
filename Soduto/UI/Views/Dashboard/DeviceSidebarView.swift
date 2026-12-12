//
//  DeviceSidebarView.swift
//  Soduto
//
//  Created by Sannidhya Roy on 20/03/26.
//  Copyright © 2026 Soduto. All rights reserved.
//

import SwiftUI

struct DeviceSidebarView: View {
    @ObservedObject var model: DeviceDashboardModel
    
    var body: some View {
        List(model.devices, selection: $model.selectedDeviceId) { device in
            DeviceSidebarRow(device: device, batteryService: model.batteryService, connectivityReportService: model.connectivityReportService)
                .tag(device.id)
        }
        .listStyle(.sidebar)
        .navigationTitle("Dashboard")
    }
}

private struct DeviceSidebarRow: View {
    let device: DashboardDevice
    let batteryService: BatteryService?
    let connectivityReportService: ConnectivityReportService?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: device.device.type.sfSymbolName)
                .font(.system(size: 18))
                .foregroundStyle(device.isReachable ? Color.secondary : Color(nsColor: .tertiaryLabelColor))
                .frame(width: 26)

            VStack(alignment: .leading, spacing: 2) {
                Text(device.device.name)
                    .font(.body)
                    .foregroundStyle(device.isReachable ? .primary : .secondary)

                if batteryService?.statusBarImage(for: device.device) != nil || connectivityReportService?.statusBarImage(for: device.device) != nil {
                    HStack(spacing: 4) {
                        if let connectivityImage = connectivityReportService?.statusBarImage(for: device.device) {
                            Image(nsImage: connectivityImage)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(height: 13)
                        }
                        if let batteryImage = batteryService?.statusBarImage(for: device.device) {
                            Image(nsImage: batteryImage)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(height: 13)
                        }
                    }
                } else if !device.isReachable {
                    Text("Disconnected")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            
            Spacer()

            transportIcon

            Circle()
                .fill(device.isReachable ? Color.green : Color.secondary.opacity(0.4))
                .frame(width: 8, height: 8)
        }
        .padding(.vertical, 2)
        // Reachability here is otherwise only conveyed by dot color + name dimming,
        // which VoiceOver and colorblind users can't distinguish - state it in words.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: String {
        var parts = [device.device.name]

        if let charge = batteryService?.statuses[device.device.id]?.currentCharge {
            parts.append("battery \(charge)%")
        }

        switch device.device.connectionTransport {
        case .wifi: parts.append("Wi-Fi")
        case .bluetooth: parts.append("Bluetooth")
        case .none: break
        }

        parts.append(device.isReachable ? "connected" : "disconnected")

        return parts.joined(separator: ", ")
    }

    @ViewBuilder
    private var transportIcon: some View {
        switch device.device.connectionTransport {
        case .wifi:
            Image(systemName: "wifi")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        case .bluetooth:
            // "bluetooth" is a real SF Symbol, but it's kept private - it
            // doesn't render for a third-party app, hence this stand-in.
            Image(systemName: "b.circle.fill")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        case .none:
            EmptyView()
        }
    }
}
