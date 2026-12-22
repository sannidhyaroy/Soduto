//
//  AppDelegate.swift
//  Soduto
//
//  Created by Giedrius Stanevičius on 2016-07-06.
//  Copyright © 2016 Soduto. All rights reserved.
//

import Cocoa
import Foundation
import os
import UserNotifications
import MediaPlayer

@NSApplicationMain
class AppDelegate: NSObject, NSApplicationDelegate, DeviceManagerDelegate {
    
    var validDevices: [Device] = []
    @IBOutlet weak var statusBarMenuController: StatusBarMenuController!
    var welcomeWindowController: WelcomeWindowController?
    
    let config = Configuration()
    let connectionProvider: ConnectionProvider
    let bluetoothConnectionProvider: BluetoothConnectionProvider
    let deviceManager: DeviceManager
    let serviceManager = ServiceManager()
    private(set) var userNotificationManager: UserNotificationManager!
    let updateManager: UpdateManager
    private var heartbeatTimer: Timer?
    /// Shows the Dock icon and app menu while a Soduto window is open (see `DockPresence`).
    private var dockPresence: DockPresence?

    override init() {
        self.connectionProvider = ConnectionProvider(config: config)
        self.bluetoothConnectionProvider = BluetoothConnectionProvider(config: config)
        self.deviceManager = DeviceManager(config: config, serviceManager: self.serviceManager)
        self.updateManager = UpdateManager()

        super.init()

        self.checkOneAppInstanceRunning()
    }
    
    
    // MARK: NSApplicationDelegate
    
    func applicationDidFinishLaunching(_ aNotification: Notification) {
        self.userNotificationManager = UserNotificationManager(config: self.config, serviceManager: self.serviceManager, deviceManager: self.deviceManager)
        self.config.capabilitiesDataSource = self.serviceManager
        self.connectionProvider.delegate = self.deviceManager
        self.bluetoothConnectionProvider.delegate = self.deviceManager
        self.statusBarMenuController.deviceDataSource = self.deviceManager
        self.statusBarMenuController.serviceManager = self.serviceManager
        self.statusBarMenuController.config = self.config
        self.deviceManager.delegate = self

        self.serviceManager.add(service: NotificationsService())
        self.serviceManager.add(service: ClipboardService())
        self.serviceManager.add(service: SftpService())
        self.serviceManager.add(service: ShareService())
        self.serviceManager.add(service: TelephonyService())
        self.serviceManager.add(service: ContactsService())
        self.serviceManager.add(service: SMSService())
        self.serviceManager.add(service: PingService())
        self.serviceManager.add(service: BatteryService())
        self.serviceManager.add(service: SystemVolumeService())
        self.serviceManager.add(service: ConnectivityReportService())
        self.serviceManager.add(service: FindMyService())
        self.serviceManager.add(service: PresenterService())
        self.serviceManager.add(service: RemoteInputService())
        self.serviceManager.add(service: DigitizerService())
        self.serviceManager.add(service: RemoteControlService())
        self.serviceManager.add(service: LockService())
        self.serviceManager.add(service: WebcamService())
        self.serviceManager.add(service: RunCommandService())
        self.serviceManager.add(service: MediaPlayerService())
        self.statusBarMenuController.startServiceObservers()
        
        self.updateValidDevices()
        self.startHeartbeat()
        let notificationName = AppDefaultsStore.DarwinNotifications.shareHandoff as CFString
        let notificationCenter = CFNotificationCenterGetDarwinNotifyCenter()
        registerShareExtensionObserver(notificationCenter, notificationName)
        
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(wakeUpListener(_:)), name: NSWorkspace.didWakeNotification, object: nil)
        
        self.connectionProvider.start()
        if AppDefaultsStore.Preferences.bluetoothEnabled {
            self.bluetoothConnectionProvider.start()
        }

        // Soduto still starts as a background (menu bar) app - Info.plist's LSUIElement -
        // and only becomes a regular app with a Dock icon and menu bar while one of its
        // windows is open.
        NSApp.mainMenu = self.makeMainMenu()
        self.dockPresence = DockPresence()

