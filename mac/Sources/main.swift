import Foundation

private let usage = """
kvm-display-switch

  probe [--show-serial] [usb]
  init <vid> <pid> <attach-input> [detach-input] [--config <path>]
  get-input [display-name]
  set-input <input> [display-name]
  validate-config [--config <path>]
  daemon [--config <path>]

Inputs: dp1, dp2, hdmi1, hdmi2, usbc, decimal or 0x hex.
"""

func configPath(_ args: inout [String]) throws -> URL {
    guard let index = args.firstIndex(of: "--config") else { return AppConfig.defaultConfigURL }
    guard index + 1 < args.count, !args[index + 1].isEmpty else { throw AppError("--config requires a path") }
    let url = URL(fileURLWithPath: args[index + 1])
    args.removeSubrange(index...index + 1)
    return url
}

func initialize(_ args: [String], at url: URL) throws {
    guard (3...4).contains(args.count), let vid = parseNumber(args[0]), vid > 0,
          let pid = parseNumber(args[1]), pid > 0, let attach = parseInputCode(args[2]) else {
        throw AppError("usage: init <vid> <pid> <attach-input> [detach-input] [--config <path>]")
    }
    var rule: [String: Any] = ["id": "main", "onAttach": ["input": attach]]
    if args.count == 4 {
        guard let detach = parseInputCode(args[3]) else { throw AppError("invalid detach input") }
        rule["onDetach"] = ["input": detach]
    }
    let object: [String: Any] = [
        "version": 1, "watchDevices": [["vendorId": vid, "productId": pid]],
        "monitors": [rule], "logging": ["file": "daemon.log"]
    ]
    var data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    data.append(10)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let temporary = url.deletingLastPathComponent().appendingPathComponent(".config-\(UUID().uuidString).tmp")
    defer { try? FileManager.default.removeItem(at: temporary) }
    try data.write(to: temporary, options: .withoutOverwriting)
    try FileManager.default.linkItem(at: temporary, to: url)
    print("Created \(url.path)")
}

func withDDC<T>(_ body: () throws -> T) throws -> T {
    try ddcQueue.sync {
        let lease = try FileLease("ddc.lock")
        return try withExtendedLifetime(lease, body)
    }
}

func probe(_ args: [String]) throws {
    guard args.allSatisfy({ $0 == "--show-serial" || $0 == "usb" }), Set(args).count == args.count else {
        throw AppError("usage: probe [--show-serial] [usb]")
    }
    if !args.contains("usb") {
        try withDDC {
            let displays = try DDCClient.displays()
            if displays.isEmpty { print("No external DDC displays found.") }
            for (index, display) in displays.enumerated() {
                let meta = display.metadata
                let serial = meta.serialText(show: args.contains("--show-serial"))
                print("[\(index)] \(meta.name ?? "Unknown display") manufacturerId=\(meta.manufacturer ?? "unknown") productId=\(meta.productID.map(String.init) ?? "unknown") serial=\(serial)")
                do { print("  Input: \(formatInputCode(try DDCClient.getVCP(display, code: DDCClient.inputCode)))") }
                catch { print("  Input: \(error.localizedDescription)") }
                do { print("  Capabilities: \(try DDCClient.getCapabilities(display).utf8.count) bytes") }
                catch { print("  Capabilities: \(error.localizedDescription)") }
            }
        }
    }
    let devices = try USBInventory.snapshot()
    if devices.isEmpty { print("No USB devices found.") }
    for device in devices {
        let ids = String(format: "VID=0x%04llX PID=0x%04llX", device.vendorID, device.productID)
        print("\(ids) locationId=\(device.locationID ?? "unknown") \(device.name ?? "")")
    }
}

func run(_ arguments: [String]) throws {
    guard let command = arguments.first else { print(usage); return }
    var args = Array(arguments.dropFirst())
    switch command {
    case "-h", "--help", "help":
        print(usage)
    case "probe":
        try probe(args)
    case "init":
        let url = try configPath(&args)
        try initialize(args, at: url)
    case "validate-config", "daemon":
        let url = try configPath(&args)
        guard args.isEmpty else { throw AppError("unexpected argument '\(args[0])'") }
        if command == "daemon" { try Daemon(configURL: url).run() }
        else { _ = try AppConfig.load(from: url); print("Config is valid.") }
    case "get-input", "set-input":
        let setting = command == "set-input"
        let required = setting ? 1 : 0
        guard (required...required + 1).contains(args.count) else { throw AppError("invalid arguments for \(command)") }
        let input = setting ? parseInputCode(args.removeFirst()) : nil
        if setting && input == nil { throw AppError("invalid input code") }
        let selector = args.first.map { MonitorMatch(nameContains: $0) }
        try withDDC {
            let display = try DDCClient.select(selector)
            if let input {
                try DDCClient.setVCP(display, code: DDCClient.inputCode, value: input)
                print("Sent \(formatInputCode(input))")
            } else {
                print(formatInputCode(try DDCClient.getVCP(display, code: DDCClient.inputCode)))
            }
        }
    default:
        throw AppError("unknown command '\(command)'. Run --help for usage.")
    }
}

do { try run(Array(CommandLine.arguments.dropFirst())) }
catch {
    FileHandle.standardError.write(Data("Error: \(error.localizedDescription)\n".utf8))
    exit(1)
}
