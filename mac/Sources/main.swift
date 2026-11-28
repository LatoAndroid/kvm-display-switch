import Foundation

private let usage = """
kvm-display-switch

  probe [--json] [--show-serial] [usb]
  detect-usb [--timeout <seconds>] [--json]
  setup [--config <path>]
  init <vid> <pid> <attach-input> [detach-input] [--config <path>]
  init --watch <vid>:<pid>[@<locationId>] ... --attach <auto|input>
       [--detach <none|input>] [--display <name>] [--display-auto]
       [--write-count <1-3>] [--force] [--config <path>] [--json]
  logs [--config <path>] [--lines <N>]
  write-plist --label <label> --binary <path> --config <path> --output <path>
  get-input [display-name]
  set-input <input> [display-name]
  validate-config [--config <path>]
  daemon [--config <path>]

Inputs: dp1, dp2, hdmi1, hdmi2, usbc, decimal or 0x hex.
"""

func configPath(_ options: inout CLIOptions) throws -> URL {
    guard let path = try options.option("--config") else { return AppConfig.defaultConfigURL }
    return URL(fileURLWithPath: path)
}

func withDDC<T>(_ body: () throws -> T) throws -> T {
    try ddcQueue.sync {
        let lease = try FileLease("ddc.lock")
        return try withExtendedLifetime(lease, body)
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
    case "detect-usb":
        try detectUSB(args)
    case "setup":
        var options = CLIOptions(args)
        let url = try configPath(&options)
        try options.requireEmpty()
        try setup(at: url)
    case "logs":
        var options = CLIOptions(args)
        let url = try configPath(&options)
        try showLogs(options, configURL: url)
    case "write-plist":
        try writePlist(args)
    case "init":
        var options = CLIOptions(args)
        let url = try configPath(&options)
        try initialize(options, at: url)
    case "validate-config", "daemon":
        var options = CLIOptions(args)
        let url = try configPath(&options)
        try options.requireEmpty()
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
    stderr("Error: \(error.localizedDescription)")
    exit(1)
}
