import AccessoryAccess
import Foundation
import IOKit
import os
import Security
import Virtualization

/// Parsed fields from a standard 18-byte USB `IOUSBDeviceDescriptor`.
public struct USBAccessoryDescriptor: Sendable, Equatable {
    public let deviceClass: UInt8
    public let deviceSubClass: UInt8
    public let deviceProtocol: UInt8
    public let vendorID: UInt16
    public let productID: UInt16

    public init(
        deviceClass: UInt8,
        deviceSubClass: UInt8,
        deviceProtocol: UInt8,
        vendorID: UInt16,
        productID: UInt16
    ) {
        self.deviceClass = deviceClass
        self.deviceSubClass = deviceSubClass
        self.deviceProtocol = deviceProtocol
        self.vendorID = vendorID
        self.productID = productID
    }

    /// Parses standard USB 2.0/3.x `IOUSBDeviceDescriptor` bytes (minimum 12 bytes to cover idVendor/idProduct).
    public static func parse(from data: Data) -> USBAccessoryDescriptor? {
        guard data.count >= 12 else { return nil }
        return data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let devClass = ptr[4]
            let devSubClass = ptr[5]
            let devProto = ptr[6]
            let vid = UInt16(ptr[8]) | (UInt16(ptr[9]) << 8)
            let pid = UInt16(ptr[10]) | (UInt16(ptr[11]) << 8)
            return USBAccessoryDescriptor(
                deviceClass: devClass,
                deviceSubClass: devSubClass,
                deviceProtocol: devProto,
                vendorID: vid,
                productID: pid
            )
        }
    }

    public var formattedID: String {
        String(format: "%04x:%04x", vendorID, productID)
    }
}

/// UI-friendly snapshot of a connected host USB accessory available for macOS 27 passthrough.
public struct USBAccessoryItem: Identifiable, Sendable, Equatable {
    public let id: UInt64
    public let vendorID: UInt16
    public let productID: UInt16
    public let deviceClass: UInt8
    public let productName: String
    public let vendorName: String
    public var isAttached: Bool

    public init(
        id: UInt64,
        vendorID: UInt16,
        productID: UInt16,
        deviceClass: UInt8 = 0,
        productName: String,
        vendorName: String = "",
        isAttached: Bool = false
    ) {
        self.id = id
        self.vendorID = vendorID
        self.productID = productID
        self.deviceClass = deviceClass
        self.productName = productName
        self.vendorName = vendorName
        self.isAttached = isAttached
    }

    public var formattedID: String {
        String(format: "%04x:%04x", vendorID, productID)
    }

    public var displayTitle: String {
        if !productName.isEmpty {
            return productName
        }
        return "USB Device (\(formattedID))"
    }
}

/// Manages macOS 27 `AccessoryAccess` USB discovery and `VZUSBPassthroughDevice` live attach/detach
/// onto a `MacmonyVirtualMachine`'s `VZXHCIController`.
///
/// Checks the `com.apple.developer.accessory-access.usb` entitlement at runtime via `Security`
/// before calling `AAUSBAccessoryManager.shared`, ensuring unprovisioned builds degrade cleanly
/// with a clear status indicator rather than triggering an AMFI/XPC error.
public final class USBPassthroughManager: NSObject, AAUSBAccessoryListener, @unchecked Sendable {
    public static let requiredEntitlement = "com.apple.developer.accessory-access.usb"
    private static let logger = Logger(subsystem: "org.macmony.app", category: "usb")

    public let isEntitled: Bool
    public let bundleIdentifier: String

    private let lock = NSLock()
    private var isMonitoring = false
    private var accessories: [UInt64: AAUSBAccessory] = [:]
    private var itemsByID: [UInt64: USBAccessoryItem] = [:]
    private var attachedDevices: [UInt64: VZUSBPassthroughDevice] = [:]
    private var inFlightRegistryIDs: Set<UInt64> = []
    private var lastErrorMessage: String?

    public var onDevicesChanged: (@Sendable ([USBAccessoryItem]) -> Void)?
    /// Fired when a new USB accessory is dynamically connected (e.g. assigned via macOS menu bar).
    public var onAccessoryConnected: (@Sendable (USBAccessoryItem) -> Void)?
    public var onStatusError: (@Sendable (String?) -> Void)?

    public override init() {
        self.isEntitled = Self.hasUSBAccessoryEntitlement()
        self.bundleIdentifier = Bundle.main.bundleIdentifier ?? "org.macmony.app"
        super.init()
    }

