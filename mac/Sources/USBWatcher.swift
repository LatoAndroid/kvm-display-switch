import Foundation
import IOKit
import IOKit.usb

struct USBDeviceInfo {
    let registryID: UInt64
    let vendorID: Int
    let productID: Int
    let vendorName: String
    let productName: String
    let locationID: UInt64
}

enum SwitchEvent {
    case switchedToSelf(reason: String)
    case switchedAway(reason: String)
}

final class USBWatcher {
    private let config: AppConfig
    private let onEvent: (SwitchEvent) -> Void

    private var notifyPort: IONotificationPortRef?
    private var addedIter: io_iterator_t = 0
    private var removedIter: io_iterator_t = 0

    private var powerNotifyPort: IONotificationPortRef?
    private var powerNotifier: io_object_t = 0
    private var rootPowerPort: io_connect_t = 0

    private var connectedEntryIDs: [UInt64: String] = [:]
    private var lastReportedConnected: Bool = false
    private var isInitialized: Bool = false
    private var isSystemSleeping: Bool = false
    private var suppressDetachUntil: Date = .distantPast

    private var pendingWorkItem: DispatchWorkItem?

    init(config: AppConfig, onEvent: @escaping (SwitchEvent) -> Void) {
        self.config = config
        self.onEvent = onEvent
    }

    deinit {
        stop()
    }

    static func listCurrentUSBDevices() -> [USBDeviceInfo] {
        var devices: [USBDeviceInfo] = []
        guard let matching = IOServiceMatching("IOUSBHostDevice") else {
            return devices
        }

        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) == KERN_SUCCESS else {
            return devices
        }
        defer { IOObjectRelease(iter) }

