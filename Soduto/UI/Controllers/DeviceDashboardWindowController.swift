//
//  DeviceDashboardWindowController.swift
//  Soduto
//
//  Created by Sannidhya Roy on 20/03/26.
//  Copyright © 2026 Soduto. All rights reserved.
//

import Cocoa
import SwiftUI
import Combine

final class DeviceDashboardWindowController: NSWindowController, NSWindowDelegate {
    
    private(set) var model: DeviceDashboardModel
    private var titleCancellable: AnyCancellable?
    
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
        let model = DeviceDashboardModel(
            deviceDataSource: deviceDataSource,
            mediaPlayerService: mediaPlayerService,
            systemVolumeService: systemVolumeService,
            batteryService: batteryService,
            connectivityReportService: connectivityReportService,
            lockService: lockService,
            smsService: smsService,
            contactsService: contactsService,
            remoteControlService: remoteControlService,
            notificationsService: notificationsService
        )
        self.model = model
        
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "No Devices"
        // Without this, fullSizeContentView leaves no visible line between the
        // titlebar/toolbar area and the sidebar+detail content below it.
        window.titlebarSeparatorStyle = .line
        // At the old 560pt minimum, a 180pt-wide sidebar left the detail pane only
        // ~380pt wide - not enough to show all 5 section-picker segments without
        // truncating their labels.
        window.minSize = NSSize(width: 640, height: 400)

        super.init(window: window)
        window.delegate = self

        let rootView = DeviceDashboardView(model: model)
        let hostingController = NSHostingController(rootView: rootView)
        // By default the hosting controller resizes the window to whatever the SwiftUI
        // content currently wants, which differs by section and device - so the window
        // opened at a different size each time, ignoring the saved one. Let the user
        // size it instead.
        hostingController.sizingOptions = []
        window.contentViewController = hostingController
        // Setting the content view controller sizes the window to the view, so only now
        // restore the saved frame (or fall back to the default size, centered).
        window.setContentSize(NSSize(width: 960, height: 640))
        window.setFrameAutosaveName("DeviceDashboardWindow")
        if !window.setFrameUsingName("DeviceDashboardWindow") {
            window.center()
        }
        
        titleCancellable = model.$selectedDeviceId
            .combineLatest(model.$devices)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] (selectedId, devices) in
                if let id = selectedId, let device = devices.first(where: { $0.id == id }) {
                    self?.window?.title = device.device.name
                } else {
                    self?.window?.title = "No Devices"
                }
            }
    }
    
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
    
    // MARK: NSWindowDelegate
    
    func windowWillClose(_ notification: Notification) {
        onClose?()
    }
    
    // MARK: Public
    
    /// Called when the window closes. StatusBarMenuController sets this to nil out
    /// its strong reference, fully releasing the model and all Combine subscriptions.
    var onClose: (() -> Void)?
    
    func show() {
        if window?.isVisible == false {
            // Restore saved frame or fall back to center
            if window?.setFrameUsingName("DeviceDashboardWindow") == false {
                window?.center()
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
    
    func refreshDeviceList() {
        model.refreshDeviceList()
    }

    /// Shows the dashboard, if needed, selecting a device and jumping to one
    /// of its sections (Messages, Remote Control, …). Lets service actions
    /// that used to open a standalone window instead bring that device's
    /// page to the front in this single window.
    func select(deviceId: Device.Id, section: DashboardSection) {
        model.select(deviceId: deviceId, section: section)
        show()
    }

    /// Shows the dashboard at the Messages conversation an SMS notification belongs to.
    func openConversation(deviceId: Device.Id, notificationTitle: String) {
        model.openConversation(deviceId: deviceId, notificationTitle: notificationTitle)
        show()
    }
}