    /// Reads the running binary's code-signed entitlements dictionary to check whether
    /// `com.apple.developer.accessory-access.usb` is present and `true`.
    public static func hasUSBAccessoryEntitlement() -> Bool {
        var code: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &code) == errSecSuccess, let selfCode = code else {
            return false
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, SecCSFlags(), &staticCode) == errSecSuccess,
              let sCode = staticCode
        else {
            return false
        }
        var infoCF: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(sCode, flags, &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any],
              let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        else {
            return false
        }
        return (entitlements[requiredEntitlement] as? Bool) == true
    }

    public var currentDevices: [USBAccessoryItem] {
        lock.lock(); defer { lock.unlock() }
        return sortedItemsLocked()
    }

    public func startMonitoring() {
        guard isEntitled else { return }
        lock.lock()
        guard !isMonitoring else {
            let snapshot = sortedItemsLocked()
            lock.unlock()
            onDevicesChanged?(snapshot)
            return
        }
        isMonitoring = true
        lock.unlock()

        AAUSBAccessoryManager.shared.registerListener(self, matchingCriteria: []) { [weak self] initial, error in
            guard let self else { return }
            if let error {
                let nsErr = error as NSError
                Self.logger.error("AAUSBAccessoryManager.registerListener failed: \(nsErr.domain, privacy: .public) code=\(nsErr.code) \(nsErr.localizedDescription, privacy: .public)")
                if ProcessInfo.processInfo.environment["MACMONY_USB_LOG"] == "1" {
                    fputs("USB_PASSTHROUGH_REGISTER=FAIL domain=\(nsErr.domain) code=\(nsErr.code) msg=\(nsErr.localizedDescription)\n", stderr)
                    fflush(stderr)
                }
                self.lock.lock()
                self.isMonitoring = false
                self.lastErrorMessage = error.localizedDescription
                let errCB = self.onStatusError
                self.lock.unlock()
                errCB?(error.localizedDescription)
                return
            }
            self.lock.lock()
            self.lastErrorMessage = nil
            for accessory in initial {
                self.upsertAccessoryLocked(accessory)
            }
            let snapshot = self.sortedItemsLocked()
            let devCB = self.onDevicesChanged
            let errCB = self.onStatusError
            self.lock.unlock()
            Self.logger.info("AAUSBAccessoryManager.registerListener OK initial_count=\(snapshot.count)")
            if ProcessInfo.processInfo.environment["MACMONY_USB_LOG"] == "1" {
                fputs("USB_PASSTHROUGH_REGISTER=OK entitled=true initial_count=\(snapshot.count)\n", stderr)
                for item in snapshot {
                    fputs("USB_ACCESSORY id=0x\(String(item.id, radix: 16)) vidpid=\(item.formattedID) name=\(item.displayTitle)\n", stderr)
                }
                fflush(stderr)
            }
            errCB?(nil)
            devCB?(snapshot)
        }
    }

    public func stopMonitoring() {
        guard isEntitled else { return }
        lock.lock()
        guard isMonitoring else {
            lock.unlock()
            return
        }
        isMonitoring = false
        lock.unlock()

        AAUSBAccessoryManager.shared.unregisterListener(self) {}
    }

    /// Attaches a discovered USB accessory live to a running VM's XHCI controller.
    public func attach(
        registryID: UInt64,
        to vm: MacmonyVirtualMachine,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        lock.lock()
        guard let accessory = accessories[registryID] else {
            lock.unlock()
            completion(.failure(MacmonyVMMError.vmStateOperationFailed(
                operation: "usb-attach",
                detail: "USB accessory 0x\(String(registryID, radix: 16)) is no longer connected"
            )))
            return
        }
        if attachedDevices[registryID] != nil || inFlightRegistryIDs.contains(registryID) {
            lock.unlock()
            completion(.success(()))
            return
        }
        inFlightRegistryIDs.insert(registryID)
        let title = itemsByID[registryID]?.displayTitle ?? "0x\(String(registryID, radix: 16))"
        lock.unlock()

        Self.logger.info("Attaching USB accessory \(title, privacy: .public) (registryID=0x\(String(registryID, radix: 16), privacy: .public))")
        if ProcessInfo.processInfo.environment["MACMONY_USB_LOG"] == "1" {
            fputs("USB_PASSTHROUGH_ATTACH_BEGIN id=0x\(String(registryID, radix: 16)) name=\(title)\n", stderr)
            fflush(stderr)
        }

        let passthroughCfg = VZUSBPassthroughDeviceConfiguration(device: accessory)
        let passthroughDevice: VZUSBPassthroughDevice
        do {
            passthroughDevice = try VZUSBPassthroughDevice(configuration: passthroughCfg)
        } catch {
            lock.lock()
            inFlightRegistryIDs.remove(registryID)
            lock.unlock()
            Self.logger.error("Failed to create VZUSBPassthroughDevice for \(title, privacy: .public): \(error.localizedDescription, privacy: .public)")
            completion(.failure(error))
            return
        }
        let deviceBox = PassthroughDeviceBox(passthroughDevice)

        vm.attachUSBPassthroughDevice(passthroughDevice) { [weak self] result in
            guard let self else {
                completion(result)
                return
            }
            switch result {
            case .success:
                self.lock.lock()
                self.inFlightRegistryIDs.remove(registryID)
                self.attachedDevices[registryID] = deviceBox.device
                if var item = self.itemsByID[registryID] {
                    item.isAttached = true
                    self.itemsByID[registryID] = item
                }
                let snapshot = self.sortedItemsLocked()
                let cb = self.onDevicesChanged
                self.lock.unlock()
                Self.logger.info("Attached USB accessory \(title, privacy: .public) OK")
                if ProcessInfo.processInfo.environment["MACMONY_USB_LOG"] == "1" {
                    fputs("USB_PASSTHROUGH_ATTACH=OK id=0x\(String(registryID, radix: 16)) name=\(title)\n", stderr)
                    fflush(stderr)
                }
                cb?(snapshot)
                completion(.success(()))
            case .failure(let error):
                self.lock.lock()
                self.inFlightRegistryIDs.remove(registryID)
                self.lock.unlock()
                let nsErr = error as NSError
                Self.logger.error("Attach USB accessory \(title, privacy: .public) failed: \(nsErr.domain, privacy: .public) code=\(nsErr.code) \(nsErr.localizedDescription, privacy: .public)")
                if ProcessInfo.processInfo.environment["MACMONY_USB_LOG"] == "1" {
                    fputs("USB_PASSTHROUGH_ATTACH=FAIL id=0x\(String(registryID, radix: 16)) domain=\(nsErr.domain) code=\(nsErr.code) msg=\(nsErr.localizedDescription)\n", stderr)
                    fflush(stderr)
                }
                completion(.failure(error))
            }
        }
    }

    /// Detaches an attached USB accessory live from a running VM's XHCI controller.
    public func detach(
        registryID: UInt64,
        from vm: MacmonyVirtualMachine,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        lock.lock()
        guard let device = attachedDevices[registryID], !inFlightRegistryIDs.contains(registryID) else {
            lock.unlock()
            completion(.success(()))
            return
        }
        inFlightRegistryIDs.insert(registryID)
        let title = itemsByID[registryID]?.displayTitle ?? "0x\(String(registryID, radix: 16))"
        lock.unlock()

        Self.logger.info("Detaching USB accessory \(title, privacy: .public)")
        vm.detachUSBPassthroughDevice(device) { [weak self] result in
            guard let self else {
                completion(result)
                return
            }
            self.lock.lock()
            self.inFlightRegistryIDs.remove(registryID)
            self.attachedDevices.removeValue(forKey: registryID)
            if var item = self.itemsByID[registryID] {
                item.isAttached = false
                self.itemsByID[registryID] = item
            }
            let snapshot = self.sortedItemsLocked()
            let cb = self.onDevicesChanged
            self.lock.unlock()
            if case .failure(let error) = result {
                Self.logger.error("Detach USB accessory \(title, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            } else {
                Self.logger.info("Detached USB accessory \(title, privacy: .public) OK")
            }
            cb?(snapshot)
            completion(result)
        }
    }

    /// Clears all attached-device tracking (e.g. when the VM stops).
    public func markAllDetached() {
        lock.lock()
        inFlightRegistryIDs.removeAll()
        attachedDevices.removeAll()
        for key in itemsByID.keys {
            itemsByID[key]?.isAttached = false
        }
        let snapshot = sortedItemsLocked()
        let cb = onDevicesChanged
        lock.unlock()
        cb?(snapshot)
    }

    /// Invoked from `VZUSBController.Delegate.usbController(_:usbPassthroughDeviceDidDisconnect:)`.
    public func handlePassthroughDeviceDisconnected(_ device: VZUSBPassthroughDevice) {
        lock.lock()
        let matchingIDs = attachedDevices.compactMap { (id, dev) in dev === device ? id : nil }
        for id in matchingIDs {
            inFlightRegistryIDs.remove(id)
            attachedDevices.removeValue(forKey: id)
            itemsByID[id]?.isAttached = false
        }
        let snapshot = sortedItemsLocked()
        let cb = onDevicesChanged
        lock.unlock()
        if !matchingIDs.isEmpty {
            Self.logger.info("USB passthrough device disconnected by framework (count=\(matchingIDs.count))")
            cb?(snapshot)
        }
    }

    // MARK: - AAUSBAccessoryListener

    public func usbAccessoryDidConnect(_ usbAccessory: AAUSBAccessory) {
        lock.lock()
        upsertAccessoryLocked(usbAccessory)
        let connectedItem = itemsByID[usbAccessory.registryID]
        let snapshot = sortedItemsLocked()
        let cb = onDevicesChanged
        let connectCB = onAccessoryConnected
        lock.unlock()
        if let item = connectedItem {
            Self.logger.info("USB accessory connected: \(item.displayTitle, privacy: .public) (\(item.formattedID, privacy: .public), id=0x\(String(item.id, radix: 16), privacy: .public))")
            if ProcessInfo.processInfo.environment["MACMONY_USB_LOG"] == "1" {
                fputs("USB_ACCESSORY_CONNECTED id=0x\(String(item.id, radix: 16)) vidpid=\(item.formattedID) name=\(item.displayTitle)\n", stderr)
                fflush(stderr)
            }
        }
        cb?(snapshot)
        if let item = connectedItem {
            connectCB?(item)
        }
    }

    public func usbAccessoryDidDisconnect(_ usbAccessory: AAUSBAccessory) {
        let regID = usbAccessory.registryID
        lock.lock()
        let name = itemsByID[regID]?.displayTitle ?? "0x\(String(regID, radix: 16))"
        accessories.removeValue(forKey: regID)
        itemsByID.removeValue(forKey: regID)
        attachedDevices.removeValue(forKey: regID)
        inFlightRegistryIDs.remove(regID)
        let snapshot = sortedItemsLocked()
        let cb = onDevicesChanged
        lock.unlock()
        Self.logger.info("USB accessory disconnected: \(name, privacy: .public) (id=0x\(String(regID, radix: 16), privacy: .public))")
        cb?(snapshot)
    }

    // MARK: - Helpers

    private func upsertAccessoryLocked(_ accessory: AAUSBAccessory) {
        let regID = accessory.registryID
        accessories[regID] = accessory
        let desc = USBAccessoryDescriptor.parse(from: accessory.deviceDescriptorData)
        let names = Self.lookupIORegistryStrings(registryID: regID)
        let item = USBAccessoryItem(
            id: regID,
            vendorID: desc?.vendorID ?? 0,
            productID: desc?.productID ?? 0,
            deviceClass: desc?.deviceClass ?? 0,
            productName: names.product,
            vendorName: names.vendor,
            isAttached: attachedDevices[regID] != nil
        )
        itemsByID[regID] = item
    }

    private func sortedItemsLocked() -> [USBAccessoryItem] {
        itemsByID.values.sorted { lhs, rhs in
            if lhs.displayTitle != rhs.displayTitle {
                return lhs.displayTitle.localizedCaseInsensitiveCompare(rhs.displayTitle) == .orderedAscending
            }
            return lhs.id < rhs.id
        }
    }

    private static func lookupIORegistryStrings(registryID: UInt64) -> (product: String, vendor: String) {
        guard let matching = IORegistryEntryIDMatching(registryID) else {
            return ("", "")
        }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != IO_OBJECT_NULL else {
            return ("", "")
        }
        defer { IOObjectRelease(service) }

        func readString(_ key: String) -> String {
            guard let cf = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
                return ""
            }
            return (cf as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }

        let product = readString("USB Product Name").isEmpty ? readString("kUSBProductString") : readString("USB Product Name")
        let vendor = readString("USB Vendor Name").isEmpty ? readString("kUSBVendorString") : readString("USB Vendor Name")
        return (product, vendor)
    }
}

private final class PassthroughDeviceBox: @unchecked Sendable {
    let device: VZUSBPassthroughDevice
    init(_ device: VZUSBPassthroughDevice) {
        self.device = device
    }
}
