import Darwin
import Foundation

struct CLIOptions {
    private var args: [String?]

    init(_ args: [String]) { self.args = args.map(Optional.some) }

    var remaining: [String] { args.compactMap { $0 } }

    mutating func flag(_ name: String) throws -> Bool {
        guard let index = args.firstIndex(of: name) else { return false }
        args[index] = nil
        guard !args.contains(name) else { throw AppError("use \(name) only once") }
        return true
    }

    mutating func option(_ name: String, repeatable: Bool = false) throws -> String? {
        guard let index = args.firstIndex(of: name) else { return nil }
        guard index + 1 < args.count, let value = args[index + 1], !value.isEmpty, !value.hasPrefix("-") else {
            throw AppError("\(name) requires a value")
        }
        // 保留原始位置，避免已处理的参数把两个不相邻的参数拼成一组。
        args[index] = nil
        args[index + 1] = nil
        guard repeatable || !args.contains(name) else { throw AppError("use \(name) only once") }
        return value
    }

    func requireEmpty() throws {
        if let extra = remaining.first { throw AppError("unexpected argument '\(extra)'") }
    }
}

extension USBDeviceFilter {
    init(watchArgument: String) throws {
        let parts = watchArgument.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        let ids = parts[0].split(separator: ":", omittingEmptySubsequences: false)
        guard ids.count == 2, let vendor = parseNumber(String(ids[0])), vendor > 0,
              let product = parseNumber(String(ids[1])), product > 0,
              parts.count == 1 || !parts[1].isEmpty else {
            throw AppError("--watch expects VID:PID or VID:PID@locationId")
        }
        self.init(vendorID: Int64(vendor), productID: Int64(product),
                  locationID: parts.count == 2 ? String(parts[1]) : nil)
    }

    var watchArgument: String {
        String(format: "0x%04llX:0x%04llX", vendorID, productID) + (locationID.map { "@" + $0 } ?? "")
    }
}

private struct SetupConfig: Encodable {
    struct Action: Encodable { let input: UInt16 }
    struct Rule: Encodable {
        let id = "main"
        let match: MonitorMatch?
        let onAttach: Action
        let onDetach: Action?
        let writeCount: Int?
    }

    let version = 1
    let watchDevices: [USBDeviceFilter]
    let monitors: [Rule]
    let logging = ["file": "daemon.log"]

    init(watchDevices: [USBDeviceFilter], attach: UInt16, detach: UInt16? = nil, match: MonitorMatch? = nil,
         writeCount: Int? = nil) {
        self.watchDevices = watchDevices
        monitors = [Rule(match: match, onAttach: Action(input: attach), onDetach: detach.map(Action.init),
                         writeCount: writeCount)]
    }
}

private struct InitReport: Encodable {
    let configPath: String
    let backupPath: String?
    let config: SetupConfig
}

private func stageConfig(_ data: Data, in directory: URL, mode: mode_t) throws -> URL {
    let temporary = directory.appendingPathComponent(".config-\(UUID().uuidString).tmp")
    let fd = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, mode)
    guard fd >= 0 else { throw AppError("Cannot create a temporary config: \(String(cString: strerror(errno)))") }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    do {
        try file.write(contentsOf: data)
        guard fchmod(fd, mode) == 0 else { throw AppError("Cannot set config permissions: \(String(cString: strerror(errno)))") }
        guard fsync(fd) == 0 else { throw AppError("Cannot sync the config: \(String(cString: strerror(errno)))") }
        try file.close()
        return temporary
    } catch {
        try? FileManager.default.removeItem(at: temporary)
        throw error
    }
}

private func replaceConfigFile(_ temporary: URL, at destination: URL) throws {
    guard rename(temporary.path, destination.path) == 0 else {
        throw AppError("Cannot replace \(destination.path): \(String(cString: strerror(errno)))")
    }
}

private func writeConfig(_ data: Data, to url: URL, force: Bool) throws -> URL? {
    _ = try AppConfig(data: data)
    let manager = FileManager.default
    let directory = url.deletingLastPathComponent()
    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    // 直接锁父目录句柄，不额外创建锁文件，避免与任意目标配置文件名冲突。
    let lease = try FileLease(directory: directory)
    return try withExtendedLifetime(lease) {
        if manager.fileExists(atPath: url.path) {
            guard force else { throw AppError("A config already exists at \(url.path). Use --force to save a backup and replace it.") }
            let backup = URL(fileURLWithPath: url.path + ".bak")
            let original = try FileHandle(forReadingFrom: url)
            defer { try? original.close() }
            var info = stat()
            let mode = fstat(original.fileDescriptor, &info) == 0 ? (info.st_mode & 0o7777) : 0o600
            let saved = try stageConfig(try original.readToEnd() ?? Data(), in: directory, mode: mode)
            defer { try? manager.removeItem(at: saved) }
            let replacement = try stageConfig(data, in: directory, mode: mode)
            defer { try? manager.removeItem(at: replacement) }
            try replaceConfigFile(saved, at: backup)
            try replaceConfigFile(replacement, at: url)
            return backup
        }
        let temporary = try stageConfig(data, in: directory, mode: 0o600)
        defer { try? manager.removeItem(at: temporary) }
        try manager.linkItem(at: temporary, to: url)
        return nil
    }
}

