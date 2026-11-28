import Foundation

struct GuardState {
    var sleeping = false
    var sessionActive = true
    var readyAt: Int64 = 0
    var blocked: Bool { sleeping || !sessionActive }
}

struct SwitchIntent: Equatable {
    let present: Bool
    let generation: UInt64
    var dueAt: Int64
    var dispatched = false
}

struct ExecutionResult: Equatable {
    let generation: UInt64
    let success: Bool
}

final class ExecutionGate {
    private let lock = NSLock()
    private var generation: UInt64?
    private var started = false

    func dispatch(_ value: UInt64) {
        lock.lock()
        generation = value
        started = false
        lock.unlock()
    }

    func isCurrent(_ value: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == value
    }

    func begin(_ value: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard generation == value else { return false }
        started = true
        return true
    }

    @discardableResult
    func invalidate() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        generation = nil
        let wasStarted = started
        started = false
        return wasStarted
    }
}

struct SwitchStateMachine {
    let timing: Timing
    let execution = ExecutionGate()
    private(set) var usbSnapshot: Int?
    private(set) var stablePresence: Bool?
    private(set) var pendingIntent: SwitchIntent?
    private(set) var guardState = GuardState()
    private(set) var executionResult: ExecutionResult?
    private(set) var generation: UInt64 = 0
    private var cooldownUntil: Int64 = 0
    private var reconcile = false
    private var appliedPresence: Bool?
    private var usbCancelledIntent: SwitchIntent?

    init(timing: Timing) {
        self.timing = timing
    }

    mutating func usbChanged() {
        if let intent = pendingIntent, intent.dispatched {
            let started = cancel()
            usbCancelledIntent = started ? intent : nil
        }
        usbSnapshot = nil
    }

    mutating func setGuard(sleeping: Bool? = nil, sessionActive: Bool? = nil, now: Int64) {
        let wasBlocked = guardState.blocked
        if let sleeping { guardState.sleeping = sleeping }
        if let sessionActive { guardState.sessionActive = sessionActive }
        guard wasBlocked != guardState.blocked else { return }
        usbSnapshot = nil
        usbCancelledIntent = nil
        _ = cancel()
        if !guardState.blocked { guardState.readyAt = now + timing.wakeGraceMs }
    }

    mutating func snapshot(_ count: Int?, now: Int64) {
        guard !guardState.blocked, now >= guardState.readyAt else { return }
        usbSnapshot = count
        guard let count else {
            usbCancelledIntent = nil
            _ = cancel()
            return
        }
        let present = count > 0
        if let intent = pendingIntent {
            if intent.present == present { return }
            usbCancelledIntent = nil
            _ = cancel()
        }
        if !reconcile {
            if stablePresence == present { return }
            if stablePresence == nil && (!present || !timing.switchOnStartupIfConnected) {
                stablePresence = present
                appliedPresence = present
                return
            }
            if appliedPresence == present {
                stablePresence = present
                return
            }
        }
        generation += 1
        let debounce = present ? timing.attachDebounceMs : timing.detachDebounceMs
        pendingIntent = SwitchIntent(present: present, generation: generation,
                                     dueAt: max(now + debounce, cooldownUntil))
    }

    mutating func advance(now: Int64) -> SwitchIntent? {
        guard !guardState.blocked, now >= guardState.readyAt,
              var intent = pendingIntent, !intent.dispatched, now >= intent.dueAt else { return nil }
        usbCancelledIntent = nil
        intent.dispatched = true
        pendingIntent = intent
        execution.dispatch(intent.generation)
        return intent
    }

    mutating func complete(_ result: ExecutionResult, now: Int64) {
        if let intent = pendingIntent, intent.dispatched, intent.generation == result.generation {
            let started = execution.invalidate()
            stablePresence = intent.present
            if result.success {
                appliedPresence = intent.present
            } else if started {
                appliedPresence = nil
            }
            executionResult = result
            pendingIntent = nil
            reconcile = false
            cooldownUntil = now + timing.cooldownMs
            return
        }
        if let cancelled = usbCancelledIntent, cancelled.generation == result.generation {
            usbCancelledIntent = nil
            if result.success {
                stablePresence = cancelled.present
                appliedPresence = cancelled.present
                executionResult = result
                reconcile = false
                cooldownUntil = now + timing.cooldownMs
                if var pending = pendingIntent, !pending.dispatched {
                    if pending.present == cancelled.present {
                        pendingIntent = nil
                    } else {
                        pending.dueAt = max(pending.dueAt, cooldownUntil)
                        pendingIntent = pending
                    }
                }
            }
        }
    }

    @discardableResult
    private mutating func cancel() -> Bool {
        guard pendingIntent != nil else { return false }
        let started = execution.invalidate()
        if started { appliedPresence = nil }
        reconcile = reconcile || started
        pendingIntent = nil
        generation += 1
        return started
    }
}

func monotonicMs() -> Int64 {
    Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
}
