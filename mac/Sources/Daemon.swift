import Foundation

let ddcQueue = DispatchQueue(label: "kvm-display-switch.ddc")

final class Daemon {
    private let config: AppConfig
    private let logger: RotatingLogger
    private let watcher = USBWatcher()
    private let usbQueue = DispatchQueue(label: "kvm-display-switch.usb")
    private let gate: ExecutionGate
    private var state: SwitchStateMachine
    private var scanVersion: UInt64 = 0
    private var nextScanAt: Int64?
    private var scanning = false

    init(configURL: URL) throws {
        config = try AppConfig.load(from: configURL)
        let initialState = SwitchStateMachine(timing: config.timing)
        state = initialState
        gate = initialState.execution
        logger = RotatingLogger(settings: config.logging, configURL: configURL)
    }

    func run() throws {
        let lease = try FileLease("daemon.lock", nonBlocking: true)
        watcher.changed = { [weak self] in self?.usbChanged() }
        watcher.sleepChanged = { [weak self] in self?.updateGuard(sleeping: $0) }
        watcher.sessionChanged = { [weak self] in self?.updateGuard(sessionActive: $0) }
        try watcher.start()
        requestScan()
        logger.write("Daemon started")

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(20))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        let signals = [SIGINT, SIGTERM].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { CFRunLoopStop(CFRunLoopGetMain()) }
            source.resume()
            return source
        }
        withExtendedLifetime((lease, signals)) {
            CFRunLoopRun()
            timer.cancel()
            gate.invalidate()
            ddcQueue.sync {}
            logger.write("Daemon stopped")
            logger.flush()
        }
    }

    private func updateGuard(sleeping: Bool? = nil, sessionActive: Bool? = nil) {
        let blocked = state.guardState.blocked
        state.setGuard(sleeping: sleeping, sessionActive: sessionActive, now: monotonicMs())
        guard blocked != state.guardState.blocked else { return }
        requestScan()
    }

    private func usbChanged() {
        state.usbChanged()
        requestScan()
    }

    private func requestScan() {
        scanVersion += 1
        nextScanAt = state.guardState.blocked ? nil : max(monotonicMs(), state.guardState.readyAt)
    }

    private func tick() {
        let now = monotonicMs()
        if let nextScanAt, now >= nextScanAt, !scanning {
            scan()
            return
        }
        if scanning || nextScanAt != nil { return }
        guard let intent = state.advance(now: now) else { return }
        ddcQueue.async {
            let result = self.execute(intent)
            DispatchQueue.main.async { self.state.complete(result, now: monotonicMs()) }
        }
    }

    private func scan() {
        scanning = true
        nextScanAt = nil
        let version = scanVersion
        usbQueue.async {
            let snapshot = Result {
                try USBInventory.snapshot().reduce(into: 0) { count, device in
                    if self.config.watchDevices.contains(where: device.matches) { count += 1 }
                }
            }
            DispatchQueue.main.async {
                self.scanning = false
                guard version == self.scanVersion else { return }
                let now = monotonicMs()
                switch snapshot {
                case .success(let count):
                    self.state.snapshot(count, now: now)
                case .failure(let error):
                    self.state.snapshot(nil, now: now)
                    self.logger.write("USB scan failed: \(error.localizedDescription)")
                    self.nextScanAt = now + 1000
                }
            }
        }
    }

    private func execute(_ intent: SwitchIntent) -> ExecutionResult {
        let current = { self.gate.isCurrent(intent.generation) }
        let begin = { self.gate.begin(intent.generation) }
        var success = true
        for rule in config.monitors {
            guard current() else { break }
            guard let action = intent.present ? rule.onAttach : rule.onDetach else { continue }
            do {
                if let input = action.input { try apply(input, rule: rule, current: current, begin: begin) }
                if let command = action.command {
                    try CommandRunner.run(command, current: current, begin: begin)
                    logger.write("[\(rule.id)] Command finished")
                }
            } catch {
                success = false
                if current() { logger.write("[\(rule.id)] \(error.localizedDescription)") }
            }
        }
        return ExecutionResult(generation: intent.generation, success: success && current())
    }

    private func apply(_ input: UInt16, rule: MonitorRule, current: @escaping () -> Bool, begin: () -> Bool) throws {
        let lease = try FileLease("ddc.lock", current: current)
        try withExtendedLifetime(lease) {
            let display = try DDCClient.select(rule.match)
            if rule.skipIfAlreadyOnTarget || !rule.allowBlindWriteWhenReadFails {
                do {
                    let value = try DDCClient.getVCP(display, code: rule.vcpCode, current: current)
                    if rule.skipIfAlreadyOnTarget && value == input {
                        logger.write("[\(rule.id)] Already on \(formatInputCode(input))")
                        return
                    }
                } catch {
                    if !rule.allowBlindWriteWhenReadFails { throw error }
                }
            }
            try DDCClient.setVCP(display, code: rule.vcpCode, value: input, count: rule.writeCount,
                                current: current, begin: begin)
            logger.write("[\(rule.id)] Switched to \(formatInputCode(input))")
        }
    }
}