func readSetupInput(_ display: ExternalDisplay) throws -> UInt16 {
    do { return try DDCClient.getVCP(display, code: DDCClient.inputCode) }
    catch {
        throw AppError("Could not read this computer's monitor input. Select this computer on the monitor, enable DDC/CI, and try again. (\(error.localizedDescription))")
    }
}

func initialize(_ options: CLIOptions, at url: URL) throws {
    var config: SetupConfig
    var json = false
    var force = false
    let args = options.remaining
    if let first = args.first, !first.hasPrefix("-") {
        guard (3...4).contains(args.count), let vid = parseNumber(args[0]), vid > 0,
              let pid = parseNumber(args[1]), pid > 0, let attach = parseInputCode(args[2]) else {
            throw AppError("usage: init <vid> <pid> <attach-input> [detach-input] [--config <path>]")
        }
        let detach = args.count == 4 ? parseInputCode(args[3]) : nil
        if args.count == 4 && detach == nil { throw AppError("invalid detach input") }
        config = SetupConfig(watchDevices: [USBDeviceFilter(vendorID: Int64(vid), productID: Int64(pid))], attach: attach, detach: detach)
    } else {
        var options = options
        var watches: [USBDeviceFilter] = []
        while let raw = try options.option("--watch", repeatable: true) {
            watches.append(try USBDeviceFilter(watchArgument: raw))
        }
        guard !watches.isEmpty, let attachArg = try options.option("--attach") else {
            throw AppError("init needs at least one --watch and an --attach value")
        }
        let detachArg = try options.option("--detach")
        let displayName = try options.option("--display")
        let displayAuto = try options.flag("--display-auto")
        let count = try options.option("--write-count")
        json = try options.flag("--json")
        force = try options.flag("--force")
        try options.requireEmpty()
        let detach = detachArg.flatMap(parseInputCode)
        if let detachArg, detachArg.lowercased() != "none" && detach == nil { throw AppError("invalid detach input") }
        let writeCount = count.flatMap { Int($0) }
        if count != nil && !(writeCount.map { (1...3).contains($0) } ?? false) {
            throw AppError("--write-count must be between 1 and 3")
        }
        let attachAuto = attachArg.lowercased() == "auto"
        let manualInput = parseInputCode(attachArg)
        guard attachAuto || manualInput != nil else { throw AppError("invalid attach input") }
        var match = displayName.map { MonitorMatch(nameContains: $0) }
        let attach: UInt16?
        if attachAuto || displayAuto {
            let live = try withDDC {
                let display = try DDCClient.select(match)
                return (display.metadata, try attachAuto ? readSetupInput(display) : manualInput)
            }
            attach = live.1
            if displayAuto { match = MonitorMatch(live.0) }
        } else {
            attach = manualInput
        }
        guard let attach else { throw AppError("invalid attach input") }
        config = SetupConfig(watchDevices: watches, attach: attach, detach: detach, match: match, writeCount: writeCount)
    }
    let backup = try writeConfig(jsonData(config), to: url, force: force)
    if json { try printJSON(InitReport(configPath: url.path, backupPath: backup?.path, config: config)) }
    else {
        print("Created \(url.path)")
        if let backup { print("Backup saved to \(backup.path)") }
    }
}

private func prompt(_ message: String) throws -> String {
    stderr(message)
    guard let line = readLine() else { throw AppError("Setup ended before saving. Open setup again to continue.") }
    return line.trimmingCharacters(in: .whitespacesAndNewlines)
}

private func choose(_ names: [String], message: String) throws -> Int {
    for (index, name) in names.enumerated() { stderr("  \(index + 1). \(name)") }
    while true {
        let reply = try prompt(message)
        if let number = Int(reply), (1...names.count).contains(number) { return number - 1 }
        stderr("Enter a number from 1 to \(names.count).")
    }
}

