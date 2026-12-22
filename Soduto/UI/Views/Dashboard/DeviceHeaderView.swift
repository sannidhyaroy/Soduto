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

    /// Cellular/battery/transport are already in the sidebar row; this bar only
    /// has something to add when there's a last-seen time or the device is
    /// locked. When neither applies, `DeviceDetailView` skips it entirely
    /// rather than reserving an empty padded strip.
    var hasContent: Bool {
        (!device.isReachable && device.lastSeenDate != nil) || device.isLocked == true
    }

    var body: some View {
        HStack(spacing: 8) {
            if !device.isReachable, let lastSeenDate = device.lastSeenDate {
                Label("Last seen \(shortTime(lastSeenDate))", systemImage: "wifi.slash")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }

            // Lock badge — only shown when device is locked
            if device.isLocked == true {
                Label("Locked", systemImage: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }

            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    // MARK: - Helpers

    // doesRelativeDateFormatting gives a localized "Today"/"Yesterday" for the date
    // portion automatically, instead of hand-rolling English-only text for those cases.
    private static let relativeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        f.doesRelativeDateFormatting = true
        return f
    }()

    private func shortTime(_ date: Date) -> String {
        Self.relativeFormatter.string(from: date)
    }
}
