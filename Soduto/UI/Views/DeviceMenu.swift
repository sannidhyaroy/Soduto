//
//  DeviceMenu.swift
//  Soduto
//
//  Created by Giedrius Stanevičius on 2016-11-20.
//  Copyright © 2016 Soduto. All rights reserved.
//

import Foundation
import Cocoa

public class DeviceMenu: NSMenu {

    // MARK: Public properties

    public let device: Device


    // MARK: Init / Deinit

    public init(device: Device) {
        self.device = device

        super.init(title: device.name)

        self.autoenablesItems = false

        // Remote Control, Find My Device and media-player actions now live in the
        // device dashboard (as a section, a Quick Actions button, and Overview's
        // media player card, respectively), so they're left out of this menu to
        // avoid duplicating them in two places.
        let actions = device.serviceActions().filter { action in
            !(action.service is RemoteControlService)
                && !(action.service is FindMyService)
                && !(action.service is MediaPlayerService)
        }

        var actionsByGroup: [ServiceAction.Group:[ServiceAction]] = [:]
        for action in actions {
            if actionsByGroup[action.group] != nil {
                actionsByGroup[action.group]?.append(action)
            }
            else {
                actionsByGroup[action.group] = [action]
            }
        }

        for groupActions in actionsByGroup {
            for action in groupActions.value {
                let item = ServiceActionMenuItem(serviceAction: action)
                self.addItem(item)
            }
            self.addItem(NSMenuItem.separator())
        }
    }

    required public init(coder decoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}