        while true {
            let svc = IOIteratorNext(iter)
            if svc == 0 { break }
            defer { IOObjectRelease(svc) }

            if let info = readUSBInfo(from: svc) {
                devices.append(info)
            }
        }
        return devices.sorted { $0.locationID < $1.locationID }
    }

    func start() -> Bool {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            logLine("ERROR: Failed to create IONotificationPort")
            return false
        }
        notifyPort = port

        let runLoopSource = IONotificationPortGetRunLoopSource(port).takeUnretainedValue()
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .defaultMode)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        // Register attach notification
        guard let matchAdd = IOServiceMatching("IOUSBHostDevice") else { return false }
        let addKR = IOServiceAddMatchingNotification(
            port,
            kIOMatchedNotification,
            matchAdd,
            { refcon, iterator in
                guard let refcon = refcon else { return }
                let watcher = Unmanaged<USBWatcher>.fromOpaque(refcon).takeUnretainedValue()
                watcher.handleMatched(iterator: iterator)
            },
            selfPtr,
            &addedIter
        )
        guard addKR == KERN_SUCCESS else {
            logLine("ERROR: IOServiceAddMatchingNotification(matched) failed: \(addKR)")
            return false
        }
        // Drain initial devices (records current presence)
        handleMatched(iterator: addedIter)

        // Register detach notification
        guard let matchRemove = IOServiceMatching("IOUSBHostDevice") else { return false }
        let remKR = IOServiceAddMatchingNotification(
            port,
            kIOTerminatedNotification,
            matchRemove,
            { refcon, iterator in
                guard let refcon = refcon else { return }
                let watcher = Unmanaged<USBWatcher>.fromOpaque(refcon).takeUnretainedValue()
                watcher.handleTerminated(iterator: iterator)
            },
            selfPtr,
            &removedIter
        )
        guard remKR == KERN_SUCCESS else {
            logLine("ERROR: IOServiceAddMatchingNotification(terminated) failed: \(remKR)")
            return false
        }
        // Drain initial terminated iterator
        handleTerminated(iterator: removedIter)

        // Register system power sleep/wake notification
        registerPowerNotifications()

        lastReportedConnected = !connectedEntryIDs.isEmpty
        isInitialized = true

        logLine("Watcher started. Currently matched USB devices (\(connectedEntryIDs.count)): \(connectedEntryIDs.values.sorted().joined(separator: ", "))")

        if lastReportedConnected && config.switchOnStartupIfConnected {
            logLine("Watched USB device(s) already connected at startup; scheduling initial switch to self.")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self = self, !self.connectedEntryIDs.isEmpty else { return }
                self.onEvent(.switchedToSelf(reason: "startup-connected"))
            }
        }

        return true
    }

    func stop() {
        pendingWorkItem?.cancel()
        pendingWorkItem = nil

        if addedIter != 0 {
            IOObjectRelease(addedIter)
            addedIter = 0
        }
        if removedIter != 0 {
            IOObjectRelease(removedIter)
            removedIter = 0
        }
        if let port = notifyPort {
            IONotificationPortDestroy(port)
            notifyPort = nil
        }
        if powerNotifier != 0 {
            IODeregisterForSystemPower(&powerNotifier)
            powerNotifier = 0
        }
        if rootPowerPort != 0 {
            IOServiceClose(rootPowerPort)
            rootPowerPort = 0
        }
        if let pPort = powerNotifyPort {
            IONotificationPortDestroy(pPort)
            powerNotifyPort = nil
        }
    }

    private func registerPowerNotifications() {
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        rootPowerPort = IORegisterForSystemPower(
            selfPtr,
            &powerNotifyPort,
            { refcon, _, messageType, messageArgument in
                guard let refcon = refcon else { return }
                let watcher = Unmanaged<USBWatcher>.fromOpaque(refcon).takeUnretainedValue()
                watcher.handlePowerMessage(messageType: messageType, messageArgument: messageArgument)
            },
            &powerNotifier
        )
        if rootPowerPort != 0, let pPort = powerNotifyPort {
            let source = IONotificationPortGetRunLoopSource(pPort).takeUnretainedValue()
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
            logLine("Registered IOKit system sleep/wake guard.")
        } else {
            logLine("WARN: Could not register system power notifications.")
        }
    }

    private func handlePowerMessage(messageType: UInt32, messageArgument: UnsafeMutableRawPointer?) {
        // IOKit power constants (matching IOMessage.h: sys_iokit | sub_iokit_common | code)
        let kSystemWillPowerOff: UInt32 = 0xE0000250
        let kCanSystemSleep: UInt32 = 0xE0000270
        let kSystemWillSleep: UInt32 = 0xE0000280
        let kSystemWillNotSleep: UInt32 = 0xE0000290
        let kSystemHasPoweredOn: UInt32 = 0xE0000300
        let kSystemWillRestart: UInt32 = 0xE0000310
        let kSystemWillPowerOn: UInt32 = 0xE0000320

        switch messageType {
        case kCanSystemSleep:
            if let arg = messageArgument {
                IOAllowPowerChange(rootPowerPort, Int(bitPattern: arg))
            }
        case kSystemWillSleep:
            isSystemSleeping = true
            pendingWorkItem?.cancel()
            logLine("System entering sleep — suppressing USB detach switches.")
            if let arg = messageArgument {
                IOAllowPowerChange(rootPowerPort, Int(bitPattern: arg))
            }
        case kSystemWillNotSleep:
            isSystemSleeping = false
            logLine("System sleep cancelled.")
        case kSystemWillPowerOff, kSystemWillRestart:
            isSystemSleeping = true
            pendingWorkItem?.cancel()
            logLine("System shutting down/restarting — suppressing USB detach switches.")
        case kSystemWillPowerOn:
            suppressDetachUntil = Date().addingTimeInterval(6.0)
            logLine("System waking up — suppressing USB detach switches for 6s.")
        case kSystemHasPoweredOn:
            isSystemSleeping = false
            suppressDetachUntil = Date().addingTimeInterval(6.0)
            logLine("System awake — detach suppression active for 6s.")
        default:
            break
        }
    }

    private func handleMatched(iterator: io_iterator_t) {
        var matchedAny = false
        var lastLabel = ""
        while true {
            let svc = IOIteratorNext(iterator)
            if svc == 0 { break }
            defer { IOObjectRelease(svc) }

            guard let info = USBWatcher.readUSBInfo(from: svc) else { continue }
            if let filter = matchingFilter(for: info) {
                let desc = "\(filter.label) (\(filter.hexID))"
                connectedEntryIDs[info.registryID] = desc
                matchedAny = true
                lastLabel = desc
                if isInitialized {
                    logLine("USB ATTACH: \(desc) [regID=0x\(String(info.registryID, radix: 16)), activeCount=\(connectedEntryIDs.count)]")
                }
            }
        }

        if isInitialized && matchedAny {
            scheduleStateEvaluation(triggerLabel: "attach: \(lastLabel)")
        }
    }

    private func handleTerminated(iterator: io_iterator_t) {
        var matchedAny = false
        var lastLabel = ""
        while true {
            let svc = IOIteratorNext(iterator)
            if svc == 0 { break }
            defer { IOObjectRelease(svc) }

            var regID: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(svc, &regID) == KERN_SUCCESS,
               let removedDesc = connectedEntryIDs.removeValue(forKey: regID) {
                matchedAny = true
                lastLabel = removedDesc
                if isInitialized {
                    logLine("USB DETACH: \(removedDesc) [regID=0x\(String(regID, radix: 16)), activeCount=\(connectedEntryIDs.count)]")
                }
            }
        }

        if isInitialized && matchedAny {
            scheduleStateEvaluation(triggerLabel: "detach: \(lastLabel)")
        }
    }

    private func scheduleStateEvaluation(triggerLabel: String) {
        pendingWorkItem?.cancel()

        let nowConnected = !connectedEntryIDs.isEmpty
        let delayMs = nowConnected ? config.attachDebounceMs : config.detachDebounceMs

        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            let settledConnected = !self.connectedEntryIDs.isEmpty

            if settledConnected == self.lastReportedConnected {
                return
            }
            self.lastReportedConnected = settledConnected

            if settledConnected {
                self.onEvent(.switchedToSelf(reason: triggerLabel))
            } else {
                if self.isSystemSleeping || Date() < self.suppressDetachUntil {
                    logLine("Suppressed switch-away (\(triggerLabel)) due to system sleep/wake guard.")
                    return
                }
                self.onEvent(.switchedAway(reason: triggerLabel))
            }
        }

        pendingWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(max(10, delayMs)), execute: work)
    }

    private func matchingFilter(for info: USBDeviceInfo) -> USBDeviceFilter? {
        config.watchDevices.first { $0.vendorID == info.vendorID && $0.productID == info.productID }
    }

    private static func readUSBInfo(from service: io_service_t) -> USBDeviceInfo? {
        guard let vid = readIntProperty(service, key: "idVendor"),
              let pid = readIntProperty(service, key: "idProduct") else {
            return nil
        }
        var regID: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(service, &regID)

        let vendorName = readStringProperty(service, key: "USB Vendor Name") ?? "Unknown"
        let productName = readStringProperty(service, key: "USB Product Name") ?? "Unknown"
        let locationID = UInt64(readIntProperty(service, key: "locationID") ?? 0)

        return USBDeviceInfo(
            registryID: regID,
            vendorID: vid,
            productID: pid,
            vendorName: vendorName,
            productName: productName,
            locationID: locationID
        )
    }

    private static func readIntProperty(_ entry: io_registry_entry_t, key: String) -> Int? {
        guard let cfVal = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        return cfVal as? Int
    }

    private static func readStringProperty(_ entry: io_registry_entry_t, key: String) -> String? {
        guard let cfVal = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        return cfVal as? String
    }
}
