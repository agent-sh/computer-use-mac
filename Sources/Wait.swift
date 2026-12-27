import ApplicationServices
import Foundation

// Event-driven wait engine backed by AXObserver with adaptive fallback polling and immediate cancellation wakeups.

enum WaitCondition: String, CaseIterable {
    case element = "element"
    case elementGone = "element_gone"
    case window = "window"
    case windowGone = "window_gone"
    case focused = "focused"
    case valueChanged = "value_changed"
    case text = "text"
    case idle = "idle"

    static func parse(_ raw: String) -> WaitCondition? {
        WaitCondition(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
}

@inline(__always)
private func monotonicNow() -> Double {
    Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000.0
}

private final class ObserverState {
    var eventCount: Int = 0
    var lastEventTime: Double = 0
    var lastNotification: String?
    var pendingNotification: Bool = false
}

private let waitObserverCallback: AXObserverCallback = { _, _, notification, refcon in
    guard let refcon else { return }
    let state = Unmanaged<ObserverState>.fromOpaque(refcon).takeUnretainedValue()
    state.eventCount += 1
    state.lastEventTime = monotonicNow()
    state.lastNotification = notification as String
    state.pendingNotification = true
}

/// Deterministic JSON signature for idle state comparison.
private func canonicalJSON(_ dict: J) -> String {
    if JSONSerialization.isValidJSONObject(dict),
       let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
       let str = String(data: data, encoding: .utf8) {
        return str
    }
    let cleaned = text(dict)
    if let data = cleaned.data(using: .utf8),
       let obj = try? JSONSerialization.jsonObject(with: data),
       JSONSerialization.isValidJSONObject(obj),
       let sorted = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
       let str = String(data: sorted, encoding: .utf8) {
        return str
    }
    return cleaned
}

final class Waiter {
    static let maxTimeoutMs = 30_000
    static let defaultTimeoutMs = 5_000
    static let defaultIdleMs = 300

    static let notifications: [String] = [
        kAXWindowCreatedNotification,
        kAXUIElementDestroyedNotification,
        kAXValueChangedNotification,
        kAXLayoutChangedNotification,
        kAXFocusedUIElementChangedNotification,
        kAXTitleChangedNotification,
    ]

    private static let waitMode = CFRunLoopMode("com.agent-sh.computer-use-mac.wait" as CFString)

    private let wakeLock = NSLock()
    private var activeToken: UInt64 = 0
    private var nextToken: UInt64 = 0
    private var activeRunLoop: CFRunLoop?
    private var activeWakeSource: CFRunLoopSource?

    init() {}

    /// Signal the currently waiting runloop from another thread for sub-millisecond wakeup.
    func wake() {
        wakeLock.lock()
        let rl = activeRunLoop
        let src = activeWakeSource
        wakeLock.unlock()
        if let src { CFRunLoopSourceSignal(src) }
        if let rl { CFRunLoopWakeUp(rl) }
    }

    func wait(
        pid: pid_t?,
        windowID: Int? = nil,
        condition: WaitCondition,
        timeoutMs: Int = Waiter.defaultTimeoutMs,
        idleMs: Int = Waiter.defaultIdleMs,
        stopped: @escaping () -> Bool = { false },
        probe: @escaping () throws -> J?
    ) throws -> J {
        guard timeoutMs >= 0 else {
            throw Refused("timeout_ms must be between 0 and \(Self.maxTimeoutMs).")
        }
        guard idleMs >= 0 else {
            throw Refused("idle_ms must be between 0 and \(Self.maxTimeoutMs).")
        }

        let boundedTimeoutMs = min(timeoutMs, Self.maxTimeoutMs)
        let boundedIdleMs = min(idleMs, Self.maxTimeoutMs)
        let timeoutSeconds = Double(boundedTimeoutMs) / 1000.0
        let idleSeconds = Double(boundedIdleMs) / 1000.0

        let startedAt = monotonicNow()
        let deadline = startedAt + timeoutSeconds

        if stopped() {
            throw Refused("The client ended the call.")
        }

        // Fast path for non-idle conditions already satisfied before attaching an AXObserver.
        if condition != .idle {
            if let match = try probe() {
                return formatResult(
                    match: match,
                    condition: condition,
                    windowID: windowID,
                    startedAt: startedAt,
                    observerAttached: false,
                    eventsSeen: 0,
                    quietMs: nil
                )
            }
            if stopped() {
                throw Refused("The client ended the call.")
            }
            if monotonicNow() >= deadline {
                throw timeoutError(condition: condition, startedAt: startedAt)
            }
        }

        let state = ObserverState()
        return try withExtendedLifetime(state) {
            let runLoop = CFRunLoopGetCurrent()!
            let mode = Self.waitMode

            var wakeCtx = CFRunLoopSourceContext()
            wakeCtx.version = 0
            let wakeSource = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &wakeCtx)!
            CFRunLoopAddSource(runLoop, wakeSource, mode)

            wakeLock.lock()
            nextToken &+= 1
            let myToken = nextToken
            activeToken = myToken
            activeRunLoop = runLoop
            activeWakeSource = wakeSource
            wakeLock.unlock()

            var observer: AXObserver?
            var appElement: AXUIElement?
            var axSource: CFRunLoopSource?
            var registeredNotifications: [String] = []

            if let pid, pid > 0, runs(pid) {
                var created: AXObserver?
                if AXObserverCreate(pid, waitObserverCallback, &created) == .success, let obs = created {
                    observer = obs
                    let app = AXUIElementCreateApplication(pid)
                    appElement = app
                    let refcon = Unmanaged.passUnretained(state).toOpaque()
                    for name in Self.notifications {
                        let err = AXObserverAddNotification(obs, app, name as CFString, refcon)
                        if err == .success || err == .notificationAlreadyRegistered {
                            registeredNotifications.append(name)
                        }
                    }
                    let src = AXObserverGetRunLoopSource(obs)
                    CFRunLoopAddSource(runLoop, src, mode)
                    axSource = src
                }
            }

            defer {
                wakeLock.lock()
                if activeToken == myToken {
                    activeRunLoop = nil
                    activeWakeSource = nil
                }
                wakeLock.unlock()

                if let obs = observer, let app = appElement {
                    for name in registeredNotifications {
                        AXObserverRemoveNotification(obs, app, name as CFString)
                    }
                    if let src = axSource {
                        CFRunLoopRemoveSource(runLoop, src, mode)
                    }
                }
                CFRunLoopRemoveSource(runLoop, wakeSource, mode)
                CFRunLoopSourceInvalidate(wakeSource)
            }

            let observerAttached = !registeredNotifications.isEmpty
            // Keep runloop slices short so cancellation via stopped() wakes well under 25ms.
            let maxSlice = 0.008

            if condition == .idle {
                return try runIdleLoop(
                    mode: mode,
                    state: state,
                    windowID: windowID,
                    startedAt: startedAt,
                    deadline: deadline,
                    idleSeconds: idleSeconds,
                    maxSlice: maxSlice,
                    observerAttached: observerAttached,
                    stopped: stopped,
                    probe: probe
                )
            }

            return try runConditionLoop(
                mode: mode,
                state: state,
                condition: condition,
                windowID: windowID,
                startedAt: startedAt,
                deadline: deadline,
                maxSlice: maxSlice,
                observerAttached: observerAttached,
                stopped: stopped,
                probe: probe
            )
        }
    }

    private func runConditionLoop(
        mode: CFRunLoopMode,
        state: ObserverState,
        condition: WaitCondition,
        windowID: Int?,
        startedAt: Double,
        deadline: Double,
        maxSlice: Double,
        observerAttached: Bool,
        stopped: () -> Bool,
        probe: () throws -> J?
    ) throws -> J {
        // Adaptive fallback intervals: responsive early, light on long waits.
        let fallbackSteps: [Double] = observerAttached
            ? [0.025, 0.040, 0.060, 0.100, 0.150]
            : [0.015, 0.025, 0.040, 0.065, 0.100]
        var pollIndex = 0
        var nextPollAt = monotonicNow() + fallbackSteps[0]

        while true {
            if stopped() {
                throw Refused("The client ended the call.")
            }

            let now = monotonicNow()
            if now >= deadline {
                if let match = try probe() {
                    return formatResult(
                        match: match,
                        condition: condition,
                        windowID: windowID,
                        startedAt: startedAt,
                        observerAttached: observerAttached,
                        eventsSeen: state.eventCount,
                        quietMs: nil
                    )
                }
                throw timeoutError(condition: condition, startedAt: startedAt)
            }

            let wakeTarget = min(deadline, nextPollAt)
            let slice = min(maxSlice, max(0.001, wakeTarget - now))
            pumpRunLoop(mode: mode, slice: slice, state: state)

            if stopped() {
                throw Refused("The client ended the call.")
            }

            let after = monotonicNow()
            let hadEvent = state.pendingNotification
            if hadEvent || after >= nextPollAt || after >= deadline {
                state.pendingNotification = false
                if let match = try probe() {
                    return formatResult(
                        match: match,
                        condition: condition,
                        windowID: windowID,
                        startedAt: startedAt,
                        observerAttached: observerAttached,
                        eventsSeen: state.eventCount,
                        quietMs: nil
                    )
                }
                if stopped() {
                    throw Refused("The client ended the call.")
                }
                if hadEvent {
                    pollIndex = 0
                } else if pollIndex + 1 < fallbackSteps.count {
                    pollIndex += 1
                }
                nextPollAt = monotonicNow() + fallbackSteps[pollIndex]
            }
        }
    }

    private func runIdleLoop(
        mode: CFRunLoopMode,
        state: ObserverState,
        windowID: Int?,
        startedAt: Double,
        deadline: Double,
        idleSeconds: Double,
        maxSlice: Double,
        observerAttached: Bool,
        stopped: () -> Bool,
        probe: () throws -> J?
    ) throws -> J {
        var quietSince = startedAt
        var lastSignature: String?
        var lastPayload: J = [:]
        var wasBusy = false

        func evaluateIdle(at now: Double) throws -> J? {
            if state.lastEventTime > quietSince {
                quietSince = state.lastEventTime
                lastSignature = nil
                wasBusy = true
            }
            guard let sample = try probe() else {
                quietSince = now
                lastSignature = nil
                wasBusy = true
                return nil
            }
            if isTrue(sample["busy"]) || isTrue(sample["changed"]) || isTrue(sample["active"]) {
                quietSince = now
                lastSignature = nil
                wasBusy = true
                return nil
            }
            let sig = canonicalJSON(sample)
            if let prev = lastSignature {
                if sig != prev {
                    lastSignature = sig
                    lastPayload = sample
                    quietSince = now
                    wasBusy = false
                    return nil
                }
                lastPayload = sample
            } else {
                lastSignature = sig
                lastPayload = sample
                if wasBusy {
                    // Busy or AX activity just cleared; start counting the quiet window from now.
                    quietSince = max(now, state.lastEventTime)
                    wasBusy = false
                }
            }

            let effectiveQuietSince = max(quietSince, state.lastEventTime)
            if now - effectiveQuietSince >= idleSeconds {
                let quietMs = max(0, Int(((now - effectiveQuietSince) * 1000.0).rounded()))
                return formatResult(
                    match: lastPayload,
                    condition: .idle,
                    windowID: windowID,
                    startedAt: startedAt,
                    observerAttached: observerAttached,
                    eventsSeen: state.eventCount,
                    quietMs: quietMs
                )
            }
            return nil
        }

        // Initial idle probe at t=0.
        if let done = try evaluateIdle(at: monotonicNow()) {
            return done
        }
        if stopped() {
            throw Refused("The client ended the call.")
        }

        let pollCap = max(0.015, min(0.080, idleSeconds > 0 ? idleSeconds / 3.0 : 0.015))
        let baseSteps: [Double] = [0.015, 0.025, 0.040, 0.060, 0.080].map { min($0, pollCap) }
        var pollIndex = 0

        func computeNextPoll(from now: Double) -> Double {
            let effectiveQuietSince = max(quietSince, state.lastEventTime)
            let quietDoneAt = effectiveQuietSince + idleSeconds
            let stepTarget = now + baseSteps[pollIndex]
            return min(stepTarget, max(now + 0.002, quietDoneAt))
        }

        var nextPollAt = computeNextPoll(from: monotonicNow())

        while true {
            if stopped() {
                throw Refused("The client ended the call.")
            }

            let now = monotonicNow()
            if now >= deadline {
                if let done = try evaluateIdle(at: now) {
                    return done
                }
                throw timeoutError(condition: .idle, startedAt: startedAt)
            }

            let effectiveQuietSince = max(quietSince, state.lastEventTime)
            let quietDoneAt = effectiveQuietSince + idleSeconds
            let wakeTarget = min(deadline, min(nextPollAt, max(now + 0.001, quietDoneAt)))
            let slice = min(maxSlice, max(0.001, wakeTarget - now))
            pumpRunLoop(mode: mode, slice: slice, state: state)

            if stopped() {
                throw Refused("The client ended the call.")
            }

            let after = monotonicNow()
            let hadEvent = state.pendingNotification
            if hadEvent {
                state.pendingNotification = false
                if state.lastEventTime > quietSince {
                    quietSince = state.lastEventTime
                }
            }

            let updatedQuietDoneAt = max(quietSince, state.lastEventTime) + idleSeconds
            if hadEvent || after >= nextPollAt || after >= updatedQuietDoneAt || after >= deadline {
                if let done = try evaluateIdle(at: after) {
                    return done
                }
                if stopped() {
                    throw Refused("The client ended the call.")
                }
                if hadEvent {
                    pollIndex = 0
                } else if pollIndex + 1 < baseSteps.count {
                    pollIndex += 1
                }
                nextPollAt = computeNextPoll(from: monotonicNow())
            }
        }
    }

    private func pumpRunLoop(mode: CFRunLoopMode, slice: Double, state: ObserverState) {
        let before = monotonicNow()
        let result = CFRunLoopRunInMode(mode, slice, true)
        if result == .finished {
            let spent = monotonicNow() - before
            let remaining = slice - spent
            if remaining > 0.0005 {
                usleep(useconds_t(remaining * 1_000_000))
            }
        }
        // Drain any immediately queued AX notifications in a burst without spinning.
        if state.pendingNotification {
            for _ in 0..<64 {
                if CFRunLoopRunInMode(mode, 0, true) != .handledSource { break }
            }
        }
    }

    private func formatResult(
        match: J,
        condition: WaitCondition,
        windowID: Int?,
        startedAt: Double,
        observerAttached: Bool,
        eventsSeen: Int,
        quietMs: Int?
    ) -> J {
        let elapsedMs = max(0, Int(((monotonicNow() - startedAt) * 1000.0).rounded()))
        var result: J = [:]
        if let windowID { result["window_id"] = windowID }
        for (k, v) in match { result[k] = v }
        result["ok"] = true
        result["matched"] = true
        result["condition"] = condition.rawValue
        result["elapsed_ms"] = elapsedMs
        result["observer_attached"] = observerAttached
        result["events_seen"] = eventsSeen
        if let quietMs { result["idle_ms"] = quietMs }
        return result
    }

    private func timeoutError(condition: WaitCondition, startedAt: Double) -> Refused {
        let elapsedMs = max(0, Int(((monotonicNow() - startedAt) * 1000.0).rounded()))
        return Refused("Timed out after \(elapsedMs)ms waiting for \(condition.rawValue).")
    }
}