private func setupUSB() throws -> [USBDeviceFilter] {
    let mode = try prompt("Press Enter to find the USB switcher, or type M to pick a USB device.")
    if mode.lowercased() != "m" {
        let baseline = try USBInventory.snapshot()
        if !baseline.isEmpty, let cycle = captureUSB(baseline, seconds: 30) {
            let result = USBDetection.recommend(baseline: baseline, away: cycle.away, returned: cycle.returned)
            for warning in result.warnings { stderr(warning) }
            if !result.watchDevices.isEmpty {
                stderr("Verified that the USB devices disconnect and reconnect with the switcher.")
                return result.watchDevices
            }
        }
        stderr("No USB device was verified. Switch back to this computer to pick a device.")
        _ = try prompt("Press Enter when you are back on this computer.")
    }
    let baseline = try USBInventory.snapshot()
    let devices = baseline.filter { (1...65535).contains($0.vendorID) && (1...65535).contains($0.productID) }
    guard !devices.isEmpty else { throw AppError("No USB devices found. Connect the switcher to this computer and run setup again.") }
    let index = try choose(devices.map { "\($0.displayName) (\($0.usbIDs), port \($0.locationID ?? "unknown"))" },
                           message: "Choose a USB device plugged into the switcher.")
    let device = devices[index]
    let pair = USBDeviceFilter(vendorID: device.vendorID, productID: device.productID)
    let scoped = USBDeviceFilter(vendorID: device.vendorID, productID: device.productID, locationID: device.locationID)
    let hasTwins = baseline.filter { $0.matches(pair) }.count > 1
    let filter = hasTwins && device.locationID != nil && baseline.filter({ $0.matches(scoped) }).count == 1 ? scoped : pair
    guard let cycle = captureUSB(baseline, seconds: 30, filter: filter),
          USBDetection.replays([filter], baseline: baseline, away: cycle.away, returned: cycle.returned) else {
        throw AppError("That USB device did not pass the switch test. Run setup again and pick a device that moves with the switcher.")
    }
    stderr("Verified that the USB device disconnects and reconnects with the switcher.")
    return [filter]
}

func setup(at url: URL) throws {
    stderr("1. Read this computer's monitor input")
    let displays = try withDDC { try DDCClient.displays().map(\.metadata) }
    guard !displays.isEmpty else {
        throw AppError("No external display found. Connect it, select this computer on the monitor, and run setup again.")
    }
    let matches = MonitorMatch.uniqueSetupMatches(in: displays)
    let ambiguity = "Some monitors report identical or overlapping model details, so v1 rules cannot target just one. Disconnect the other monitor or check whether the monitors can report different names or product IDs, then run setup again."
    guard matches.contains(where: { $0 != nil }) else { throw AppError(ambiguity) }
    let names = zip(displays, matches).map { display, match in
        (display.name ?? "External display") + (match == nil ? " (cannot be selected)" : "")
    }
    let index = displays.count == 1 ? 0 : try choose(names, message: "Which monitor should follow the USB switcher?")
    guard let match = matches[index] else { throw AppError(ambiguity) }
    let reading = try withDDC { DisplayReading(try DDCClient.select(match)) }
    guard let attach = reading.input else {
        throw AppError("Could not read this computer's monitor input. Select this computer on the monitor, enable DDC/CI, and try again. (\(reading.inputError ?? "Unavailable"))")
    }
    print("This computer's input number is \(attach). The number can differ from the label next to the port.")
    reading.printCapabilities()

    stderr("\n2. Find the USB device that follows the switcher")
    let filters = try setupUSB()

    stderr("\n3. Save your setup")
    stderr("Press Enter to skip switching away. Start here if you're setting up both computers and the monitor accepts commands on inactive inputs.")
    stderr("If switching is one-way, enter the other computer's real input number from setup or probe on that computer.")
    var detach: UInt16?
    while true {
        let reply = try prompt("Other computer's input number (Enter to skip):")
        if reply.isEmpty { break }
        if let value = parseNumber(reply) { detach = value; break }
        stderr("Enter the input number shown on the other computer, or press Enter to skip.")
    }
    let config = SetupConfig(watchDevices: filters, attach: attach, detach: detach, match: match)
    let data = try jsonData(config)
    print("Config preview for \(url.path)")
    print(String(decoding: data, as: UTF8.self), terminator: "")
    let exists = FileManager.default.fileExists(atPath: url.path)
    if exists { stderr("Saving will replace your current config and keep a copy at \(url.path).bak.") }
    guard try prompt("Save this setup? [y/N]").lowercased() == "y" else { throw AppError("Setup canceled. Your config was not saved.") }
    let backup = try writeConfig(data, to: url, force: exists)
    print("Saved \(url.path)")
    if let backup { print("Backup saved to \(backup.path)") }
    print("\n=== Second Computer Handoff ===")
    print("This computer's verified input number: \(attach)")
    print("Keep this number for setup on the other computer if switching works in only one direction.")
}
