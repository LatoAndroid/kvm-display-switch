import Foundation

let logDateFormatter: DateFormatter = {
    let df = DateFormatter()
    df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    return df
}()

func logLine(_ message: String) {
    let line = "[\(logDateFormatter.string(from: Date()))] \(message)\n"
    if let data = line.data(using: .utf8) {
        FileHandle.standardOutput.write(data)
    }
}

func printUsage() {
    let text = """
    kvm-display-switch (macOS Apple Silicon DDC/CI + USB Switcher Auto-KVM)

    Usage:
      kvm-display-switch probe                     Inspect external DDC displays, capabilities, VCP 0x60, and USB devices
      kvm-display-switch get-input [displayMatch]  Read current VCP 0x60 input source
      kvm-display-switch set-input <code|name> [displayMatch]
                                                   Set VCP 0x60 input (e.g. hdmi1, dp1, 0x11, 15)
      kvm-display-switch daemon [--config <path>]  Run event-driven USB watcher daemon
    """
    print(text)
}

func runProbe() {
    print("=== External DDC Displays (DCPAVServiceProxy) ===")
    let displays = DDCClient.listExternalDisplays()
    if displays.isEmpty {
        print("No external DCPAVServiceProxy displays found.")
    } else {
        for d in displays {
            let name = d.productName ?? "Unknown"
            let mfg = d.manufacturerID ?? "?"
            let pid = d.productID.map { String(format: "0x%04X", $0) } ?? "?"
            let serial = d.serialNumber.map(String.init) ?? "?"
            let transport = d.transport ?? "?"
            print("[\(d.index)] \(mfg) \(name) (ProductID=\(pid), Serial=\(serial), Transport=\(transport), Location=\(d.location))")

            if let bright = DDCClient.getVCP(display: d, code: DDCClient.vcpBrightness) {
                let hex = bright.rawBytes.map { String(format: "%02X", $0) }.joined(separator: " ")
                print("    VCP 0x10 (Brightness): cur=\(bright.currentValue) max=\(bright.maxValue) rc=\(bright.resultCode) chkOK=\(bright.checksumValid) [\(hex)]")
            } else {
                print("    VCP 0x10 (Brightness): READ FAILED")
            }

            if let input = DDCClient.getVCP(display: d, code: DDCClient.vcpInputSource) {
                let hex = input.rawBytes.map { String(format: "%02X", $0) }.joined(separator: " ")
                print("    VCP 0x60 (Input):      cur=\(formatInputCode(input.currentValue)) max=\(input.maxValue) rc=\(input.resultCode) chkOK=\(input.checksumValid) [\(hex)]")
            } else {
                print("    VCP 0x60 (Input):      READ FAILED")
            }

            if let caps = DDCClient.getCapabilities(display: d) {
                print("    Capabilities:          \(caps)")
            } else {
                print("    Capabilities:          READ FAILED")
            }
        }
    }

    print("\n=== Connected USB Devices (IOUSBHostDevice) ===")
    let usbDevices = USBWatcher.listCurrentUSBDevices()
    for dev in usbDevices {
        let vidHex = String(format: "0x%04X", dev.vendorID)
        let pidHex = String(format: "0x%04X", dev.productID)
        let locHex = String(format: "0x%08llX", dev.locationID)
        print("  VID=\(vidHex) (\(dev.vendorID))  PID=\(pidHex) (\(dev.productID))  loc=\(locHex)  \"\(dev.vendorName)\" / \"\(dev.productName)\"")
    }
}

func runGetInput(match: String?) {
    guard let display = DDCClient.findTargetDisplay(nameMatch: match) else {
        fputs("ERROR: No external display found.\n", stderr)
        exit(1)
    }
    guard let res = DDCClient.getVCP(display: display, code: DDCClient.vcpInputSource) else {
        fputs("ERROR: Failed to read VCP 0x60 from \(display.productName ?? "display").\n", stderr)
        exit(1)
    }
    print("Display: \(display.manufacturerID ?? "") \(display.productName ?? "External")")
    print("Current Input (VCP 0x60): \(formatInputCode(res.currentValue))")
}

func runSetInput(rawCode: String, match: String?) {
    guard let code = parseInputCode(rawCode) else {
        fputs("ERROR: Invalid input code '\(rawCode)'. Use hdmi1, hdmi2, dp1, dp2, usbc, decimal, or 0xHEX.\n", stderr)
        exit(1)
    }
    guard let display = DDCClient.findTargetDisplay(nameMatch: match) else {
        fputs("ERROR: No external display found.\n", stderr)
        exit(1)
    }
    let ok = DDCClient.setVCP(display: display, code: DDCClient.vcpInputSource, value: code, writeCount: 2)
    if ok {
        print("Sent VCP 0x60 = \(formatInputCode(code)) to \(display.manufacturerID ?? "") \(display.productName ?? "External")")
    } else {
        fputs("ERROR: Failed to send VCP 0x60 = \(formatInputCode(code)).\n", stderr)
        exit(2)
    }
}

