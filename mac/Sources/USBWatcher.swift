import AppKit
import IOKit

struct USBDevice {
    let vendorID: Int64
    let productID: Int64
    let locationID: String?
    let name: String?
    let isHub: Bool?

    var usbIDs: String { String(format: "VID=0x%04llX PID=0x%04llX", vendorID, productID) }

    var displayName: String {
        "\(name ?? "USB device")\(isHub == true ? " [Hub]" : "")"
    }

    func matches(_ filter: USBDeviceFilter) -> Bool {
        vendorID == filter.vendorID && productID == filter.productID &&
            (filter.locationID.map { locationID?.caseInsensitiveCompare($0) == .orderedSame } ?? true)
    }
}

enum USBInventory {
    static func snapshot() throws -> [USBDevice] {
        guard let matching = IOServiceMatching("IOUSBHostDevice") else { throw AppError("cannot match USB devices") }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            throw AppError("cannot enumerate USB devices")
        }
        defer { IOObjectRelease(iterator) }
        var devices: [USBDevice] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let vendor = registryProperty(service, "idVendor") as? NSNumber,
                  let product = registryProperty(service, "idProduct") as? NSNumber else {
                throw AppError("USB identity unavailable during enumeration")
            }
            let location = (registryProperty(service, "locationID") as? NSNumber)
                .map { String(format: "0x%08X", $0.uint32Value) }
            devices.append(USBDevice(vendorID: vendor.int64Value, productID: product.int64Value,
                                     locationID: location, name: registryProperty(service, "USB Product Name") as? String,
                                     isHub: (registryProperty(service, "bDeviceClass") as? NSNumber).map { $0.intValue == 9 }))
        }
        guard IOIteratorIsValid(iterator) != 0 else { throw AppError("USB topology changed during enumeration") }
        return devices
    }
}

final class USBWatcher {
    private var usbPort: IONotificationPortRef?
    private var added: io_iterator_t = 0
    private var removed: io_iterator_t = 0
    private var powerPort: IONotificationPortRef?
    private var powerNotifier: io_object_t = 0
    private var powerConnection: io_connect_t = 0
    private var observers: [NSObjectProtocol] = []
    var changed: () -> Void = {}
    var sleepChanged: (Bool) -> Void = { _ in }
    var sessionChanged: (Bool) -> Void = { _ in }

    func start() throws {
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            throw AppError("cannot create USB notification port")
        }
        usbPort = port
        for event in [kIOMatchedNotification, kIOTerminatedNotification] {
            guard let matching = IOServiceMatching("IOUSBHostDevice") else {
                throw AppError("cannot match USB devices for notifications")
            }
            var iterator: io_iterator_t = 0
            let result = IOServiceAddMatchingNotification(port, event, matching, { pointer, iterator in
                guard let pointer else { return }
                USBWatcher.drain(iterator)
                Unmanaged<USBWatcher>.fromOpaque(pointer).takeUnretainedValue().changed()
            }, context, &iterator)
            guard result == KERN_SUCCESS else { throw AppError("cannot register USB notifications (\(result))") }
            if event == kIOMatchedNotification { added = iterator }
            else { removed = iterator }
        }
        Self.drain(added)
        Self.drain(removed)
        CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .defaultMode)

        powerConnection = IORegisterForSystemPower(context, &powerPort, { pointer, _, message, argument in
            guard let pointer else { return }
            let watcher = Unmanaged<USBWatcher>.fromOpaque(pointer).takeUnretainedValue()
            switch message {
            case KVMCanSystemSleep:
                IOAllowPowerChange(watcher.powerConnection, Int(bitPattern: argument))
            case KVMSystemWillSleep:
                watcher.sleepChanged(true)
                IOAllowPowerChange(watcher.powerConnection, Int(bitPattern: argument))
            case KVMSystemWillNotSleep, KVMSystemHasPoweredOn:
                watcher.sleepChanged(false)
            case KVMSystemWillPowerOn:
                watcher.sleepChanged(true)
            default:
                break
            }
        }, &powerNotifier)
        guard powerConnection != 0, let powerPort else { throw AppError("cannot register sleep and wake notifications") }
        CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(powerPort).takeUnretainedValue(), .defaultMode)

        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) {
            [weak self] _ in self?.sessionChanged(false)
        })
        observers.append(center.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) {
            [weak self] _ in self?.sessionChanged(true)
        })
        sessionChanged(KVMIsConsoleSession())
    }

    private static func drain(_ iterator: io_iterator_t) {
        while case let service = IOIteratorNext(iterator), service != 0 { IOObjectRelease(service) }
    }

    deinit {
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        if powerNotifier != 0 { IODeregisterForSystemPower(&powerNotifier) }
        if let powerPort { IONotificationPortDestroy(powerPort) }
        if powerConnection != 0 { IOServiceClose(powerConnection) }
        if added != 0 { IOObjectRelease(added) }
        if removed != 0 { IOObjectRelease(removed) }
        if let usbPort { IONotificationPortDestroy(usbPort) }
    }
}
