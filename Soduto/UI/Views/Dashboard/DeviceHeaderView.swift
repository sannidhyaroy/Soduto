//
//  DeviceHeaderView.swift
//  Soduto
//
//  Created by Sannidhya Roy on 20/03/26.
//  Copyright © 2026 Soduto. All rights reserved.
//

import SwiftUI

struct DeviceHeaderView: View {
    let device: DashboardDevice
    let connectivityReportService: ConnectivityReportService?
    let batteryService: BatteryService?
    
    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: device.device.type.sfSymbolName)
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(device.isReachable ? Color.accentColor : Color.secondary)
                .frame(width: 52, height: 52)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.accentColor.opacity(device.isReachable ? 0.1 : 0.05))
                )
            
            VStack(alignment: .leading, spacing: 4) {
                Text(device.device.name)
                    .font(.title2.weight(.semibold))
                
                HStack(spacing: 8) {
                    // Which transport is actually carrying Soduto's connection to this
                    // device right now - distinct from the cellular-signal badge below,
                    // which reports the phone's own network, not how we're reaching it.
                    transportBadge

                    // Connectivity badge (cellular if available, otherwise WiFi/disconnected)
                    if let connectivityImage = connectivityReportService?.statusBarImage(for: device.device) {
                        Image(nsImage: connectivityImage)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(height: 13)
                    } else if !device.isReachable {
                        let label = device.lastSeenDate.map { "Last seen \(shortTime($0))" } ?? "Disconnected"
                        Label(label, systemImage: "wifi.slash")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                    }
                    
                    // Battery badge
                    if let batteryImage = batteryService?.statusBarImage(for: device.device) {
                        Image(nsImage: batteryImage)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(height: 13)
                    }
                    
                    // Lock badge — only shown when device is locked
                    if device.isLocked == true {
                        Label("Locked", systemImage: "lock.fill")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                    }
                }
            }
            
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    /// Icon showing whether Soduto is currently talking to this device over
    /// Wi-Fi or Bluetooth. Nothing shown while disconnected - the "Disconnected"/
    /// "Last seen" label above already covers that case.
    @ViewBuilder
    private var transportBadge: some View {
        switch device.device.connectionTransport {
        case .wifi:
            Image(systemName: "wifi")
                .font(.caption)
                .foregroundStyle(Color.green)
                .help("Connected over Wi-Fi")
        case .bluetooth:
            // "bluetooth" is a real SF Symbol, but it's kept private - it
            // doesn't render for a third-party app, hence this stand-in.
            Image(systemName: "b.circle.fill")
                .font(.caption)
                .foregroundStyle(Color.blue)
                .help("Connected over Bluetooth")
        case .none:
            EmptyView()
        }
    }

    // MARK: - Helpers
    
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        return f
    }()
    
    private static let dateTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .medium
        return f
    }()
    
    private func shortTime(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return "today at \(Self.timeFormatter.string(from: date))"
        } else if calendar.isDateInYesterday(date) {
            return "yesterday at \(Self.timeFormatter.string(from: date))"
        } else {
            return Self.dateTimeFormatter.string(from: date)
        }
    }
}
