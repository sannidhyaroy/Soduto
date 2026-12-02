//
//  RunCommandService.swift
//  Soduto
//
//  Created by Swapnil Devesh on 2025-04-19.
//  Copyright © 2025 Soduto. All rights reserved.
//

import Foundation
import Cocoa
import os

/// Run commands on remote devices or let remote devices run commands on this device
public class RunCommandService: BidirectionalService {
    
    // MARK: Types
    
    enum ActionId: ServiceAction.Id {
        case runCommand = 1
    }
    
    public struct Command: Codable {
        static let defaultShell = "/bin/zsh"
        
        let uuid: String
        var name: String
        var command: String
        var shell: String
        var isEnabled: Bool
        
        init(uuid: String, name: String, command: String, shell: String = Command.defaultShell, isEnabled: Bool = true) {
            self.uuid = uuid
            self.name = name
            self.command = command
            self.shell = shell
            self.isEnabled = isEnabled
        }
        
        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.uuid = try container.decode(String.self, forKey: .uuid)
            self.name = try container.decode(String.self, forKey: .name)
            self.command = try container.decode(String.self, forKey: .command)
            self.shell = try container.decodeIfPresent(String.self, forKey: .shell) ?? Command.defaultShell
            self.isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        }
    }
    
    
    // MARK: Properties
    
    public static let serviceId: Service.Id = "com.soduto.services.runcommand"
    
    public var incomingCapabilities: Set<Service.Capability> {
        var caps = Set<Service.Capability>()
        if incomingEnabled { caps.insert(DataPacket.runCommandRequestPacketType) }
        if outgoingEnabled { caps.insert(DataPacket.runCommandPacketType) }
        return caps
    }
    public var outgoingCapabilities: Set<Service.Capability> {
        var caps = Set<Service.Capability>()
        if incomingEnabled { caps.insert(DataPacket.runCommandPacketType) }
        if outgoingEnabled { caps.insert(DataPacket.runCommandRequestPacketType) }
        return caps
    }
    
    var userDefaults: UserDefaults = .standard
    let incomingPreferenceKey = AppDefaultsStore.Preferences.Services.RunCommand.incomingKey
    let outgoingPreferenceKey = AppDefaultsStore.Preferences.Services.RunCommand.outgoingKey
    
    public var localCommands: [Command] {
        get {
            guard let data = userDefaults.data(forKey: AppDefaultsStore.Preferences.Services.RunCommand.commandsKey) else { return [] }
            return (try? JSONDecoder().decode([Command].self, from: data)) ?? []
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            userDefaults.set(data, forKey: AppDefaultsStore.Preferences.Services.RunCommand.commandsKey)
            guard incomingEnabled else { return }
            for device in devices where device.incomingCapabilities.contains(DataPacket.runCommandPacketType) {
                sendCommandList(to: device)
            }
        }
    }
    
    private var devices: [Device] = []
    private var remoteCommands: [Device.Id: [String: [String: String]]] = [:]
    private var runningCommandIds = Set<String>()
    private static let finishedToastThreshold: TimeInterval = 3
    
    
    // MARK: ServiceBase
    
    public func configure(with userDefaults: UserDefaults) {
        self.userDefaults = userDefaults
        // Transitional: this override exists only for the 3.x migration below, remove it in 5.0.0 with `migrateLegacyCommands()`
        self.migrateLegacyCommands()
    }
    
    /// Moves Run Commands saved by Soduto 3.x under the old `runCommands` key into `commandsKey`.
    /// Users who never saved a command have no old key, so nothing happens for them.
    /// The old entries have no `shell` or `isEnabled`, so they get `/bin/sh`, the shell 3.x ran every command with, and stay enabled as they were in 3.x.
    /// Commands already under the new key are kept, and an old command is only added when its `uuid` is not already there.
    /// The old key is deleted only after the new key is read back and every old command is confirmed present in it.
    /// Data that fails to decode is left untouched, so a failed migration never loses commands and is retried on the next launch.
    /// Transitional: remove in 5.0.0, once upgrades straight from 3.x are no longer expected.
    /// Removing it means deleting this function and the `configure(with:)` override that calls it, so the default `ServiceBase` implementation applies again.
    private func migrateLegacyCommands() {
        let legacyKey = "runCommands"
        let currentKey = AppDefaultsStore.Preferences.Services.RunCommand.commandsKey
        guard let legacyData = userDefaults.data(forKey: legacyKey) else { return }
        
        guard let decodedLegacyCommands = try? JSONDecoder().decode([Command].self, from: legacyData) else {
            Logger.services.error("Couldn't decode run commands saved under the legacy key, leaving them in place")
            return
        }
        // Keep `/bin/sh` rather than the `/bin/zsh` default, so a migrated command never changes how it runs
        let legacyCommands = decodedLegacyCommands.map { command in
            var command = command
            command.shell = "/bin/sh"
            return command
        }
        // An empty saved list holds nothing to carry over, so it's removed without creating the new key
        guard !legacyCommands.isEmpty else {
            userDefaults.removeObject(forKey: legacyKey)
            return
        }
        
        var existingCommands: [Command] = []
        if let currentData = userDefaults.data(forKey: currentKey) {
            guard let decoded = try? JSONDecoder().decode([Command].self, from: currentData) else {
                Logger.services.error("Couldn't decode current run commands, leaving the legacy run commands in place")
                return
            }
            existingCommands = decoded
        }
        
        // Nothing is written when an earlier launch already copied everything but didn't get to delete the old key
        let existingIds = Set(existingCommands.map(\.uuid))
        let addedCommands = legacyCommands.filter { !existingIds.contains($0.uuid) }
        if !addedCommands.isEmpty {
            guard let data = try? JSONEncoder().encode(existingCommands + addedCommands) else {
                Logger.services.error("Couldn't encode migrated run commands, leaving the legacy run commands in place")
                return
            }
            userDefaults.set(data, forKey: currentKey)
        }
        
        guard let savedData = userDefaults.data(forKey: currentKey),
              let savedCommands = try? JSONDecoder().decode([Command].self, from: savedData),
              Set(legacyCommands.map(\.uuid)).isSubset(of: Set(savedCommands.map(\.uuid))) else {
            Logger.services.error("Migrated run commands didn't read back intact, leaving the legacy run commands in place")
            return
        }
        userDefaults.removeObject(forKey: legacyKey)
        Logger.services.info("Migrated \(addedCommands.count, privacy: .public) of \(legacyCommands.count, privacy: .public) run commands from the legacy storage key")
    }
    
    
    // MARK: Service
    
    public func handleDataPacket(_ dataPacket: DataPacket, fromDevice device: Device, onConnection connection: Connection) -> Bool {
        do {
            switch dataPacket.type {
            case DataPacket.runCommandPacketType:
                guard outgoingEnabled else { return true }
                if let commandList = try dataPacket.getCommandList() {
                    self.remoteCommands[device.id] = commandList
                    Logger.services.debug("Received command list from \(device.name, privacy: .public)")
                }
            case DataPacket.runCommandRequestPacketType:
                if let key = try dataPacket.getRequestKey() {
                    guard incomingEnabled else { return true }
                    executeLocalCommand(key, device: device)
                } else if try dataPacket.isRequestingCommandList() {
                    guard incomingEnabled else { return true }
                    sendCommandList(to: device)
                }
            default:
                return false
            }
        } catch {
            Logger.services.error("Error handling run command packet: \(error, privacy: .public)")
        }
        return true
    }
    
    public func setup(for device: Device) {
        guard !self.devices.contains(where: { $0.id == device.id }) else { return }
        
        self.devices.append(device)
        
        if device.incomingCapabilities.contains(DataPacket.runCommandRequestPacketType) {
            send(DataPacket.runCommandListRequestPacket(), to: device)
        }
        
        if incomingEnabled, device.incomingCapabilities.contains(DataPacket.runCommandPacketType) {
            sendCommandList(to: device)
        }
    }
    
    public func cleanup(for device: Device) {
        if let index = self.devices.firstIndex(where: { $0.id == device.id }) {
            self.devices.remove(at: index)
        }
        self.remoteCommands.removeValue(forKey: device.id)
    }
    
    public func actions(for device: Device) -> [ServiceAction] {
        guard outgoingEnabled else { return [] }
        guard device.incomingCapabilities.contains(DataPacket.runCommandRequestPacketType) else { return [] }
        guard let deviceCommands = remoteCommands[device.id], !deviceCommands.isEmpty else { return [] }
        
        let commandActions: [ServiceAction] = deviceCommands.compactMap { uuid, commandInfo in
            guard let name = commandInfo["name"] else { return nil }
            return ServiceAction(
                id: ActionId.runCommand.rawValue,
                title: name,
                description: "Run command on remote device",
                service: self,
                device: device,
                userInfo: ["uuid": uuid]
            )
        }
        
        return [ServiceAction(
            id: ActionId.runCommand.rawValue,
            title: "Run Command",
            description: "Run a command on the remote device",
            service: self,
            device: device,
            children: commandActions
        )]
    }
    
    public func performAction(_ id: ServiceAction.Id, forDevice device: Device, userInfo: [String: Any]?) {
        guard let actionId = ActionId(rawValue: id) else { return }
        
        switch actionId {
        case .runCommand:
            guard let userInfo = userInfo, let uuid = userInfo["uuid"] as? String else { return }
            send(DataPacket.runCommandRequestPacket(key: uuid), to: device)
        }
    }
    
    
    // MARK: Private methods
    
    private func executeLocalCommand(_ key: String, device: Device) {
        guard let commandData = localCommands.first(where: { $0.uuid == key }) else {
            Logger.services.error("Command with key \(key, privacy: .public) not found")
            return
        }
        guard commandData.isEnabled else {
            Logger.services.notice("Refusing to execute disabled command: \(commandData.name, privacy: .public)")
            return
        }
        // A request for a command that's still running is skipped, so two copies never run at once, whichever device asks
        guard !runningCommandIds.contains(commandData.uuid) else {
            Logger.services.notice("Command '\(commandData.name, privacy: .public)' is already running, ignoring the request from \(device.name, privacy: .public)")
            MainActor.assumeIsolated { HUDToast.show("'\(commandData.name)' is already running", style: .warning) }
            return
        }
        
        Logger.services.debug("Executing command: \(commandData.name, privacy: .public)")
        
        let task = Process()
        task.launchPath = commandData.shell
        task.arguments = ["-l", "-c", commandData.command]
        
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        task.standardOutput = stdoutPipe
        task.standardError = stderrPipe
        
        // Drain the pipes asynchronously. Without an active reader, the
        // process would block forever once the pipe buffer fills (~64KB) on
        // verbose commands like `brew update`. readabilityHandler fires on a
        // private background queue, so draining proceeds while the command
        // runs; the termination handler below collects what was read
        var stdoutData = Data()
        var stderrData = Data()
        let dataLock = NSLock()
        
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            dataLock.lock()
            stdoutData.append(chunk)
            dataLock.unlock()
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            dataLock.lock()
            stderrData.append(chunk)
            dataLock.unlock()
        }
        
        let startedAt = Date()
        
        // Runs on a background thread once the command exits, so a slow command never blocks the app or its packet handling
        task.terminationHandler = { [weak self] task in
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            dataLock.lock()
            let stdout = String(data: stdoutData, encoding: .utf8) ?? ""
            let stderr = String(data: stderrData, encoding: .utf8) ?? ""
            dataLock.unlock()
            Self.logOutcome(of: commandData, exitCode: task.terminationStatus, stdout: stdout, stderr: stderr)
            let commandId = commandData.uuid
            let name = commandData.name
            let exitCode = task.terminationStatus
            let duration = Date().timeIntervalSince(startedAt)
            DispatchQueue.main.async {
                self?.runningCommandIds.remove(commandId)
                if exitCode != 0 {
                    MainActor.assumeIsolated { HUDToast.show("'\(name)' failed (exit \(exitCode))", style: .error) }
                } else if duration >= Self.finishedToastThreshold {
                    MainActor.assumeIsolated { HUDToast.show("'\(name)' finished", style: .success) }
                }
            }
        }
        
        do {
            try task.run()
            runningCommandIds.insert(commandData.uuid)
            MainActor.assumeIsolated { HUDToast.show("Running '\(commandData.name)' from \(device.name)", style: .info) }
        } catch {
            task.terminationHandler = nil
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            Logger.services.error("Error launching command '\(commandData.name, privacy: .public)': \(error, privacy: .public)")
            MainActor.assumeIsolated { HUDToast.show("Couldn't run '\(commandData.name)'", style: .error) }
        }
    }
    
    /// Logs how a command ended, with its output.
    private static func logOutcome(of commandData: Command, exitCode: Int32, stdout: String, stderr: String) {
        // Output can contain anything the command printed, so Release builds log only its size
        func logOutput(_ stream: String, _ text: String, asError: Bool) {
            guard !text.isEmpty else { return }
            #if DEBUG
                let message = "\(stream): \(text)"
            #else
                let message = "\(stream): \(text.utf8.count) bytes"
            #endif
            if asError {
                Logger.services.error("\(message, privacy: .public)")
            } else {
                Logger.services.debug("\(message, privacy: .public)")
            }
        }
        
        if exitCode == 0 {
            Logger.services.info("Command '\(commandData.name, privacy: .public)' completed (exit 0)")
            logOutput("stdout", stdout, asError: false)
        } else {
            Logger.services.error("Command '\(commandData.name, privacy: .public)' failed (exit \(exitCode, privacy: .public))")
            logOutput("stderr", stderr, asError: true)
            logOutput("stdout", stdout, asError: false)
        }
    }
    
    private func sendCommandList(to device: Device) {
        device.send(DataPacket.runCommandListPacket(commandList: localCommandsToDict()))
    }
    
    private func localCommandsToDict() -> [String: [String: String]] {
        var result: [String: [String: String]] = [:]
        for command in localCommands where command.isEnabled {
            result[command.uuid] = ["name": command.name, "command": command.command]
        }
        return result
    }
}