        showWelcomeWindow()
    }

    /// Clicking the Dock icon, or opening Soduto again while it runs in the background,
    /// with no window open brings up the dashboard.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            self.statusBarMenuController.openDashboard(nil)
        }
        return true
    }

    // Closing the last window keeps Soduto running in the background.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    @objc private func checkForUpdatesFromMenu(_ sender: Any?) {
        self.updateManager.updaterController.checkForUpdates(sender)
    }

    /// The menu bar shown while Soduto is a regular app (it isn't visible otherwise).
    private func makeMainMenu() -> NSMenu {
        let mainMenu = NSMenu()

        func item(_ title: String, _ action: Selector?, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = target
            return item
        }
        func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let menuItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            menuItem.submenu = menu
            mainMenu.addItem(menuItem)
            return menuItem
        }

        let appName = ProcessInfo.processInfo.processName
        _ = submenu(appName, [
            item("About \(appName)", #selector(StatusBarMenuController.showAboutWindow(_:)), target: self.statusBarMenuController),
            .separator(),
            item("Settings…", #selector(StatusBarMenuController.openPreferences(_:)), ",", target: self.statusBarMenuController),
            item("Check for Updates…", #selector(checkForUpdatesFromMenu(_:)), target: self),
            .separator(),
            item("Hide \(appName)", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("Quit \(appName)", #selector(NSApplication.terminate(_:)), "q"),
        ])

        _ = submenu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Delete", #selector(NSText.delete(_:))),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])

        let window = submenu("Window", [
            item("Dashboard", #selector(StatusBarMenuController.openDashboard(_:)), "0", target: self.statusBarMenuController),
            .separator(),
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
            .separator(),
            item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))),
        ])
        NSApp.windowsMenu = window.submenu

        return mainMenu
    }
    
    func applicationWillTerminate(_ aNotification: Notification) {
        heartbeatTimer?.invalidate()
        AppDefaultsStore.ShareExtension.appLastHeartbeat = 0
        AppDefaultsStore.ShareExtension.reachableDevices = []

        // Neither of these providers' deinit is guaranteed to run as the process exits -
        // without an explicit stop() here, the Bluetooth RFCOMM incoming-channel-open
        // notification and the published SDP service record are left registered with the
        // OS for a process that's about to disappear. The next launch's registration for
        // the same channel can then go unused, since the stale one still "owns" it,
        // silently swallowing incoming Bluetooth connections at the OS level.
        self.connectionProvider.stop()
        self.bluetoothConnectionProvider.stop()
    }
    
    
    // MARK: DeviceManagerDelegate
    
    func deviceManager(_ manager: DeviceManager, didChangeDeviceState device: Device) {
        self.statusBarMenuController.refreshDeviceLists()
        self.welcomeWindowController?.refreshDeviceLists()
        self.updateValidDevices()
    }
    
    func deviceManager(_ manager: DeviceManager, didReceivePairingRequest request: PairingRequest, forDevice device: Device) {
        Logger.general.debug("deviceManager(<\(String(describing: request), privacy: .public)> didReceivePairingRequest:<\(String(describing: request), privacy: .public)> forDevice:<\(String(describing: device), privacy: .public)>)")
        PairingInterfaceController.showPairingWindow(for: device)
    }
    
    
    // MARK: Private
    
    private func checkOneAppInstanceRunning() {
        let lockFileName = FileManager.default.compatTemporaryDirectory.appendingPathComponent(self.config.hostDeviceId).appendingPathExtension("lock").path
        if !tryLock(lockFileName) {
            let alert = NSAlert()
            alert.addButton(withTitle: "Quit Soduto")
            alert.informativeText = NSLocalizedString("Another instance of the app is already running!", comment: "")
            alert.messageText = Bundle.main.bundleIdentifier?.components(separatedBy: ".").last ?? ""
            alert.runModal()
            NSApp.terminate(self)
        }
    }
    
    private func showWelcomeWindow() {
        guard self.config.knownDeviceConfigs().filter({ $0.isPaired }).isEmpty else { return }
        
        let storyboard = NSStoryboard(name: "WelcomeWindow", bundle: nil)
        guard let controller = storyboard.instantiateInitialController() as? WelcomeWindowController else { assertionFailure("Could not load welcome window controller."); return }
        
        NSApp.activate(ignoringOtherApps: true)
        
        controller.deviceDataSource = self.deviceManager
        controller.dismissHandler = { [weak self] _ in self?.welcomeWindowController = nil }
        controller.showWindow(nil)
        self.welcomeWindowController = controller
    }
    
    // MARK: WakeUP Function
    
    @objc private func wakeUpListener(_ aNotification: Notification) {
        self.connectionProvider.restart()
        self.updateValidDevices()
    }
    
    // MARK: Extension Support
    
    private func startHeartbeat() {
        AppDefaultsStore.ShareExtension.appLastHeartbeat = Date().timeIntervalSince1970
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
            AppDefaultsStore.ShareExtension.appLastHeartbeat = Date().timeIntervalSince1970
        }
    }
    
    public func updateValidDevices() {
        self.validDevices = deviceManager.pairedRechableDevices
        let deviceEntries: [[String: String]] = self.validDevices.map { [
            "id": $0.id,
            "name": $0.name,
            "type": $0.type.rawValue
        ] }
        AppDefaultsStore.ShareExtension.reachableDevices = deviceEntries
    }
    
    static func shared() -> AppDelegate {
        guard let delegate = NSApplication.shared.delegate as? AppDelegate else { fatalError("AppDelegate not configured") }
        return delegate
    }
    
    /// Darwin Notification Center Observer to observe notifications from Share Extension
    fileprivate func registerShareExtensionObserver(_ notificationCenter: CFNotificationCenter?, _ notificationName: CFString) {
        CFNotificationCenterAddObserver(notificationCenter, nil, { _, _, _, _, _ in
            AppDelegate.shared().handleShareExtensionTrigger()
        }, notificationName, nil, .deliverImmediately)
    }
    
    private func handleShareExtensionTrigger() {
        guard let deviceId = AppDefaultsStore.ShareExtension.selectedDevice, !deviceId.isEmpty else {
            UserNotificationHelper.show(title: "Soduto Share", body: "No target device was specified. Please try sharing again.", sound: true, id: "NoDeviceSelected")
            return
        }
        
        let bookmarks = AppDefaultsStore.ShareExtension.fileBookmarkData ?? []
        let texts = AppDefaultsStore.ShareExtension.sharedTexts ?? []
        
        guard !bookmarks.isEmpty || !texts.isEmpty else {
            ShareService.reportExtensionTransferStatus(deviceId: deviceId, status: "failed")
            UserNotificationHelper.show(title: "Soduto Share", body: "Nothing to share. Please try again.", sound: true, id: "NoShareData")
            return
        }
        
        guard let shareService = self.serviceManager.service(ofType: ShareService.self) else {
            ShareService.reportExtensionTransferStatus(deviceId: deviceId, status: "failed")
            UserNotificationHelper.show(title: "Soduto Share", body: "Share service is not available. Please restart Soduto.", sound: true, id: "ShareServiceUnavailable")
            return
        }
        
        guard let device = self.deviceManager.device(withId: deviceId) else {
            ShareService.reportExtensionTransferStatus(deviceId: deviceId, status: "failed")
            UserNotificationHelper.show(title: "Soduto Share", body: "The selected device is no longer reachable.", sound: true, id: "DeviceUnreachable")
            return
        }
        
        // Pass 1: resolve all bookmarks into URLs without sending yet
        // This lets us pre-count file uploads and register the batch BEFORE sending,
        // so each packet can be stamped with `numberOfFiles` (protocol requirement)
        var resolvedUrls: [URL] = []
        var failedCount = 0
        for data in bookmarks {
            do {
                var isStale = false
                let url = try URL(resolvingBookmarkData: data, options: .withoutUI, relativeTo: nil, bookmarkDataIsStale: &isStale)
                resolvedUrls.append(url)
            } catch {
                failedCount += 1
                Logger.general.error("Failed to resolve bookmark: \(error, privacy: .public)")
            }
        }
        
        // Pre-count valid file uploads (non-directory file: URLs that ShareService will queue)
        let fileUrls = resolvedUrls.filter { url -> Bool in
            var isDirectory: ObjCBool = false
            return url.isFileURL
                && FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                && !isDirectory.boolValue
        }
        let estimatedTotalBytes = fileUrls.reduce(Int64(0)) { sum, url in
            sum + ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0)
        }
        
        // Register batch BEFORE sending so shareFromExtension can stamp numberOfFiles on packets
        //
        // Pre-count vs actual-queue mismatch: our filter (fileExists + !isDirectory) mirrors the
        // checks inside dataPacket(forFileUrl:), with one exception: InputStream(url:) could
        // theoretically return nil for a file that exists. If that happened, the batch would be
        // registered for N but only (N - 1) packets sent, leaving isDone unreachable
        // In practice this is not a real risk: the Share extension uses Security-scoped bookmarks,
        // and a successful bookmark resolution guarantees OS-level read access, so InputStream
        // creation will always succeed for any URL that passes our filter
        if !fileUrls.isEmpty {
            shareService.beginTrackingExtensionUploads(deviceId: deviceId, fileCount: fileUrls.count, totalBytes: estimatedTotalBytes)
        }
        
        if failedCount > 0 {
            let message = failedCount == bookmarks.count
                ? "Soduto Share doesn't have permissions to read files in this directory. Drag the file to the menu bar icon to share!"
                : "\(failedCount) of \(bookmarks.count) items could not be shared."
            UserNotificationHelper.show(title: "Soduto Share", subtitle: "Oops! We got lost!", body: message, sound: true, id: "FileAccessDenied")
        }
        
        // Pass 2: send all resolved URLs
        var fileUploadCount = 0
        for url in resolvedUrls {
            switch shareService.shareFromExtension(url: url, to: device) {
            case .fileUploadQueued:    fileUploadCount += 1
            case .sentWithoutPayload:  break
            case .skipped:             failedCount += 1
            }
        }
        
        // Process shared texts
        for text in texts {
            shareService.shareFromExtension(text: text, to: device)
        }
        
        // File uploads are tracked by ShareService,it reports the real completion status via
        // Darwin notification when all uploads finish. Non-file transfers complete immediately
        if fileUploadCount == 0 {
            if failedCount == bookmarks.count && !bookmarks.isEmpty && texts.isEmpty {
                // Everything failed, nothing was sent
                ShareService.reportExtensionTransferStatus(deviceId: deviceId, status: "failed")
            } else {
                // Only URLs/texts were shared (no file payloads) — they complete immediately
                ShareService.reportExtensionTransferStatus(deviceId: deviceId, status: "success")
            }
        }
        
        // Clear consumed data (NOT transferStatuses, extension needs them)
        // Each device reads only its own transferStatus entry by ID & old entries are inert and cleared on extension deinit
        AppDefaultsStore.ShareExtension.fileBookmarkData = nil
        AppDefaultsStore.ShareExtension.sharedTexts = nil
        AppDefaultsStore.ShareExtension.selectedDevice = nil
    }
}


/// Switches Soduto between a background app (menu bar icon only) and a regular app
/// (Dock icon, app switcher, menu bar) depending on whether one of its windows is open.
///
/// Only titled windows count - the dashboard, Settings, Welcome, pairing, About, Remote
/// Control. Borderless toasts and overlays (transfer progress, HUDs, Find My Device)
/// don't bring up the Dock icon.
final class DockPresence {
    private var observers: [NSObjectProtocol] = []
    private var isRegular = false

    init() {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didBecomeMainNotification,
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.willCloseNotification,
        ]
        for name in names {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                // willClose arrives while the window is still on screen; look once it's gone.
                DispatchQueue.main.async { self?.update() }
            })
        }
        update()
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    private func update() {
        let hasWindow = NSApp.windows.contains { window in
            window.styleMask.contains(.titled) && (window.isVisible || window.isMiniaturized)
        }
        guard hasWindow != isRegular else { return }
        isRegular = hasWindow
        if hasWindow {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}

