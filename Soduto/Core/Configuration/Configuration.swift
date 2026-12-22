//
//  Configuration.swift
//  Soduto
//
//  Created by Giedrius Stanevičius on 2016-10-09.
//  Copyright © 2016 Soduto. All rights reserved.
//

import Foundation
import os
import ServiceManagement

public class DeviceConfiguration: NSObject {
    
    // MARK: Types
    
    public enum Property: String {
        case name = "name"
        case type = "type"
        case isPaired = "isPaired"
        case certificateName = "certificateName"
        case hwAddresses = "hwAddresses"
        case bluetoothAddress = "bluetoothAddress"
    }
    
    
    // MARK: Properties
    
    public let deviceId: Device.Id
    
    public var name: String {
        didSet {
            if self.name != oldValue {
                self.save()
            }
        }
    }
    
    public var type: DeviceType {
        didSet {
            if self.type != oldValue {
                self.save()
            }
        }
    }
    
    public var isPaired: Bool {
        didSet {
            if self.isPaired != oldValue {
                // A new pairing gets a new Bluetooth address pin (see `bluetoothAddress`).
                if !self.isPaired && !self.isLoading {
                    self.bluetoothAddress = ""
                }
                self.save()
            }
        }
    }
    
    public private(set) var certificateName: String {
        didSet {
            if self.certificateName != oldValue {
                self.save()
            }
        }
    }
    
    public var certificate: SecCertificate? {
        get {
            guard !self.certificateName.isEmpty else { return nil }
            
            return CertificateUtils.findCertificate(self.certificateName)
        }
        set {
            do {
                if self.certificateName.isEmpty && newValue != nil {
                    self.certificateName = DeviceConfiguration.defaultCertificateName(for: deviceId)
                }
                if !self.certificateName.isEmpty {
                    try CertificateUtils.deleteCertificate(self.certificateName)
                }
                if let newValue = newValue {
                    try CertificateUtils.addCertificate(newValue, name: self.certificateName)
                }
                else {
                    self.certificateName = ""
                }
            }
            catch {
                Logger.config.error("Failed to update certificate: \(error, privacy: .public)")
            }
        }
    }
    
    public var hostCertificate: SecIdentity? {
        return Configuration.hostCertificate(using: self.userDefaults)
    }
    
    public var hwAddresses: [String] {
        didSet {
            if self.hwAddresses != oldValue {
                self.save()
            }
        }
    }

    /// Bluetooth address this paired device was first seen at over Bluetooth, or empty.
    /// Bluetooth has no TLS handshake to prove a peer holds its certificate's private key,
    /// and the certificate itself is public, so later Bluetooth connections claiming this
    /// device must come from the same address (see `Connection.trustBluetoothPeer()`).
    /// Cleared when the device is unpaired.
    public var bluetoothAddress: String {
        didSet {
            if self.bluetoothAddress != oldValue {
                self.save()
            }
        }
    }
    
    
    private static let configKeyPrefix = "com/soduto/device/"
    private let userDefaults: UserDefaults
    private var isLoading: Bool = false
    
    
    // MARK: Init / Deinit
    
    init(deviceId: Device.Id, userDefaults: UserDefaults) {
        self.deviceId = deviceId
        self.userDefaults = userDefaults
        self.name = ""
        self.type = .Unknown
        self.isPaired = false
        self.certificateName = ""
        self.hwAddresses = []
        self.bluetoothAddress = ""
        
        super.init()
        
        self.load()
        self.startObserving()
    }
    
    convenience init(configKey: String, userDefaults: UserDefaults) {
        assert(DeviceConfiguration.isDeviceConfigKey(configKey), "configKey is not a valid device configuration key")
        
        let deviceId: Device.Id
        if DeviceConfiguration.isDeviceConfigKey(configKey) {
            deviceId = String(configKey[configKey.index(configKey.startIndex, offsetBy: DeviceConfiguration.configKeyPrefix.count)...])
        }
        else {
            deviceId = ""
        }
        
        self.init(deviceId: deviceId, userDefaults: userDefaults)
    }
    
    deinit {
        self.stopObserving()
    }
    
    
    // MARK: NSObject
    
