import Foundation

struct FixtureTiming: Decodable {
    let switchOnStartupIfConnected: Bool
    let attachDebounceMs, detachDebounceMs, cooldownMs, wakeGraceMs: Int64
    var timing: Timing {
        Timing(switchOnStartupIfConnected: switchOnStartupIfConnected, attachDebounceMs: attachDebounceMs,
               detachDebounceMs: detachDebounceMs, cooldownMs: cooldownMs, wakeGraceMs: wakeGraceMs)
    }
}

struct FixtureCase: Decodable {
    let name: String
    let timing: FixtureTiming
    let events: [Event]

    struct Event: Decodable {
        let at: Int64
        let event: String
        let count: Int?
        let value, success: Bool?
        let expect: Expectation
    }

    struct Expectation: Decodable {
        let stable, pending, dispatch, result: Bool?
    }
}

struct ConfigSyntaxCase: Decodable {
    let name, json: String
    let valid: Bool
}

func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    guard try condition() else { throw AppError(message) }
}

func expectFailure(_ message: String, _ work: () throws -> Void) throws {
    do { try work() }
    catch { return }
    throw AppError(message)
}

let fixtures = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
var passed = 0
var failures = 0

func test(_ name: String, _ execute: () throws -> Void) {
    do {
        try execute()
        passed += 1
        print("PASS \(name)")
    } catch {
        failures += 1
        print("FAIL \(name): \(error.localizedDescription)")
    }
}