func runDaemon(configURL: URL) {
    let config: AppConfig
    do {
        config = try AppConfig.load(from: configURL)
    } catch {
        logLine("ERROR: Could not load config at \(configURL.path): \(error)")
        exit(1)
    }

    logLine("Loaded config from \(configURL.path)")
    logLine("Target display match: \(config.displayNameMatch ?? "(first external)"), selfInput=\(formatInputCode(config.selfInput)), otherInput=\(formatInputCode(config.otherInput)), onAttach=\(config.switchOnAttach), onDetach=\(config.switchOnDetach)")

    var lastSwitchTarget: UInt16? = nil
    var lastSwitchTime: Date = .distantPast

    func switchMonitor(to targetInput: UInt16, reason: String) {
        let now = Date()
        if lastSwitchTarget == targetInput && now.timeIntervalSince(lastSwitchTime) * 1000.0 < Double(config.cooldownMs) {
            logLine("Skipping duplicate switch to \(formatInputCode(targetInput)) within cooldown (\(reason)).")
            return
        }

        // Open fresh IOAVService on each switch to survive display sleep/hotplug
        guard let display = DDCClient.findTargetDisplay(nameMatch: config.displayNameMatch) else {
            logLine("WARN: No external DDC display found when handling \(reason).")
            return
        }

        if config.skipIfAlreadyOnTarget,
           let current = DDCClient.getVCP(display: display, code: DDCClient.vcpInputSource, retries: 2),
           current.checksumValid,
           current.resultCode == 0,
           current.currentValue == targetInput {
            logLine("Display \(display.productName ?? "External") is already on \(formatInputCode(targetInput)); skipping redundant write [reason: \(reason)].")
            lastSwitchTarget = targetInput
            lastSwitchTime = Date()
            return
        }

        logLine("Switching \(display.productName ?? "display") -> \(formatInputCode(targetInput)) [reason: \(reason)]")
        let ok = DDCClient.setVCP(
            display: display,
            code: DDCClient.vcpInputSource,
            value: targetInput,
            writeCount: config.writeCount
        )
        if ok {
            lastSwitchTarget = targetInput
            lastSwitchTime = Date()
            logLine("DDC write succeeded for \(formatInputCode(targetInput)).")
        } else {
            logLine("ERROR: DDC write failed for \(formatInputCode(targetInput)).")
        }
    }

    let watcher = USBWatcher(config: config) { event in
        switch event {
        case .switchedToSelf(let reason):
            if config.switchOnAttach {
                switchMonitor(to: config.selfInput, reason: reason)
            } else {
                logLine("USB switched to self (\(reason)), switchOnAttach=false -> ignoring.")
            }
        case .switchedAway(let reason):
            if config.switchOnDetach {
                switchMonitor(to: config.otherInput, reason: reason)
            } else {
                logLine("USB switched away (\(reason)), switchOnDetach=false -> ignoring.")
            }
        }
    }

    guard watcher.start() else {
        logLine("ERROR: Failed to start USB watcher.")
        exit(1)
    }

    // Keep watcher alive across SIGTERM / SIGINT cleanly
    signal(SIGTERM, SIG_IGN)
    signal(SIGINT, SIG_IGN)
    let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    let shutdown: () -> Void = {
        logLine("Received termination signal, stopping watcher.")
        watcher.stop()
        exit(0)
    }
    termSrc.setEventHandler(handler: shutdown)
    intSrc.setEventHandler(handler: shutdown)
    termSrc.resume()
    intSrc.resume()

    withExtendedLifetime((watcher, termSrc, intSrc)) {
        CFRunLoopRun()
    }
}

let args = CommandLine.arguments
if args.count < 2 {
    printUsage()
    exit(0)
}

switch args[1] {
case "probe":
    runProbe()
case "get-input":
    let match = args.count >= 3 ? args[2] : nil
    runGetInput(match: match)
case "set-input":
    guard args.count >= 3 else {
        printUsage()
        exit(1)
    }
    let match = args.count >= 4 ? args[3] : nil
    runSetInput(rawCode: args[2], match: match)
case "daemon":
    var configURL = AppConfig.defaultConfigURL
    if args.count >= 4 && args[2] == "--config" {
        configURL = URL(fileURLWithPath: args[3])
    }
    runDaemon(configURL: configURL)
default:
    printUsage()
    exit(1)
}