// MARK: - DataPacket (Run Command)

fileprivate extension DataPacket {
    
    // MARK: Types
    
    enum RunCommandError: Error {
        case wrongType
        case invalidCommandList
        case invalidKey
        case invalidRequestFlag
    }
    
    struct RunCommandProperty {
        static let key = "key"
        static let commandList = "commandList"
        static let requestCommandList = "requestCommandList"
    }
    
    
    // MARK: Properties
    
    static let runCommandPacketType = "kdeconnect.runcommand"
    static let runCommandRequestPacketType = "kdeconnect.runcommand.request"
    
    var isRunCommandPacket: Bool { return self.type == DataPacket.runCommandPacketType }
    var isRunCommandRequestPacket: Bool { return self.type == DataPacket.runCommandRequestPacketType }
    
    
    // MARK: Public static methods
    
    static func runCommandRequestPacket(key: String) -> DataPacket {
        return DataPacket(type: runCommandRequestPacketType, body: [RunCommandProperty.key: key as AnyObject])
    }
    
    static func runCommandListRequestPacket() -> DataPacket {
        return DataPacket(type: runCommandRequestPacketType, body: [RunCommandProperty.requestCommandList: true as AnyObject])
    }
    
    static func runCommandListPacket(commandList: [String: [String: String]]) -> DataPacket {
        let commandListString = try? JSONSerialization.data(withJSONObject: commandList)
        let commandListJSON = commandListString.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return DataPacket(type: runCommandPacketType, body: [RunCommandProperty.commandList: commandListJSON as AnyObject])
    }
    
    
    // MARK: Public methods
    
    func getCommandList() throws -> [String: [String: String]]? {
        try self.validateRunCommandType()
        guard body.keys.contains(RunCommandProperty.commandList) else { return nil }
        guard let commandListString = body[RunCommandProperty.commandList] as? String else { throw RunCommandError.invalidCommandList }
        guard let data = commandListString.data(using: .utf8) else { throw RunCommandError.invalidCommandList }
        return try JSONSerialization.jsonObject(with: data) as? [String: [String: String]]
    }
    
    func getRequestKey() throws -> String? {
        try self.validateRunCommandRequestType()
        guard body.keys.contains(RunCommandProperty.key) else { return nil }
        guard let value = body[RunCommandProperty.key] as? String else { throw RunCommandError.invalidKey }
        return value
    }
    
    func isRequestingCommandList() throws -> Bool {
        try self.validateRunCommandRequestType()
        guard body.keys.contains(RunCommandProperty.requestCommandList) else { return false }
        guard let value = body[RunCommandProperty.requestCommandList] as? NSNumber else { throw RunCommandError.invalidRequestFlag }
        return value.boolValue
    }
    
    func validateRunCommandType() throws {
        guard self.isRunCommandPacket else { throw RunCommandError.wrongType }
    }
    
    func validateRunCommandRequestType() throws {
        guard self.isRunCommandRequestPacket else { throw RunCommandError.wrongType }
    }
}
