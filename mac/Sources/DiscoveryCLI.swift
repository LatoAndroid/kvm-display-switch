import Foundation

func stderr(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

func jsonData<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    var data = try encoder.encode(value)
    data.append(10)
    return data
}

func printJSON<T: Encodable>(_ value: T) throws {
    FileHandle.standardOutput.write(try jsonData(value))
}

private struct InputInfo: Encodable {
    let code: UInt16

    func encode(to encoder: Encoder) throws {
        var object = encoder.container(keyedBy: CodingKeys.self)
        try object.encode(code, forKey: .code)
        try object.encode(String(format: "0x%02X", code), forKey: .hex)
        try object.encode(inputLabel(code), forKey: .label)
    }

    private enum CodingKeys: String, CodingKey { case code, hex, label }
}

struct DisplayReading {
    let input: UInt16?
    let inputError: String?
    let capabilities: CapabilitiesResult

    init(_ display: ExternalDisplay) {
        do {
            input = try DDCClient.getVCP(display, code: DDCClient.inputCode)
            inputError = nil
        } catch {
            input = nil
            inputError = error.localizedDescription
        }
        do {
            capabilities = try CapabilitiesResult.parse(DDCClient.getCapabilities(display))
        } catch {
            capabilities = CapabilitiesResult(status: "error", error: error.localizedDescription)
        }
    }

    func printCapabilities() {
        if !capabilities.inputs.isEmpty {
            print("  Supported inputs: \(capabilities.inputs.map(formatInputCode).joined(separator: ", "))")
        } else {
            print("  Supported inputs: \(capabilities.error ?? "Not reported by the monitor")")
        }
    }
}

private struct ProbeDisplay: Encodable {
    let index: Int
    let display: ExternalDisplay
    let reading: DisplayReading
    let showSerial: Bool

    private enum CodingKeys: String, CodingKey {
        case index, name, manufacturerId, productId, serial, uniqueHandle, currentInput, currentInputError
        case capabilitiesStatus, supportedInputs, capabilitiesError
    }

    func encode(to encoder: Encoder) throws {
        let meta = display.metadata
        var object = encoder.container(keyedBy: CodingKeys.self)
        try object.encode(index, forKey: .index)
        try object.encode(meta.name, forKey: .name)
        try object.encode(meta.manufacturer, forKey: .manufacturerId)
        try object.encode(meta.productID, forKey: .productId)
        try object.encode(meta.serial.map { showSerial ? String($0) : "****" }, forKey: .serial)
        try object.encode(display.service != nil, forKey: .uniqueHandle)
        try object.encode(reading.input.map(InputInfo.init), forKey: .currentInput)
        try object.encode(reading.inputError, forKey: .currentInputError)
        try object.encode(reading.capabilities.status, forKey: .capabilitiesStatus)
        try object.encode(reading.capabilities.inputs.map(InputInfo.init), forKey: .supportedInputs)
        try object.encode(reading.capabilities.error, forKey: .capabilitiesError)
    }
}

private struct ProbeUSB: Encodable {
    let device: USBDevice

    private enum CodingKeys: String, CodingKey { case vendorId, vendorIdHex, productId, productIdHex, name, isHub, locationId }

    func encode(to encoder: Encoder) throws {
        var object = encoder.container(keyedBy: CodingKeys.self)
        try object.encode(device.vendorID, forKey: .vendorId)
        try object.encode(String(format: "0x%04llX", device.vendorID), forKey: .vendorIdHex)
        try object.encode(device.productID, forKey: .productId)
        try object.encode(String(format: "0x%04llX", device.productID), forKey: .productIdHex)
        try object.encode(device.name, forKey: .name)
        try object.encode(device.isHub, forKey: .isHub)
        try object.encode(device.locationID, forKey: .locationId)
    }
}

private struct ProbeReport: Encodable {
    let platform = "macos"
    let configPath: String
    let displays: [ProbeDisplay]
    let usbDevices: [ProbeUSB]
}

func probe(_ args: [String]) throws {
    guard args.allSatisfy({ ["--json", "--show-serial", "usb"].contains($0) }), Set(args).count == args.count else {
        throw AppError("usage: probe [--json] [--show-serial] [usb]")
    }
    let showSerial = args.contains("--show-serial")
    let displays: [ProbeDisplay] = args.contains("usb") ? [] : try withDDC {
        try DDCClient.displays().enumerated().map {
            ProbeDisplay(index: $0.offset, display: $0.element, reading: DisplayReading($0.element), showSerial: showSerial)
        }
    }
    let devices = try USBInventory.snapshot()
    if args.contains("--json") {
        try printJSON(ProbeReport(configPath: AppConfig.defaultConfigURL.path, displays: displays, usbDevices: devices.map(ProbeUSB.init)))
        return
    }
    if displays.isEmpty && !args.contains("usb") { print("No external DDC displays found.") }
    for item in displays {
        let meta = item.display.metadata
        print("[\(item.index)] \(meta.name ?? "Unknown display") manufacturerId=\(meta.manufacturer ?? "unknown") productId=\(meta.productID.map(String.init) ?? "unknown") serial=\(meta.serialText(show: showSerial))")
        print("  Input: \(item.reading.input.map(formatInputCode) ?? item.reading.inputError ?? "Unavailable")")
        item.reading.printCapabilities()
    }
    if devices.isEmpty { print("No USB devices found.") }
    for device in devices {
        print("\(device.usbIDs) locationId=\(device.locationID ?? "unknown") \(device.displayName)")
    }
}

func captureUSB(_ baseline: [USBDevice], seconds: Int, filter: USBDeviceFilter? = nil)
    -> (away: [USBDevice], returned: [USBDevice])? {
    stderr("Press the USB switcher to switch away. Wait 2 seconds, then switch back.")
    return USBDetection.capture(baseline: baseline, seconds: seconds, filter: filter)
}

func detectUSB(_ args: [String]) throws {
    var args = CLIOptions(args)
    let json = try args.flag("--json")
    let timeout = try args.option("--timeout") ?? "30"
    try args.requireEmpty()
    guard let seconds = Int(timeout), (5...120).contains(seconds) else {
        throw AppError("--timeout must be between 5 and 120 seconds")
    }

    let baseline = try USBInventory.snapshot()
    let result: USBDetectionResult
    if baseline.isEmpty {
        result = USBDetectionResult(watchDevices: [], warnings: ["No USB devices found. Connect the switcher to this computer and try again."])
    } else if let cycle = captureUSB(baseline, seconds: seconds) {
        result = USBDetection.recommend(baseline: baseline, away: cycle.away, returned: cycle.returned)
    } else {
        result = USBDetectionResult(watchDevices: [], warnings: ["No complete USB switch cycle detected. Switch to this computer and try again."])
    }
    if json { try printJSON(result) }
    else {
        for warning in result.warnings { print(warning) }
        if result.watchDevices.isEmpty { print("No USB devices could be verified.") }
        for filter in result.watchDevices {
            print(filter.watchArgument)
        }
    }
}
