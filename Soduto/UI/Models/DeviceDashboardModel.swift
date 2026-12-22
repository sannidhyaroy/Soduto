//
//  DeviceDashboardModel.swift
//  Soduto
//
//  Created by Sannidhya Roy on 20/03/26.
//  Copyright © 2026 Soduto. All rights reserved.
//

import Foundation
import Combine

/// Aggregated snapshot of a single paired device for the dashboard.
struct DashboardDevice: Identifiable {
    let id: Device.Id
    let device: Device
    var isReachable: Bool
    /// Stamped when this device last transitioned from reachable → unreachable
    var lastSeenDate: Date?
    /// Remote players; frozen at last-known state when unreachable
    var players: [PlayerRemote]
    /// Audio sinks; frozen at last-known state when unreachable
    var sinks: [String: SystemVolumeService.AudioSink]
    /// Battery status: used as an invalidation key so SwiftUI re-renders when it changes
    /// Views use `batteryService.statusBarImage()` for the actual rendered image
    var batteryStatus: BatteryService.BatteryStatus?
    /// Connectivity status: used as an invalidation key so SwiftUI re-renders when it changes
    /// Views use `connectivityReportService.statusBarImage()` for the actual rendered image
    var connectivityStatus: [ConnectivityReportService.ConnectivityStatus]?
    /// Remote device lock state, or `nil` if not yet reported by the device
    var isLocked: Bool?
}

/// Which section of a device's unified dashboard page is showing. Replaces
/// what used to be separate windows (Messages, Remote Control) - the
/// dashboard now hosts them all per-device, switched by this picker, instead
/// of spawning extra `NSWindow`s.
enum DashboardSection: String, CaseIterable, Identifiable, Hashable {
    case overview
    case messages
    case notifications
    case remoteControl
    case info

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: return "Overview"
        case .messages: return "Messages"
        case .notifications: return "Notifications"
        case .remoteControl: return "Remote Control"
        case .info: return "Info"
        }
    }

    var systemImage: String {
        switch self {
        case .overview: return "square.grid.2x2"
        case .messages: return "bubble.left.and.bubble.right"
        case .notifications: return "bell"
        case .remoteControl: return "cursorarrow.rays"
        case .info: return "info.circle"
        }
    }

    /// Sections only meaningful for a phone/tablet-like peer with the right
    /// services wired up; `DeviceDetailView` uses this to hide tabs the
    /// current device can't actually use (and to fall back to `.overview`
    /// if the device loses that capability while that section was showing).
    func isAvailable(for device: DashboardDevice, model: DeviceDashboardModel) -> Bool {
        switch self {
        case .overview, .info:
            return true
        case .messages:
            return model.smsService != nil
                && model.contactsService != nil
                && SMSService.deviceSupportsV2SMS(device.device)
                && device.device.pairingStatus == .Paired
        case .notifications:
            return model.notificationsService != nil
                && NotificationsService.deviceSupportsNotifications(device.device)
                && device.device.pairingStatus == .Paired
        case .remoteControl:
            return model.remoteControlService != nil && device.device.pairingStatus == .Paired
        }
    }
}

/// Central observable model for the Device Dashboard.
///
/// Aggregates state from `DeviceDataSource`, `MediaPlayerService`, `SystemVolumeService`,
/// and `BatteryService` into a unified list of `DashboardDevice` values. Views observe
/// this model and call its command methods, they never touch services directly.
@MainActor
final class DeviceDashboardModel: ObservableObject {

    @Published private(set) var devices: [DashboardDevice] = []
    @Published var selectedDeviceId: Device.Id?
    /// Which section is showing for the selected device. Shared across devices
    /// (switching device keeps you on, say, Messages for the new device) since
    /// that's what a tab bar / segmented control conventionally does.
    @Published var selectedSection: DashboardSection = .overview

    private let deviceDataSource: DeviceDataSource
    let mediaPlayerService: MediaPlayerService?
    let systemVolumeService: SystemVolumeService?
    let batteryService: BatteryService?
    let connectivityReportService: ConnectivityReportService?
    let lockService: LockService?
    let smsService: SMSService?
    let contactsService: ContactsService?
    let remoteControlService: RemoteControlService?
    let notificationsService: NotificationsService?