do {
    try discoveryTests(fixtures: fixtures)
    setupMonitorTests()
    try setupCLITests(binary: URL(fileURLWithPath: CommandLine.arguments[2]))
    let configs = try FileManager.default.contentsOfDirectory(at: fixtures.appendingPathComponent("configs"),
                                                             includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    try check(!configs.isEmpty, "no config fixtures")
    for file in configs {
        test("config / \(file.lastPathComponent)") {
            if file.lastPathComponent.hasPrefix("valid-") {
                let config = try AppConfig.load(from: file)
                if file.lastPathComponent == "valid-minimal.json" {
                    try check(config.monitors[0].vcpCode == 96, "default VCP code")
                    try check(config.monitors[0].skipIfAlreadyOnTarget, "default skip policy")
                    try check(config.monitors[0].allowBlindWriteWhenReadFails, "default blind write policy")
                    try check(config.monitors[0].writeCount == 1, "default write count")
                    try check(config.timing.wakeGraceMs == 6000, "default wake grace")
                }
            } else {
                try expectFailure("invalid config unexpectedly loaded") { _ = try AppConfig.load(from: file) }
            }
        }
    }
    let syntaxCases = try JSONDecoder().decode([ConfigSyntaxCase].self, from: Data(contentsOf:
        fixtures.appendingPathComponent("config-syntax-cases.json")))
    for item in syntaxCases {
        test("config syntax / \(item.name)") {
            let bytes = Data(item.json.utf8)
            if item.valid { _ = try AppConfig(data: bytes) }
            else { try expectFailure("invalid config text unexpectedly loaded") { _ = try AppConfig(data: bytes) } }
        }
    }
    let cases = try JSONDecoder().decode([FixtureCase].self, from: Data(contentsOf:
        fixtures.appendingPathComponent("state-machine-cases.json")))
    try check(!cases.isEmpty, "no state machine fixtures")
    for item in cases {
        test("state / \(item.name)") {
            var state = SwitchStateMachine(timing: item.timing.timing)
            var lastDispatch: SwitchIntent?
            for step in item.events {
                var dispatch: SwitchIntent?
                switch step.event {
                case "snapshot": state.snapshot(step.count, now: step.at)
                case "usbChanged": state.usbChanged()
                case "start":
                    try check(state.execution.begin(lastDispatch!.generation) == (step.value ?? true),
                              "unexpected execution start")
                case "power": state.setGuard(sleeping: step.value!, now: step.at)
                case "session": state.setGuard(sessionActive: step.value!, now: step.at)
                case "tick":
                    dispatch = state.advance(now: step.at)
                    if let dispatch { lastDispatch = dispatch }
                case "complete":
                    state.complete(ExecutionResult(generation: lastDispatch!.generation, success: step.success!), now: step.at)
                default: throw AppError("unknown fixture event \(step.event)")
                }
                let context = "at \(step.at) ms after \(step.event)"
                try check(state.stablePresence == step.expect.stable, "\(context): stable presence")
                try check(state.pendingIntent?.present == step.expect.pending, "\(context): pending intent")
                try check(dispatch?.present == step.expect.dispatch, "\(context): dispatched intent")
                try check(state.executionResult?.success == step.expect.result, "\(context): execution result")
            }
        }
    }

    test("USB reconnect expires a detach between the DDC lock checks") {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var lease: FileLease? = try FileLease("ddc.lock", directory: directory)
        defer { withExtendedLifetime(lease) {} }
        var state = SwitchStateMachine(timing: Timing(switchOnStartupIfConnected: false, detachDebounceMs: 0))
        state.snapshot(1, now: 0)
        state.snapshot(0, now: 1)
        guard let detach = state.advance(now: 1) else { throw AppError("missing detach") }
        let gate = state.execution
        let beforeLock = DispatchSemaphore(value: 0)
        let proceed = DispatchSemaphore(value: 0)
        let rejected = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { finished.signal() }
            do {
                _ = try FileLease("ddc.lock", current: {
                    guard gate.isCurrent(detach.generation) else { return false }
                    beforeLock.signal()
                    _ = proceed.wait(timeout: .now() + .seconds(2))
                    return true
                }, directory: directory)
            } catch let error as AppError where error.errorDescription == "switch intent expired" {
                rejected.signal()
            } catch {}
        }
        let checked = beforeLock.wait(timeout: .now() + .seconds(2))
        state.usbChanged()
        lease = nil
        proceed.signal()
        try check(checked == .success, "worker did not reach the lock")
        try check(finished.wait(timeout: .now() + .seconds(2)) == .success, "worker did not finish")
        try check(rejected.wait(timeout: .now()) == .success, "expired worker got past the DDC lock")
        try check(!gate.begin(detach.generation), "expired worker began an effect")
    }

    test("Apple Silicon external framebuffer binds to its unique sibling pipeline") {
        try check(DisplayPipeline.key(controller: "dcpext0", endpoints: ["dispext0:dcpav-service-epic:0"]) == "dispext0",
                  "endpoint pipeline key")
        try check(DisplayPipeline.key(controller: "dcpext12", endpoints: ["endpoint", "dispext12:epic:1"]) == "dispext12",
                  "EPICName pipeline key")
        try check(DisplayPipeline.key(controller: "dcpext2", endpoints: []) == "dispext2", "controller pipeline key")
        try check(DisplayPipeline.key(controller: "dcpext0", endpoints: ["dispext1:epic:0"]) == nil, "conflicting pipeline accepted")
        try check(DisplayPipeline.key(controller: "dcp0", endpoints: ["dispext0:epic:0"]) == nil, "unrelated controller accepted")
        let siblings: [String?] = ["dispext10", "dcpext0", "dispext0", "dispext1"]
        try check(DisplayPipeline.siblingIndex(for: "dispext0", among: siblings, parent: "arm-io") == 2, "incorrect sibling")
        try check(DisplayPipeline.siblingIndex(for: "dispext0", among: siblings, parent: "io-driver", grandparent: "arm-io") == 2,
                  "sibling behind the arm-io driver not found")
        try check(DisplayPipeline.siblingIndex(for: "dispext0", among: siblings, parent: "io-driver", grandparent: "other") == nil,
                  "unrelated sibling group accepted")
        try check(DisplayPipeline.siblingIndex(for: "dispext0", among: ["dispext1", nil], parent: "arm-io") == nil,
                  "unrelated sibling accepted")
        try check(DisplayPipeline.siblingIndex(for: "dispext0", among: ["dispext0", "dispext0"], parent: "arm-io") == nil,
                  "duplicate siblings accepted")
    }

    test("monitor serial display is opt-in") {
        let display = DisplayMetadata(serial: 424242)
        try check(display.serialText(show: false) == "****", "default probe leaked the serial")
        try check(display.serialText(show: true) == "424242", "explicit serial missing")
        try check(DisplayMetadata().serialText(show: true) == "unknown", "missing serial displayed a value")
    }

    test("input codes") {
        for (input, code): (String, UInt16) in [("dp1", 15), (" DP2 ", 16), ("hdmi1", 17), ("HDMI2", 18),
                                                ("usbc", 27), ("65535", 65535), ("0xBEEF", 48879)] {
            try check(parseInputCode(input) == code, "failed to parse \(input)")
        }
        for input in ["-1", "65536", "0x", "1.0", "+1"] {
            try check(parseInputCode(input) == nil, "accepted \(input)")
        }
    }
    test("DDC VCP checksum, length, source, opcode, code and result") {
        let body: [UInt8] = [0x6E, 0x88, 0x02, 0x00, 0x60, 0x00, 0x00, 0x1B, 0x00, 0x11]
        func packet(_ bytes: [UInt8]) -> [UInt8] { bytes + [bytes.reduce(0x50, ^)] }
        try check(DDCClient.parseVCP(packet(body), code: 0x60) == 17, "valid packet rejected")
        try check(DDCClient.parseVCP(body + [0], code: 0x60) == nil, "bad checksum accepted")
        for index in [0, 1, 2, 4] {
            var wrong = body
            wrong[index] ^= 1
            try check(DDCClient.parseVCP(packet(wrong), code: 0x60) == nil, "invalid byte \(index) accepted")
        }
        var rejected = body
        rejected[3] = 1
        try expectFailure("nonzero result accepted") { _ = try DDCClient.parseVCP(packet(rejected), code: 0x60) }
    }
    test("DDC capabilities end checksum, exact byte limit and mid-stream failure") {
        let end: [UInt8] = [0x6E, 0x83, 0xE3, 0, 4]
        try check(DDCClient.parseCapabilities(end + [end.reduce(0x50, ^)], offset: 4) == [], "valid end rejected")
        try check(DDCClient.parseCapabilities(end + [0], offset: 4) == nil, "bad end checksum accepted")
        let chunk: [UInt8] = [0x6E, 0x85, 0xE3, 0, 0, 65, 66]
        try check(DDCClient.parseCapabilities(chunk + [chunk.reduce(0x50, ^)], offset: 0) == [65, 66], "chunk rejected")
        try check(DDCClient.parseCapabilities(chunk + [chunk.reduce(0x50, ^)], offset: 2) == nil, "wrong chunk offset accepted")
        try check(DDCClient.readCapabilities(maxBytes: 2) { $0 == 0 ? [65, 66] : [] } == "AB", "exact byte limit rejected")
        try expectFailure("oversize string accepted") { _ = try DDCClient.readCapabilities(maxBytes: 1) { _ in [65, 66] } }
        try expectFailure("truncated string returned") {
            _ = try DDCClient.readCapabilities(maxBytes: 2) { offset in
                if offset == 0 { return [65] }
                throw AppError("mid-stream communication failure")
            }
        }
    }
    test("command argv and timeout with continuous output") {
        let argv = try CommandConfig(ConfigObject(["executable": "/bin/test", "args": ["a ; *", "=", "a ; *"]], path: "$"))
        try CommandRunner.run(argv, current: { true })
        let yes = try CommandConfig(ConfigObject(["executable": "/usr/bin/yes", "timeoutMs": 60], path: "$"))
        let start = monotonicMs()
        do {
            try CommandRunner.run(yes, current: { true })
            throw AppError("timeout not enforced")
        } catch {
            try check(error.localizedDescription.contains("timed out"), "wrong command error: \(error)")
        }
        try check(monotonicMs() - start < 1800, "command timeout did not return promptly")
    }
    test("file logger rotates at the byte limit") {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = try LoggingConfig(ConfigObject(["file": "test.log", "maxBytes": 65536, "maxBackups": 1], path: "$"))
        let logger = RotatingLogger(settings: settings, configURL: directory.appendingPathComponent("config.json"))
        for marker in ["first", "second", "third"] {
            logger.write(marker + String(repeating: "界", count: 24_000))
        }
        logger.flush()
        let current = try Data(contentsOf: directory.appendingPathComponent("test.log"))
        let backup = try Data(contentsOf: directory.appendingPathComponent("test.log.1"))
        try check(current.count <= 65536 && backup.count <= 65536, "log limit exceeded")
        try check(String(data: current, encoding: .utf8)?.contains("third") == true, "current log invalid")
        try check(String(data: backup, encoding: .utf8)?.contains("second") == true, "backup log invalid")
        try check(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("test.log.2").path), "excess backup")
    }
} catch {
    failures += 1
    print("FAIL fixture discovery: \(error.localizedDescription)")
}
print("\(passed) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
