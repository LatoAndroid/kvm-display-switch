import Foundation

private struct CapabilitiesCase: Decodable {
    let name: String
    let text: String
    let status: String
    let inputs: [UInt16]
}

private struct USBCase: Decodable {
    struct Device: Decodable {
        let vendorId, productId: Int64
        let locationId: String?
        let isHub: Bool?

        var device: USBDevice {
            USBDevice(vendorID: vendorId, productID: productId, locationID: locationId, name: nil, isHub: isHub)
        }

        var filter: USBDeviceFilter {
            USBDeviceFilter(vendorID: vendorId, productID: productId, locationID: locationId)
        }
    }

    let name: String
    let baseline, away, returned, watchDevices: [Device]
    let warns: Bool
}

func discoveryTests(fixtures: URL) throws {
    let decoder = JSONDecoder()
    let capabilities = try decoder.decode([CapabilitiesCase].self, from: Data(contentsOf: fixtures.appendingPathComponent("capabilities-cases.json")))
    for item in capabilities {
        test("capabilities / \(item.name)") {
            let result = CapabilitiesResult.parse(item.text)
            try check(result.status == item.status && result.inputs == item.inputs, "unexpected capabilities parse")
            try check((result.error != nil) == (item.status == "malformed"), "unexpected parse error")
        }
    }
    let usbCases = try decoder.decode([USBCase].self, from: Data(contentsOf: fixtures.appendingPathComponent("usb-diff-cases.json")))
    for item in usbCases {
        test("USB diff / \(item.name)") {
            let baseline = item.baseline.map(\.device)
            let away = item.away.map(\.device)
            let returned = item.returned.map(\.device)
            let result = USBDetection.recommend(baseline: baseline, away: away, returned: returned)
            try check(result.watchDevices == item.watchDevices.map(\.filter), "unexpected watches")
            try check(!result.warnings.isEmpty == item.warns, "unexpected warnings")
            try check(USBDetection.replays(result.watchDevices, baseline: baseline, away: away, returned: returned) ==
                      !result.watchDevices.isEmpty, "unexpected OR replay")
        }
    }

    let moved = USBDevice(vendorID: 1, productID: 1, locationID: "0x01", name: nil, isHub: false)
    let fixed = USBDevice(vendorID: 1, productID: 2, locationID: "0x02", name: nil, isHub: false)
    let baseline = [moved, fixed]
    test("USB capture requires stable away and returned samples") {
        let samples: [[USBDevice]?] = [[fixed], baseline, [fixed], nil, [fixed], baseline, [fixed], baseline, baseline]
        var scans = 0
        var clock = 0.0
        let result = USBDetection.capture(baseline: baseline, seconds: 5, snapshot: {
            defer { scans += 1 }
            guard scans < samples.count, let sample = samples[scans] else { throw AppError("transient scan failure") }
            return sample
        }, now: { clock }, pause: { clock += 0.25 })
        try check(scans == samples.count && result?.away.map(\.productID) == [2], "accepted an unstable switch cycle")
        try check(result?.returned.map(\.productID) == [1, 2], "missing returned devices")
    }
    test("USB capture never treats scan errors as disconnects") {
        var scans = 0
        var clock = 0.0
        let result = USBDetection.capture(baseline: baseline, seconds: 5, snapshot: {
            defer { scans += 1 }
            if scans < 3 { throw AppError("transient scan failure") }
            return baseline
        }, now: { clock }, pause: { clock += 0.25 })
        try check(result == nil, "failed scans triggered a switch cycle")
    }
}