    private var cancellables: Set<AnyCancellable> = []
    /// Stamped when a device transitions from reachable → unreachable. Session-only.
    private var lastSeenDates: [Device.Id: Date] = [:]
    /// Last-known players before service cleared them on disconnect.
    private var cachedPlayers: [Device.Id: [PlayerRemote]] = [:]
    /// Last-known sinks before service cleared them on disconnect.
    private var cachedSinks: [Device.Id: [String: SystemVolumeService.AudioSink]] = [:]
    /// One `SMSDataModel` per device, lazily created the first time that
    /// device's Messages section is shown, then kept alive for the rest of
    /// the dashboard's lifetime so switching tabs/devices doesn't lose state
    /// or re-bootstrap the conversation list.
    private var smsModels: [Device.Id: SMSDataModel] = [:]

    init(deviceDataSource: DeviceDataSource,
         mediaPlayerService: MediaPlayerService?,
         systemVolumeService: SystemVolumeService?,
         batteryService: BatteryService?,
         connectivityReportService: ConnectivityReportService?,
         lockService: LockService?,
         smsService: SMSService? = nil,
         contactsService: ContactsService? = nil,
         remoteControlService: RemoteControlService? = nil,
         notificationsService: NotificationsService? = nil) {
        self.deviceDataSource = deviceDataSource
        self.mediaPlayerService = mediaPlayerService
        self.systemVolumeService = systemVolumeService
        self.batteryService = batteryService
        self.connectivityReportService = connectivityReportService
        self.lockService = lockService
        self.smsService = smsService
        self.notificationsService = notificationsService
        self.contactsService = contactsService
        self.remoteControlService = remoteControlService

        // Merge all service-change signals and debounce so rapid-fire packets
        // (battery every 3-8s, connectivity, player list) coalesce into a single
        // rebuildDevices() call instead of hammering the SwiftUI view tree.
        let serviceChanges: [AnyPublisher<Void, Never>] = [
            mediaPlayerService?.$players.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            systemVolumeService?.$remoteSinks.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            batteryService?.$statuses.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            connectivityReportService?.$statuses.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            lockService?.$remoteLockStates.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            // Notifications aren't in this list: nothing in DashboardDevice/rebuildDevices
            // reads notification history, so forwarding it here would just rebuild the whole
            // sidebar/detail tree on every incoming notification for no reason.
            NotificationCenter.default.publisher(for: Device.connectionTransportDidChangeNotification)
                .map { _ in () }.eraseToAnyPublisher()
        ].compactMap { $0 }

        Publishers.MergeMany(serviceChanges)
            .debounce(for: .milliseconds(200), scheduler: DispatchQueue.main)
            .sink { [weak self] in self?.rebuildDevices() }
            .store(in: &cancellables)
        
        // Use .scan to observe (previous, new) pairs so we can capture last-known
        // player/sink state at the exact moment the service clears it on disconnect.
        // This fires synchronously on the main thread when @Published changes.
        mediaPlayerService?.$players
            .scan(([Device.Id: [PlayerRemote]](), [Device.Id: [PlayerRemote]]())) { ($0.1, $1) }
            .sink { [weak self] old, new in
                guard let self else { return }
                for id in old.keys where new[id] == nil || new[id]!.isEmpty {
                    if let players = old[id], !players.isEmpty {
                        self.cachedPlayers[id] = players
                    }
                }
            }
            .store(in: &cancellables)
        
        systemVolumeService?.$remoteSinks
            .scan(([Device.Id: [String: SystemVolumeService.AudioSink]](),
                   [Device.Id: [String: SystemVolumeService.AudioSink]]())) { ($0.1, $1) }
            .sink { [weak self] old, new in
                guard let self else { return }
                for id in old.keys where new[id] == nil || new[id]!.isEmpty {
                    if let sinks = old[id], !sinks.isEmpty {
                        self.cachedSinks[id] = sinks
                    }
                }
            }
            .store(in: &cancellables)
        
        rebuildDevices()
    }
    
    /// Called by `StatusBarMenuController` whenever device connectivity or pairing state changes.
    func refreshDeviceList() {
        rebuildDevices()
    }

    /// Selects a device and section, e.g. when a service action ("Messages",
    /// "Control Device") asks the dashboard to show that device's page
    /// instead of opening a window of its own.
    func select(deviceId: Device.Id, section: DashboardSection) {
        self.selectedDeviceId = deviceId
        self.selectedSection = section
    }

    /// Shows a device's Messages section and opens the conversation whose title
    /// matches an SMS notification's (see `SMSDataModel.selectThread(matchingNotificationTitle:)`).
    func openConversation(deviceId: Device.Id, notificationTitle: String) {
        select(deviceId: deviceId, section: .messages)
        guard let device = devices.first(where: { $0.id == deviceId }),
              let smsModel = smsModel(for: device) else { return }
        smsModel.selectThread(matchingNotificationTitle: notificationTitle)
    }

