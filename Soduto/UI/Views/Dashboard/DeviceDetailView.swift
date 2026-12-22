//
//  DeviceDetailView.swift
//  Soduto
//
//  Created by Sannidhya Roy on 20/03/26.
//  Copyright © 2026 Soduto. All rights reserved.
//

import SwiftUI

struct DeviceDetailView: View {
    let device: DashboardDevice
    @ObservedObject var model: DeviceDashboardModel

    /// Sections this device can actually show right now, in a fixed display
    /// order. Always includes Overview/Info; Messages/Remote Control drop out
    /// when their service or the device's own capability isn't available.
    private var availableSections: [DashboardSection] {
        DashboardSection.allCases.filter { $0.isAvailable(for: device, model: model) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            let header = DeviceHeaderView(device: device)
            if header.hasContent {
                header
                Divider()
            }

            // Visible no matter which section is showing, rather than only on
            // Overview - these are one-shot actions (ping, find my device, …),
            // not something that belongs to any one section.
            QuickActionsSectionView(device: device)

            if availableSections.count > 1 {
                Divider()
                sectionPicker
            }

            Divider()

            sectionContent
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        // If the previously-selected section stops being available for this
        // device (e.g. switched to a device with no Messages support, or this
        // one unpaired), fall back to Overview rather than showing nothing.
        .onChange(of: availableSections) { _, sections in
            if !sections.contains(model.selectedSection) {
                model.selectedSection = .overview
            }
        }
        .onAppear {
            if !availableSections.contains(model.selectedSection) {
                model.selectedSection = .overview
            }
        }
    }

    private var sectionPicker: some View {
        Picker("Section", selection: $model.selectedSection) {
            ForEach(availableSections) { section in
                Label(section.title, systemImage: section.systemImage)
                    .tag(section)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var sectionContent: some View {
        switch model.selectedSection {
        case .overview:
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    MediaPlayerSectionView(device: device, model: model)
                    Divider().padding(.horizontal, 20)
                    SystemVolumeSectionView(device: device, model: model)
                }
            }
        case .messages:
            // Gated on the same `isAvailable` check that decides whether this tab is even
            // shown, so this can't drift out of sync with a separate ad-hoc condition.
            if DashboardSection.messages.isAvailable(for: device, model: model),
               let smsModel = model.smsModel(for: device) {
                SMSView(model: smsModel, showsWindowChrome: false)
                    .onAppear { smsModel.windowDidAppear() }
            } else {
                unavailableSection(
                    title: "Messages Unavailable",
                    systemImage: "bubble.left.and.bubble.right",
                    description: "This device doesn't support SMS, or it isn't paired yet."
                )
            }
        case .notifications:
            if DashboardSection.notifications.isAvailable(for: device, model: model),
               let notificationsService = model.notificationsService {
                NotificationsSectionView(device: device, notificationsService: notificationsService)
            } else {
                unavailableSection(
                    title: "Notifications Unavailable",
                    systemImage: "bell",
                    description: "This device doesn't support notifications, or it isn't paired yet."
                )
            }
        case .remoteControl:
            if DashboardSection.remoteControl.isAvailable(for: device, model: model),
               let rcService = model.remoteControlService {
                RemoteControlView(service: rcService, device: device.device)
            } else {
                unavailableSection(
                    title: "Remote Control Unavailable",
                    systemImage: "cursorarrow.rays",
                    description: "Remote control isn't available for this device."
                )
            }
        case .info:
            DeviceInfoSectionView(device: device)
        }
    }

    private func unavailableSection(title: String, systemImage: String, description: String) -> some View {
        ContentUnavailableView(title, systemImage: systemImage, description: Text(description))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Read-only device details: the Dashboard's replacement for the old
/// Device Info panel, kept inline instead of its own window.
private struct DeviceInfoSectionView: View {
    let device: DashboardDevice

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                infoGroup("Device") {
                    infoRow("Name", device.device.name)
                    infoRow("Type", device.device.type != .Unknown ? NSLocalizedString(device.device.type.rawValue, comment: "") : "Unknown")
                    infoRow("Identifier", device.device.id)
                    infoRow("Status", device.isReachable ? "Reachable" : "Unreachable")
                    if let protocolVersion = device.device.protocolVersion {
                        infoRow("Protocol Version", String(protocolVersion))
                    }
                    if let platformName = device.device.platformName {
                        infoRow("Platform", platformName)
                    }
                }

                infoGroup("Security") {
                    infoRow("Local Certificate", device.device.hostCertificate.map { CertificateUtils.sha256FormattedDigestString(for: $0) } ?? "—")
                    infoRow("Remote Certificate", device.device.peerCertificate.map { CertificateUtils.sha256FormattedDigestString(for: $0) } ?? "—")
                    if let verificationCode = device.device.verificationCode {
                        infoRow("Verification Code", verificationCode)
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func infoGroup<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                content()
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
        }
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(minWidth: 140, alignment: .leading)
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
            Spacer()
        }
    }
}

/// One-shot device actions (ping, refresh media players, ask for notifications
/// again, find my device, browse/send files) that each used to live only in
/// the status-bar menu's device submenu. Messages and Control Device are left
/// out here since they're full sections of their own.
///
/// Sourced from `Device.serviceActions()` - the exact same list the status-bar
/// menu builds - so any service's action shows up here automatically, with no
/// per-action wiring needed when a new one is added.
private struct QuickActionsSectionView: View {
    let device: DashboardDevice

    /// Wraps a `ServiceAction` with an identity stable across re-renders. An action's own
    /// `id` is only unique per-service (same id on different services can mean different
    /// actions), so `ForEach` needs this rather than the action's position in the array.
    private struct IdentifiedAction: Identifiable {
        let id: String
        let action: ServiceAction
    }

    private var actions: [IdentifiedAction] {
        device.device.serviceActions()
            .filter { action in
                action.children == nil
                    && !(action.service is SMSService)
                    && !(action.service is RemoteControlService)
            }
            .map { IdentifiedAction(id: "\($0.service.id)-\($0.id)", action: $0) }
    }

    var body: some View {
        if !actions.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Quick Actions")
                    .font(.headline)
                    .foregroundStyle(.secondary)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8)], alignment: .leading, spacing: 8) {
                    ForEach(actions) { item in
                        Button {
                            item.action.perform()
                        } label: {
                            Label(item.action.title, systemImage: item.action.imageName ?? "ellipsis.circle")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .disabled(!item.action.isEnabled)
                        .help(item.action.description)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
    }
}

/// A read-only log of this device's recent notifications - `NotificationsService`
/// otherwise just fires each one straight to macOS's Notification Center and
/// forgets about it, so this is the one place they're kept around to look back at.
/// Doesn't support replying or acting on a notification; see `NotificationsService.NotificationRecord`.
private struct NotificationsSectionView: View {
    let device: DashboardDevice
    @ObservedObject var notificationsService: NotificationsService

    private var records: [NotificationsService.NotificationRecord] {
        notificationsService.history[device.id] ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Notifications")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Clear") {
                    notificationsService.clearHistory(for: device.id)
                }
                .disabled(records.isEmpty)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)

            Divider()

            if records.isEmpty {
                ContentUnavailableView(
                    "No Notifications Yet",
                    systemImage: "bell.slash",
                    description: Text("Notifications received from \(device.device.name) will appear here.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(records) { record in
                    NotificationRowView(record: record)
                }
                .listStyle(.plain)
            }
        }
    }
}

private struct NotificationRowView: View {
    let record: NotificationsService.NotificationRecord

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            icon
                .frame(width: 32, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: 6))

            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(record.appName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if record.isRepliable {
                        Image(systemName: "arrowshape.turn.up.left")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(record.timestamp, style: .relative)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                if !record.title.isEmpty {
                    Text(record.title)
                        .font(.subheadline.weight(.medium))
                }
                if !record.body.isEmpty {
                    Text(record.body)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }
        }
        .padding(.vertical, 4)
    }

    /// Rows re-render every second (the relative timestamp below), so without this
    /// cache every row would re-read and re-decode its icon from disk once a second.
    private static let iconCache = NSCache<NSURL, NSImage>()

    private static func cachedIcon(at url: URL) -> NSImage? {
        let key = url as NSURL
        if let cached = iconCache.object(forKey: key) { return cached }
        guard let image = NSImage(contentsOf: url) else { return nil }
        iconCache.setObject(image, forKey: key)
        return image
    }

    @ViewBuilder
    private var icon: some View {
        if let iconURL = record.iconURL, let nsImage = Self.cachedIcon(at: iconURL) {
            Image(nsImage: nsImage)
                .resizable()
                .aspectRatio(contentMode: .fill)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.secondary.opacity(0.15))
                Image(systemName: "app.badge")
                    .foregroundStyle(.secondary)
            }
        }
    }
}