    public override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey : Any]?, context: UnsafeMutableRawPointer?) {
        let key = DeviceConfiguration.configKey(for: deviceId)
        if keyPath == key {
            self.load()
        }
        else {
            super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context)
        }
    }
    
    
    // MARK: Public functions
    
    public class func isDeviceConfigKey(_ key: String) -> Bool {
        return key.hasPrefix(configKeyPrefix)
    }
    
    public func addHwAddress(_ address: String) {
        if !self.hwAddresses.contains(address) {
            self.hwAddresses.append(address)
            self.save()
        }
    }
    
    
    // MARK: Private
    
    class func defaultCertificateName(for deviceId: String) -> String {
        let safeDeviceId = deviceId.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed) ?? "undefined-\(Configuration.generateDeviceId())"
        return "Soduto Client (\(safeDeviceId))"
    }
    
    class func configKey(for deviceId: String) -> String {
        let safeDeviceId: String = deviceId.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed) ?? "undefined-\(Configuration.generateDeviceId())"
        return "\(configKeyPrefix)\(safeDeviceId)"
    }
    
    func load() {
        assert(!self.isLoading, "Loading should not be recursive")
        guard !self.isLoading else { return }
        
        isLoading = true
        
        let key = DeviceConfiguration.configKey(for: deviceId)
        if let attrs = self.userDefaults.dictionary(forKey: key) {
            self.name = attrs[Property.name.rawValue] as? String ?? self.name
            self.type = DeviceType(rawValue: attrs[Property.type.rawValue] as? String ?? "") ?? self.type
            self.isPaired = attrs[Property.isPaired.rawValue] as? Bool ?? self.isPaired
            self.certificateName = attrs[Property.certificateName.rawValue] as? String ?? self.certificateName
            self.hwAddresses = attrs[Property.hwAddresses.rawValue] as? [String] ?? self.hwAddresses
            self.bluetoothAddress = attrs[Property.bluetoothAddress.rawValue] as? String ?? self.bluetoothAddress
        }
        
        isLoading = false
    }
    
    func save() {
        guard !self.isLoading else { return }
        guard self.deviceId != "" else { return }
        
        let key = DeviceConfiguration.configKey(for: self.deviceId)
        let attrs:[String:AnyObject] = [
            Property.name.rawValue: self.name as AnyObject,
            Property.type.rawValue: self.type.rawValue as AnyObject,
            Property.isPaired.rawValue: self.isPaired as AnyObject,
            Property.certificateName.rawValue: self.certificateName as AnyObject,
            Property.hwAddresses.rawValue: self.hwAddresses as AnyObject,
            Property.bluetoothAddress.rawValue: self.bluetoothAddress as AnyObject
        ]
        self.userDefaults.set(attrs, forKey: key)
    }
    
    func startObserving() {
        let key = DeviceConfiguration.configKey(for: deviceId)
        self.userDefaults.addObserver(self, forKeyPath: key, options: .old, context: nil)
    }
    
    func stopObserving() {
        let key = DeviceConfiguration.configKey(for: deviceId)
        self.userDefaults.removeObserver(self, forKeyPath: key)
    }
}


public protocol CapabilitiesDataSource: AnyObject {
    var incomingCapabilities: Set<Service.Capability> { get }
    var outgoingCapabilities: Set<Service.Capability> { get }
}

public protocol HostConfiguration {
    var hostDeviceName: String { get }
    var hostDeviceType: DeviceType { get }
    var hostDeviceId: Device.Id { get }
    var incomingCapabilities: Set<Service.Capability> { get }
    var outgoingCapabilities: Set<Service.Capability> { get }
}

public protocol ServicesConfiguartion {
    func serviceConfig(for serviceId:Service.Id) -> ServiceConfiguration
}

public class Configuration: ConnectionConfiguration, DeviceManagerConfiguration, HostConfiguration {
    
    enum Property: String {
        case hostName = "hostName"
        case hostDeviceId = "hostDeviceId"
        case hostCertificateName = "hostCertificateName"
        case launchOnLogin = "launchOnLogin"
    }
    
    public weak var capabilitiesDataSource: CapabilitiesDataSource? = nil
    
    private let userDefaults: UserDefaults
    
    convenience init() {
        self.init(userDefaults: UserDefaults.standard)
    }
    
    init(userDefaults: UserDefaults) {
        self.userDefaults = userDefaults
        
        if self.userDefaults.string(forKey: Property.hostDeviceId.rawValue) == nil {
            self.userDefaults.set(Configuration.generateDeviceId(), forKey: Property.hostDeviceId.rawValue)
        }
        if self.userDefaults.string(forKey: Property.hostCertificateName.rawValue) == nil {
            self.userDefaults.set("Soduto Host", forKey: Property.hostCertificateName.rawValue)
        }
    }
    
    public var hostDeviceName: String {
        return Host.current().localizedName ?? "Soduto"
    }
    
    public var hostDeviceType: DeviceType {
        switch AppDefaultsStore.Preferences.deviceType {
        case 0:
            return .Desktop
        case 1:
            return .Laptop
        case 2:
            return .Phone
        case 3:
            return .Tablet
        case 4:
            return .TV
        default:
            return .Unknown
        }
    }
    
    public var hostDeviceId: Device.Id {
        return self.userDefaults.string(forKey: Property.hostDeviceId.rawValue)!
    }
    
    public var hostCertificate: SecIdentity? {
        return Configuration.hostCertificate(using: self.userDefaults)
    }
    
    public func deviceConfig(for deviceId: Device.Id) -> DeviceConfiguration {
        return DeviceConfiguration(deviceId: deviceId, userDefaults: self.userDefaults)
    }
    