func setupMonitorTests() {
    let first = DisplayMetadata(name: "Fixture", manufacturer: "ABC", productID: 101, serial: 1)
    let twin = DisplayMetadata(name: "Fixture", manufacturer: "ABC", productID: 101, serial: 2)
    let other = DisplayMetadata(name: "Fixture", manufacturer: "ABC", productID: 102)
    test("setup excludes identical monitors even when serials differ") {
        let indistinguishable = MonitorMatch.uniqueSetupMatches(in: [first, twin])
        try check(indistinguishable.allSatisfy { $0 == nil }, "serials must not distinguish v1 selectors")
        let mixed = MonitorMatch.uniqueSetupMatches(in: [first, twin, other])
        try check(mixed[0] == nil && mixed[1] == nil && mixed[2]?.productID == 102, "setup did not keep the uniquely matched monitor")
    }
    test("setup applies the actual case-insensitive substring matcher") {
        let longer = DisplayMetadata(name: "fixture Plus", manufacturer: "abc", productID: 101)
        let matches = MonitorMatch.uniqueSetupMatches(in: [first, longer])
        try check(matches[0] == nil && matches[1]?.nameContains == "fixture Plus", "substring overlap went unchecked")
    }
}

private struct CLIExecution {
    let status: Int32
    let output: Data
    let error: Data

    func json() throws -> [String: Any] {
        try check(status == 0 && error.isEmpty, "CLI failed or wrote diagnostics")
        guard let value = try JSONSerialization.jsonObject(with: output) as? [String: Any] else {
            throw AppError("CLI did not emit a JSON object")
        }
        return value
    }
}

private struct CLITest {
    let binary: URL
    let directory: URL

    func run(_ args: [String]) throws -> CLIExecution {
        let out = directory.appendingPathComponent("stdout")
        let err = directory.appendingPathComponent("stderr")
        try Data().write(to: out)
        try Data().write(to: err)
        let output = try FileHandle(forWritingTo: out)
        let error = try FileHandle(forWritingTo: err)
        defer { try? output.close(); try? error.close() }
        let process = Process()
        process.executableURL = binary
        process.arguments = args
        process.currentDirectoryURL = directory
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = error
        try process.run()
        process.waitUntilExit()
        return CLIExecution(status: process.terminationStatus, output: try Data(contentsOf: out), error: try Data(contentsOf: err))
    }
}