    /// The `SMSDataModel` for a device's Messages section, creating (and
    /// bootstrapping) it the first time it's needed. Returns nil if SMS
    /// support isn't wired up (`smsService`/`contactsService` unavailable).
    func smsModel(for device: DashboardDevice) -> SMSDataModel? {
        guard let smsService, let contactsService else { return nil }
        if let existing = smsModels[device.id] { return existing }
        let model = SMSDataModel(device: device.device, smsService: smsService, contactsService: contactsService)
        smsModels[device.id] = model
        return model
    }

    // MARK: - Media Player Commands
    
    func playPause(for player: PlayerRemote) {
        mediaPlayerService?.controlPlayPause(for: player)
    }
    
    func stop(for player: PlayerRemote) {
        mediaPlayerService?.controlStop(for: player)
    }
    
    func next(for player: PlayerRemote) {
        mediaPlayerService?.controlNext(for: player)
    }
    
    func previous(for player: PlayerRemote) {
        mediaPlayerService?.controlPrevious(for: player)
    }
    
    func setVolume(_ volume: Int, for player: PlayerRemote) {
        mediaPlayerService?.controlSetVolume(for: player, volume: volume)
    }
    
    func setPosition(_ positionMs: Int, for player: PlayerRemote) {
        mediaPlayerService?.controlSetPosition(for: player, positionMs: positionMs)
    }
    
    func seek(_ seconds: Int, for player: PlayerRemote) {
        mediaPlayerService?.controlSeek(for: player, offsetUs: seconds * 1_000_000)
    }
    
    func setLoopStatus(_ loopStatus: String, for player: PlayerRemote) {
        mediaPlayerService?.controlSetLoopStatus(for: player, loopStatus: loopStatus)
    }
    
    func setShuffle(_ shuffle: Bool, for player: PlayerRemote) {
        mediaPlayerService?.controlSetShuffle(for: player, shuffle: shuffle)
    }
    
    // MARK: - System Volume Commands
    
    func setSinkVolume(_ volume: Int, sink: SystemVolumeService.AudioSink, device: Device) {
        systemVolumeService?.setRemoteSinkVolume(volume, sinkName: sink.name, onDevice: device)
    }
    
    // MARK: - Private
    
    private func rebuildDevices() {
        // Defer to next runloop to avoid "Publishing changes from within view updates" error
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            
            // Snapshot previous reachability so we can detect transitions below
            let previousReachable = Dictionary(uniqueKeysWithValues: self.devices.map { ($0.id, $0.isReachable) })
            
            // Include both tracked (paired) and config-only (unavailable) devices so the
            // sidebar always shows all paired devices regardless of connectivity state
            let allPaired = self.deviceDataSource.pairedDevices + self.deviceDataSource.unavailableDevices
            let reachableIds = Set(self.deviceDataSource.pairedRechableDevices.map(\.id))
            
            // Stamp last-seen whenever a device transitions reachable → unreachable
            let now = Date()
            for device in allPaired {
                let wasReachable = previousReachable[device.id] ?? false
                let isNowReachable = reachableIds.contains(device.id)
                if wasReachable && !isNowReachable {
                    self.lastSeenDates[device.id] = now
                }
            }
            
            self.devices = allPaired.map { device in
                let isNowReachable = reachableIds.contains(device.id)
                // Use live service data when reachable; fall back to cache when offline
                // so the UI shows a frozen but meaningful last-known state.
                let players = isNowReachable
                    ? (self.mediaPlayerService?.players[device.id] ?? [])
                    : (self.cachedPlayers[device.id] ?? [])
                let sinks = isNowReachable
                    ? (self.systemVolumeService?.remoteSinks[device.id] ?? [:])
                    : (self.cachedSinks[device.id] ?? [:])
                return DashboardDevice(
                    id: device.id,
                    device: device,
                    isReachable: isNowReachable,
                    lastSeenDate: self.lastSeenDates[device.id],
                    players: players,
                    sinks: sinks,
                    batteryStatus: self.batteryService?.statuses[device.id],
                    connectivityStatus: self.connectivityReportService?.statuses[device.id],
                    isLocked: self.lockService?.remoteLockStates[device.id]
                )
            }
            .sorted { $0.device.name < $1.device.name }
            
            // Auto-select first device if nothing is selected or selection is gone
            if self.selectedDeviceId == nil || !self.devices.contains(where: { $0.id == self.selectedDeviceId }) {
                self.selectedDeviceId = self.devices.first?.id
            }
        }
    }
}
