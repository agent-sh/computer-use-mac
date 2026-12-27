// Built with Sources/Plan.swift and Sources/Wait.swift.
import ApplicationServices
import Darwin
import Foundation

var failed = false

func expect(_ ok: Bool, _ what: String) {
    print(ok ? "ok  " : "FAIL", what)
    if !ok { failed = true }
}

private func nowMs() -> Double {
    Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000.0
}

private final class AtomicFlag {
    private let lock = NSLock()
    private var value = false
    private var flippedAtMs: Double = 0

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ next: Bool) {
        lock.lock()
        value = next
        if next { flippedAtMs = nowMs() }
        lock.unlock()
    }

    func flippedAt() -> Double {
        lock.lock()
        defer { lock.unlock() }
        return flippedAtMs
    }
}

private final class AtomicValue<T> {
    private let lock = NSLock()
    private var value: T

    init(_ initial: T) { self.value = initial }

    func get() -> T {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ next: T) {
        lock.lock()
        value = next
        lock.unlock()
    }
}

@main enum Run {
    static func main() {
        conditionsAndConstants()
        immediateMatch()
        delayedMatch()
        idleQuietWindow()
        timeoutsAndValidation()
        fastCancellation()
        errorPropagationAndObserverCleanup()
        if failed { exit(1) }
    }

    static func conditionsAndConstants() {
        let expectedRaw = ["element", "element_gone", "window", "window_gone", "focused", "value_changed", "text", "idle"]
        expect(WaitCondition.allCases.map(\.rawValue) == expectedRaw, "all 8 WaitCondition cases have expected raw values")
        expect(WaitCondition.parse("  ELEMENT_GONE ") == .elementGone, "WaitCondition.parse trims and lowercases")
        expect(WaitCondition.parse("unknown") == nil, "WaitCondition.parse rejects unknown names")

        let requiredNotifications: Set<String> = [
            kAXWindowCreatedNotification,
            kAXUIElementDestroyedNotification,
            kAXValueChangedNotification,
            kAXLayoutChangedNotification,
            kAXFocusedUIElementChangedNotification,
            kAXTitleChangedNotification,
        ]
        expect(Set(Waiter.notifications) == requiredNotifications, "Waiter registers all 6 required AXObserver notifications")
    }

    static func immediateMatch() {
        let waiter = Waiter()
        for cond in WaitCondition.allCases where cond != .idle {
            var probes = 0
            let t0 = nowMs()
            do {
                let res = try waiter.wait(
                    pid: nil,
                    windowID: 42,
                    condition: cond,
                    timeoutMs: 1000,
                    idleMs: 200,
                    stopped: { false },
                    probe: {
                        probes += 1
                        return ["element": ["name": "Submit"], "probe_call": probes]
                    }
                )
                let dt = nowMs() - t0
                expect(
                    isTrue(res["ok"]) &&
                    isTrue(res["matched"]) &&
                    res["condition"] as? String == cond.rawValue &&
                    res["window_id"] as? Int == 42 &&
                    probes == 1 &&
                    dt < 30.0 &&
                    (res["element"] as? J)?["name"] as? String == "Submit",
                    "immediate match for \(cond.rawValue) returns in <30ms with 1 probe (got \(Int(dt))ms)"
                )
            } catch {
                expect(false, "immediate match for \(cond.rawValue) threw: \(error)")
            }
        }
    }

    static func delayedMatch() {
        let waiter = Waiter()
        let ready = AtomicFlag()
        var probes = 0

        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(70)) {
            ready.set(true)
        }