    public func knownDeviceConfigs() -> [DeviceConfiguration] {
        var configs: [DeviceConfiguration] = []
        
        let allSettings = self.userDefaults.dictionaryRepresentation()
        let keys = allSettings.keys
        for key in keys {
            guard DeviceConfiguration.isDeviceConfigKey(key) else { continue }
            configs.append(DeviceConfiguration(configKey: key, userDefaults: self.userDefaults))
        }
        
        return configs
    }
    
    public func serviceConfig(for serviceId: Service.Id) -> ServiceConfiguration {
        return ServiceConfiguration(serviceId: serviceId, userDefaults: self.userDefaults)
    }
    
    public var incomingCapabilities: Set<Service.Capability> {
        return self.capabilitiesDataSource?.incomingCapabilities ?? Set()
    }
    
    public var outgoingCapabilities: Set<Service.Capability> {
        return self.capabilitiesDataSource?.outgoingCapabilities ?? Set()
    }
    
    public var launchOnLogin: Bool {
        get {
            if #available(macOS 13.0, *) {
                return SMAppService.mainApp.status == .enabled
            } else {
                return self.userDefaults.bool(forKey: Property.launchOnLogin.rawValue)
            }
        }
        set {
            if #available(macOS 13.0, *) {
                let loginItem = SMAppService.mainApp
                
                do {
                    if newValue {
                        if loginItem.status != .enabled {
                            try loginItem.register()
                        }
                    } else {
                        if loginItem.status == .enabled {
                            try loginItem.unregister()
                        }
                    }
                    
                    let isEnabled = loginItem.status == .enabled
                    self.userDefaults.set(isEnabled, forKey: Property.launchOnLogin.rawValue)
                } catch {
                    if newValue {
                        self.userDefaults.set(false, forKey: Property.launchOnLogin.rawValue)
                        SMAppService.openSystemSettingsLoginItems()
                        UserNotificationHelper.show(
                            title: "Launch on Login",
                            body: "Please enable Soduto under Login Items manually",
                            sound: true,
                            id: "LoginItemApproval",
                            urgency: .active
                        )
                    }
                }
            } else {
                if SMLoginItemSetEnabled((Bundle.main.bundleIdentifier! + "Launcher") as CFString, newValue) {
                    self.userDefaults.set(newValue, forKey: Property.launchOnLogin.rawValue)
                }
            }
        }
    }
    
    class func generateDeviceId() -> Device.Id {
        let uuid = UUID().uuidString
        let deviceId = String(uuid.map { return isSafeDeviceIdCharacter($0) ? $0 : "_" })
        return deviceId
    }
    
    class func isSafeDeviceIdCharacter(_ c: Character) -> Bool {
        return (c >= "0" && c <= "9") || (c >= "a" && c <= "z") || (c >= "A" && c <= "Z") || (c == "_")
    }
    
    fileprivate class func hostCertificate(using userDefaults: UserDefaults) -> SecIdentity? {
        guard let hostDeviceId = userDefaults.string(forKey: Property.hostDeviceId.rawValue) else {
            Logger.config.error("Failed to get host device ID")
            return nil
        }
        guard let name = userDefaults.string(forKey: Property.hostCertificateName.rawValue) else {
            Logger.config.error("Failed to get host certificate name")
            return nil
        }
        let expirationInterval = 60.0 * 60.0 * 24.0 * 365.0 * 10.0
        // The identity lives in the login keychain under a fixed name, shared by every
        // Soduto install of this user and outliving the app's container. An install with a
        // different device ID (a reset container, a test host, another bundle ID) can't use
        // that certificate: peers reject a CN that isn't the device ID in the identity packet
        // ("DeviceID in cert doesn't match deviceID in identity packet"). It must not replace
        // it either, since the install it belongs to is paired with that certificate: deleting
        // it breaks every pairing of that install. Such an install keeps its own identity under
        // a name that includes its device ID.
        let deviceName = "\(name) (\(hostDeviceId))"
        let identityName: String
        if CertificateUtils.findIdentity(deviceName) != nil {
            identityName = deviceName
        } else if let shared = CertificateUtils.findIdentity(name),
                  let commonName = commonName(of: shared), commonName != hostDeviceId {
            Logger.config.info("Host certificate \"\(name, privacy: .public)\" is for device \(commonName, privacy: .public), not \(hostDeviceId, privacy: .public); using \"\(deviceName, privacy: .public)\"")
            identityName = deviceName
        } else {
            identityName = name
        }
        do {
            return try CertificateUtils.getOrCreateIdentity(identityName, certCommonName: hostDeviceId, expirationInterval: expirationInterval)
        }
        catch {
            Logger.config.error("Failed to get host identity for SSL: \(error, privacy: .public)")
            return nil
        }

    }

    private class func commonName(of identity: SecIdentity) -> String? {
        var certificate: SecCertificate?
        var commonName: CFString?
        guard SecIdentityCopyCertificate(identity, &certificate) == noErr, let certificate,
              SecCertificateCopyCommonName(certificate, &commonName) == noErr else { return nil }
        return commonName as String?
    }
}