func setupCLITests(binary: URL) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("kvm-setup-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let cli = CLITest(binary: binary, directory: directory)

    let configPath = directory.appendingPathComponent("rejected/config.json").path
    let plistPath = directory.appendingPathComponent("rejected/launcher.plist").path
    let initArgs = ["init", "--watch", "1234:1", "--attach", "18", "--config", configPath]
    let valueOptions = [
        (["init", "--watch", "1234:1", "--attach", "18"], "--config"),
        (["validate-config"], "--config"),
        (["init", "--attach", "18", "--config", configPath], "--watch"),
        (["init", "--watch", "1234:1", "--config", configPath], "--attach"),
        (initArgs, "--detach"), (initArgs, "--display"), (initArgs, "--write-count"),
        (["detect-usb"], "--timeout"), (["logs", "--config", configPath], "--lines"),
        (["write-plist", "--binary", "binary", "--config", configPath, "--output", plistPath], "--label"),
        (["write-plist", "--label", "fixture", "--config", configPath, "--output", plistPath], "--binary"),
        (["write-plist", "--label", "fixture", "--binary", "binary", "--output", plistPath], "--config"),
        (["write-plist", "--label", "fixture", "--binary", "binary", "--config", configPath], "--output")
    ]
    for (args, option) in valueOptions {
        test("CLI \(args[0]) rejects missing, empty and flag-like \(option) values") {
            for value in [[], [""], ["--json"], ["--force"], ["-h"]] {
                let result = try cli.run(args + [option] + value)
                let error = String(decoding: result.error, as: UTF8.self)
                try check(result.status != 0 && result.output.isEmpty && error.contains("\(option) requires a value"),
                          "accepted \(value) or misdiagnosed \(option): \(error)")
            }
            try check(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() == ["stderr", "stdout"],
                      "invalid arguments created files")
        }
    }
    test("CLI init checks option adjacency before extracting other options") {
        let result = try cli.run(["init", "--watch", "1234:1", "--attach", "18",
                                  "--display", "--config", configPath, "Fixture display"])
        try check(result.status != 0 && String(decoding: result.error, as: UTF8.self).contains("--display requires a value"),
                  "--display consumed a value after --config was removed")
        try check(!FileManager.default.fileExists(atPath: configPath), "invalid arguments created a config")
    }

    test("CLI probe USB-only JSON uses a single object") {
        let value = try cli.run(["probe", "--json", "usb"]).json()
        try check(value["platform"] as? String == "macos" && value["configPath"] is String, "missing probe metadata")
        try check((value["displays"] as? [Any])?.isEmpty == true, "USB-only probe read displays")
        guard let devices = value["usbDevices"] as? [[String: Any]] else { throw AppError("missing USB array") }
        let keys: Set<String> = ["vendorId", "vendorIdHex", "productId", "productIdHex", "name", "isHub", "locationId"]
        try check(devices.allSatisfy { Set($0.keys) == keys }, "USB fields missing from probe")
    }
    test("CLI USB detection validates timeout") {
        let result = try cli.run(["detect-usb", "--json", "--timeout", "4"])
        try check(result.status != 0 && result.output.isEmpty, "invalid timeout was accepted")
    }

    test("CLI init flags and backup preserve strict validation") {
        let config = directory.appendingPathComponent("flag config.json")
        let backup = URL(fileURLWithPath: config.path + ".bak")
        let args = ["init", "--watch", "0x1234:0x0001@0x01", "--watch", "4660:2",
                    "--display", "Fixture display", "--write-count", "3", "--json", "--config", config.path]
        let result = try cli.run(args + ["--attach", "18", "--detach", "none"]).json()
        try check(result["configPath"] as? String == config.path, "wrong config path")
        let saved = try AppConfig.load(from: config)
        try check(saved.watchDevices.count == 2 && saved.watchDevices[0].locationID == "0x01", "watches were lost")
        try check(saved.monitors[0].match?.nameContains == "Fixture display", "display selector was lost")
        try check(saved.monitors[0].onAttach?.input == 18 && saved.monitors[0].onDetach == nil && saved.monitors[0].writeCount == 3,
                  "wrong input action or write count")
        let original = try Data(contentsOf: config)
        for extra in [["--attach", "15"], ["--attach", "65536", "--force"]] {
            let rejected = try cli.run(args + extra)
            try check(rejected.status != 0 && rejected.output.isEmpty, "init accepted an invalid replacement")
            try check(try Data(contentsOf: config) == original, "failed init changed config")
            try check(!FileManager.default.fileExists(atPath: backup.path), "failed init wrote a backup")
        }

        let replaced = try cli.run(args + ["--attach", "15", "--detach", "18", "--force"]).json()
        try check(replaced["backupPath"] as? String == backup.path, "missing backup path")
        try check(try Data(contentsOf: backup) == original, "backup differs from original")
        let newConfig = try AppConfig.load(from: config)
        try check(newConfig.monitors[0].onAttach?.input == 15 && newConfig.monitors[0].onDetach?.input == 18, "replacement not active")
    }

    test("CLI positional init remains compatible") {
        let path = directory.appendingPathComponent("positional.json").path
        try check(try cli.run(["init", "0x1234", "2", "dp1", "hdmi2", "--config", path]).status == 0, "positional init failed")
        let saved = try AppConfig.load(from: URL(fileURLWithPath: path))
        try check(saved.monitors[0].onAttach?.input == 15 && saved.monitors[0].onDetach?.input == 18, "positional actions changed")
    }

    test("CLI forced init preserves config and backup POSIX modes") {
        let config = directory.appendingPathComponent("private config.json")
        let backup = URL(fileURLWithPath: config.path + ".bak")
        let args = ["init", "--watch", "1234:1", "--config", config.path, "--json"]
        _ = try cli.run(args + ["--attach", "18"]).json()
        let manager = FileManager.default
        for mode in [0o600, 0o640] {
            try manager.setAttributes([.posixPermissions: mode], ofItemAtPath: config.path)
            let original = try Data(contentsOf: config)
            _ = try cli.run(args + ["--attach", "15", "--force"]).json()
            try check(try Data(contentsOf: backup) == original, "backup differs from original")
            for url in [backup, config] {
                let actual = try manager.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
                try check(actual?.intValue == mode, "wrong mode for \(url.lastPathComponent): \(String(describing: actual))")
            }
        }
    }

    test("CLI init handles config named .config-write.lock without lock-file aliasing") {
        let subdir = directory.appendingPathComponent("lock-name")
        let config = subdir.appendingPathComponent(".config-write.lock")
        let backup = URL(fileURLWithPath: config.path + ".bak")
        let manager = FileManager.default
        let args = ["init", "--watch", "1234:1", "--config", config.path, "--json"]
        _ = try cli.run(args + ["--attach", "18"]).json()
        try check(try manager.contentsOfDirectory(atPath: subdir.path).sorted() == [".config-write.lock"],
                  "config write created stray files")
        let original = try Data(contentsOf: config)
        let rejected = try cli.run(args + ["--attach", "15"])
        try check(rejected.status != 0 && rejected.output.isEmpty, "existing .config-write.lock was overwritten without --force")
        try check(try Data(contentsOf: config) == original, "rejected init modified .config-write.lock")
        let replaced = try cli.run(args + ["--attach", "15", "--force"]).json()
        try check(replaced["backupPath"] as? String == backup.path, "missing backup path")
        try check(try Data(contentsOf: backup) == original, "backup differs from original")
        try check(try AppConfig.load(from: config).monitors[0].onAttach?.input == 15, "replacement not active")
        try check(try manager.contentsOfDirectory(atPath: subdir.path).sorted() == [".config-write.lock", ".config-write.lock.bak"],
                  "forced config write left stray files")
        let lease = try FileLease(directory: subdir)
        try withExtendedLifetime(lease) {
            var blocked = false
            do { _ = try FileLease(directory: subdir, nonBlocking: true) }
            catch { blocked = true }
            try check(blocked, "directory lease did not exclude a concurrent lock")
        }
    }

    test("CLI write-plist encodes paths and replaces an existing plist") {
        let path = directory.appendingPathComponent("launch & agent.plist")
        let binary = directory.appendingPathComponent("binary & file").path
        let config = directory.appendingPathComponent("config & file.json").path
        let args = ["write-plist", "--binary", binary, "--config", config, "--output", path.path, "--label"]
        for label in ["test.launcher", "test.replacement"] {
            try check(try cli.run(args + [label]).status == 0, "write-plist failed")
            let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: path), format: nil) as? [String: Any]
            try check(plist?["Label"] as? String == label && plist?["RunAtLoad"] as? Bool == true, "launch settings differ")
            try check(plist?["LimitLoadToSessionType"] as? String == "Aqua", "wrong session type")
            try check(plist?["ProgramArguments"] as? [String] == [binary, "daemon", "--config", config], "wrong launch arguments")
        }
    }

    test("CLI logs tails UTF-8 and preserves a final line without a newline") {
        let config = directory.appendingPathComponent("logs.json").path
        try check(try cli.run(["init", "0x1234", "2", "15", "--config", config]).status == 0, "logs test init failed")
        let log = directory.appendingPathComponent("daemon.log")
        let longLine = String(repeating: "测", count: 3000)
        try Data(("first\n" + longLine + "\nlast").utf8).write(to: log)
        let tail = try cli.run(["logs", "--lines", "2", "--config", config])
        try check(tail.status == 0 && tail.output == Data((longLine + "\nlast").utf8), "unexpected log tail")
        try Data("first\nlast\n".utf8).write(to: log)
        let last = try cli.run(["logs", "--config", config, "--lines", "1"])
        try check(last.status == 0 && last.output == Data("last\n".utf8), "lost trailing newline")
    }
}