        let t0 = nowMs()
        do {
            let res = try waiter.wait(
                pid: nil,
                windowID: 99,
                condition: .element,
                timeoutMs: 1500,
                idleMs: 200,
                stopped: { false },
                probe: {
                    probes += 1
                    guard ready.get() else { return nil }
                    return ["element": ["role": "AXButton", "name": "Save"]]
                }
            )
            let dt = nowMs() - t0
            expect(
                isTrue(res["ok"]) &&
                isTrue(res["matched"]) &&
                res["condition"] as? String == "element" &&
                res["window_id"] as? Int == 99 &&
                (res["element"] as? J)?["name"] as? String == "Save",
                "delayed match returns expected payload"
            )
            expect(dt >= 65.0 && dt < 350.0, "delayed match completed promptly after transition (\(Int(dt))ms)")
            expect(probes >= 2 && probes < 30, "delayed match uses adaptive polling without busy spinning (probes=\(probes))")
        } catch {
            expect(false, "delayed match threw unexpectedly: \(error)")
        }
    }

    static func idleQuietWindow() {
        let waiter = Waiter()

        // 1. Calm from start: must still wait full idleMs quiet window.
        do {
            let t0 = nowMs()
            let res = try waiter.wait(
                pid: nil,
                windowID: 10,
                condition: .idle,
                timeoutMs: 1000,
                idleMs: 100,
                stopped: { false },
                probe: { ["state": "calm", "nodes": 5] }
            )
            let dt = nowMs() - t0
            let quiet = res["idle_ms"] as? Int ?? -1
            expect(
                isTrue(res["ok"]) &&
                isTrue(res["matched"]) &&
                res["condition"] as? String == "idle" &&
                res["state"] as? String == "calm" &&
                dt >= 95.0 && dt < 300.0 &&
                quiet >= 95,
                "idle on calm UI waits full quiet window (\(Int(dt))ms, idle_ms=\(quiet))"
            )
        } catch {
            expect(false, "idle on calm UI threw: \(error)")
        }

        // 2. Changing state for 80ms, then calm for 100ms: must not trigger early.
        do {
            let phase = AtomicValue<Int>(0)
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(35)) { phase.set(1) }
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(75)) { phase.set(2) }

            let t0 = nowMs()
            let res = try waiter.wait(
                pid: nil,
                windowID: 11,
                condition: .idle,
                timeoutMs: 1500,
                idleMs: 100,
                stopped: { false },
                probe: { ["revision": phase.get()] }
            )
            let dt = nowMs() - t0
            expect(
                isTrue(res["ok"]) &&
                res["revision"] as? Int == 2 &&
                dt >= 165.0 && dt < 450.0,
                "idle resets quiet window on state changes and succeeds after stabilization (\(Int(dt))ms)"
            )
        } catch {
            expect(false, "idle after state changes threw: \(error)")
        }

        // 3. Busy (nil then busy:true) followed by quiet.
        do {
            let stage = AtomicValue<Int>(0) // 0=nil, 1=busy, 2=quiet
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(35)) { stage.set(1) }
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(70)) { stage.set(2) }

            let t0 = nowMs()
            let res = try waiter.wait(
                pid: nil,
                windowID: 12,
                condition: .idle,
                timeoutMs: 1500,
                idleMs: 90,
                stopped: { false },
                probe: {
                    switch stage.get() {
                    case 0: return nil
                    case 1: return ["busy": true]
                    default: return ["ready": true]
                    }
                }
            )
            let dt = nowMs() - t0
            expect(
                isTrue(res["ok"]) &&
                isTrue(res["ready"]) &&
                dt >= 150.0 && dt < 450.0,
                "idle resets quiet window while probe returns nil or busy=true (\(Int(dt))ms)"
            )
        } catch {
            expect(false, "idle after busy phase threw: \(error)")
        }

        // 4. Dictionary key ordering invariance in idle signature comparison.
        do {
            var flip = false
            let t0 = nowMs()
            let res = try waiter.wait(
                pid: nil,
                windowID: nil,
                condition: .idle,
                timeoutMs: 800,
                idleMs: 70,
                stopped: { false },
                probe: {
                    flip.toggle()
                    return flip ? ["a": 1, "b": 2] : ["b": 2, "a": 1]
                }
            )
            let dt = nowMs() - t0
            expect(isTrue(res["ok"]) && dt >= 65.0 && dt < 250.0, "idle treats identically-valued dicts with different key order as unchanged (\(Int(dt))ms)")
        } catch {
            expect(false, "idle key order invariance threw: \(error)")
        }

        // 5. Continuous churn must time out.
        let churnStart = nowMs()
        do {
            var tick = 0
            _ = try waiter.wait(
                pid: nil,
                windowID: nil,
                condition: .idle,
                timeoutMs: 180,
                idleMs: 100,
                stopped: { false },
                probe: {
                    tick += 1
                    return ["tick": tick]
                }
            )
            expect(false, "idle under continuous churn should have timed out")
        } catch let err as Refused {
            let dt = nowMs() - churnStart
            expect(err.why.contains("Timed out") && err.why.contains("idle") && dt >= 170.0 && dt < 350.0, "idle under continuous churn times out accurately (\(Int(dt))ms)")
        } catch {
            expect(false, "idle under continuous churn threw wrong error type: \(error)")
        }

        // 6. idleMs == 0 completes immediately on calm probe, and non-finite values in probe do not crash canonicalJSON.
        do {
            let t0 = nowMs()
            let res = try waiter.wait(
                pid: nil,
                windowID: nil,
                condition: .idle,
                timeoutMs: 500,
                idleMs: 0,
                stopped: { false },
                probe: { ["metric": Double.infinity, "label": "ok"] }
            )
            let dt = nowMs() - t0
            expect(isTrue(res["ok"]) && res["label"] as? String == "ok" && dt < 30.0, "idleMs=0 with non-finite probe value succeeds safely (\(Int(dt))ms)")
        } catch {
            expect(false, "idleMs=0 threw unexpectedly: \(error)")
        }
    }

    static func timeoutsAndValidation() {
        let waiter = Waiter()

        // Normal timeout
        do {
            _ = try waiter.wait(
                pid: nil,
                windowID: 5,
                condition: .text,
                timeoutMs: 120,
                idleMs: 100,
                stopped: { false },
                probe: { nil }
            )
            expect(false, "unmatched condition should time out")
        } catch let err as Refused {
            expect(err.why.contains("Timed out") && err.why.contains("text"), "timeout throws Refused naming the condition: \(err.why)")
        } catch {
            expect(false, "timeout threw unexpected error: \(error)")
        }

        // Timeout timing accuracy
        let t0 = nowMs()
        var timedOut = false
        do {
            _ = try waiter.wait(pid: nil, windowID: nil, condition: .window, timeoutMs: 110, idleMs: 100, stopped: { false }, probe: { nil })
        } catch let err as Refused where err.why.contains("Timed out") {
            timedOut = true
        } catch {}
        let elapsed = nowMs() - t0
        expect(timedOut && elapsed >= 105.0 && elapsed < 280.0, "timeout respects timeoutMs accurately (\(Int(elapsed))ms)")

        // Zero timeout fails immediately
        let tz = nowMs()
        var zeroTimedOut = false
        do {
            _ = try waiter.wait(pid: nil, windowID: nil, condition: .focused, timeoutMs: 0, idleMs: 100, stopped: { false }, probe: { nil })
        } catch let err as Refused where err.why.contains("Timed out") {
            zeroTimedOut = true
        } catch {}
        let zeroDt = nowMs() - tz
        expect(zeroTimedOut && zeroDt < 30.0, "timeoutMs=0 times out immediately when unmatched (\(Int(zeroDt))ms)")

        // Negative timeout/idle rejected
        var negTimeoutRejected = false
        do {
            _ = try waiter.wait(pid: nil, windowID: nil, condition: .element, timeoutMs: -1, idleMs: 100, stopped: { false }, probe: { nil })
        } catch is Refused { negTimeoutRejected = true } catch {}
        expect(negTimeoutRejected, "negative timeoutMs is refused")

        var negIdleRejected = false
        do {
            _ = try waiter.wait(pid: nil, windowID: nil, condition: .idle, timeoutMs: 100, idleMs: -5, stopped: { false }, probe: { [:] })
        } catch is Refused { negIdleRejected = true } catch {}
        expect(negIdleRejected, "negative idleMs is refused")
    }

    static func fastCancellation() {
        let waiter = Waiter()

        // 1. Already cancelled before wait starts -> 0 probes, instant return.
        do {
            var probes = 0
            let t0 = nowMs()
            var gotCancel = false
            do {
                _ = try waiter.wait(
                    pid: nil,
                    windowID: nil,
                    condition: .element,
                    timeoutMs: 5000,
                    idleMs: 300,
                    stopped: { true },
                    probe: {
                        probes += 1
                        return ["ok": true]
                    }
                )
            } catch let err as Refused where err.why.contains("ended") {
                gotCancel = true
            } catch {}
            let dt = nowMs() - t0
            expect(gotCancel && probes == 0 && dt < 20.0, "already-stopped wait throws cancellation immediately with 0 probes (\(Int(dt))ms)")
        }

        // 2. Polling-only cancellation (caller only flips stopped() without calling wake()): must wake <30ms.
        do {
            let cancelFlag = AtomicFlag()
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(45)) {
                cancelFlag.set(true)
            }
            var wokeMs: Double = 9999
            var gotCancel = false
            do {
                _ = try waiter.wait(
                    pid: nil,
                    windowID: nil,
                    condition: .element,
                    timeoutMs: 5000,
                    idleMs: 300,
                    stopped: { cancelFlag.get() },
                    probe: { nil }
                )
            } catch let err as Refused where err.why.contains("ended") {
                wokeMs = nowMs() - cancelFlag.flippedAt()
                gotCancel = true
            } catch {}
            expect(gotCancel && wokeMs < 30.0, "polling-only cancellation wakes in <30ms (actual: \(String(format: "%.1f", wokeMs))ms)")
        }

        // 3. Explicit waiter.wake() cancellation: must wake in <15ms.
        do {
            let cancelFlag = AtomicFlag()
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(45)) {
                cancelFlag.set(true)
                waiter.wake()
            }
            var wokeMs: Double = 9999
            var gotCancel = false
            do {
                _ = try waiter.wait(
                    pid: nil,
                    windowID: nil,
                    condition: .valueChanged,
                    timeoutMs: 5000,
                    idleMs: 300,
                    stopped: { cancelFlag.get() },
                    probe: { nil }
                )
            } catch let err as Refused where err.why.contains("ended") {
                wokeMs = nowMs() - cancelFlag.flippedAt()
                gotCancel = true
            } catch {}
            expect(gotCancel && wokeMs < 15.0, "explicit wake() cancellation wakes in <15ms (actual: \(String(format: "%.1f", wokeMs))ms)")
        }

        // 4. Cancellation during .idle wait with Inbox integration: must wake in <30ms.
        do {
            let inbox = Inbox()
            inbox.put(#"{"id":7,"method":"tools/call"}"#)
            _ = inbox.next()
            let flipped = AtomicFlag()

            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(45)) {
                flipped.set(true)
                inbox.put(#"{"method":"notifications/cancelled","params":{"requestId":7}}"#)
            }

            var wokeMs: Double = 9999
            var gotCancel = false
            do {
                _ = try waiter.wait(
                    pid: nil,
                    windowID: nil,
                    condition: .idle,
                    timeoutMs: 5000,
                    idleMs: 2000,
                    stopped: { inbox.stopped },
                    probe: { ["state": "waiting"] }
                )
            } catch let err as Refused where err.why.contains("ended") {
                wokeMs = nowMs() - flipped.flippedAt()
                gotCancel = true
            } catch {}
            expect(gotCancel && wokeMs < 30.0, "Inbox cancellation wakes idle wait in <30ms (actual: \(String(format: "%.1f", wokeMs))ms)")
        }
    }

    static func errorPropagationAndObserverCleanup() {
        let waiter = Waiter()

        // 1. Probe error propagates immediately without waiting for timeout.
        do {
            let t0 = nowMs()
            var gotError: String?
            do {
                _ = try waiter.wait(
                    pid: getpid(),
                    windowID: 1,
                    condition: .element,
                    timeoutMs: 5000,
                    idleMs: 200,
                    stopped: { false },
                    probe: { throw Refused("probe exploded") }
                )
            } catch let err as Refused {
                gotError = err.why
            } catch {}
            let dt = nowMs() - t0
            expect(gotError == "probe exploded" && dt < 50.0, "probe Refused error propagates immediately (\(Int(dt))ms)")
        }

        // 2. Repeated waits with live pid, invalid pid, and dead pid clean up AXObserver cleanly.
        let pids: [pid_t?] = [getpid(), -1, 999_999, nil, getpid()]
        var allClean = true
        for (i, pid) in pids.enumerated() {
            var count = 0
            do {
                let res = try waiter.wait(
                    pid: pid,
                    windowID: i,
                    condition: .focused,
                    timeoutMs: 300,
                    idleMs: 50,
                    stopped: { false },
                    probe: {
                        count += 1
                        return count >= 2 ? ["focused": true] : nil
                    }
                )
                if !isTrue(res["ok"]) || !isTrue(res["focused"]) { allClean = false }
            } catch {
                allClean = false
            }
        }
        expect(allClean, "repeated waits with live, invalid, dead, and nil pids attach and detach AXObserver cleanly")

        // 3. Delayed probe throwing inside active AXObserver loop cleans up in defer.
        do {
            var calls = 0
            var gotLateError = false
            do {
                _ = try waiter.wait(
                    pid: getpid(),
                    windowID: 2,
                    condition: .windowGone,
                    timeoutMs: 500,
                    idleMs: 100,
                    stopped: { false },
                    probe: {
                        calls += 1
                        if calls == 2 { throw Refused("late probe failure") }
                        return nil
                    }
                )
            } catch let err as Refused where err.why == "late probe failure" {
                gotLateError = true
            } catch {}
            expect(gotLateError && calls == 2, "late probe error inside observer loop propagates and cleans up")
        }

        // LEAK-01: repeated waits on the same thread must not leak CFRunLoopModes.
        do {
            let beforeModes = (CFRunLoopCopyAllModes(CFRunLoopGetCurrent()!) as? [Any])?.count ?? 0
            for _ in 0..<25 {
                var n = 0
                _ = try? waiter.wait(
                    pid: nil,
                    windowID: 1,
                    condition: .element,
                    timeoutMs: 200,
                    idleMs: 20,
                    stopped: { false },
                    probe: {
                        n += 1
                        return n >= 2 ? ["ok": true] : nil
                    }
                )
            }
            let afterModes = (CFRunLoopCopyAllModes(CFRunLoopGetCurrent()!) as? [Any])?.count ?? 0
            expect(afterModes <= beforeModes + 1, "LEAK-01: 25 Waiter.wait() calls do not leak CFRunLoopModes (before=\(beforeModes), after=\(afterModes))")
        }
    }
}
