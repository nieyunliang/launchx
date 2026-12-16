import Foundation
import Testing
@testable import LaunchXCore

struct TouchFramePipelineTests {
    private final class Time: @unchecked Sendable {
        private let lock = NSLock()
        private var value: TimeInterval = 1_000
        private var tasks: [@Sendable () -> Void] = []
        private var observed: [Bool] = []
        func now() -> TimeInterval { lock.withLock { value } }
        func set(_ t: TimeInterval) { lock.withLock { value = t } }
        func schedule(_: TimeInterval, _ task: @escaping @Sendable () -> Void) { lock.withLock { tasks.append(task) } }
        func runNext() { let task = lock.withLock { tasks.removeFirst() }; task() }
        var pending: Int { lock.withLock { tasks.count } }
        func note(_ active: Bool) { lock.withLock { observed.append(active) } }
        var observations: [Bool] { lock.withLock { observed } }
    }

    private struct Rig {
        let time: Time
        let pipeline: TouchFramePipeline

        init(generation: UInt64 = 1, useMTVelocity: Bool = false) {
            let time = Time()
            self.time = time
            pipeline = TouchFramePipeline(generation: generation, clock: time.now, schedule: time.schedule,
                                          observe: { _, s, now in time.note(s.isActive(now: now)) })
            pipeline.register(1, number: 1, useMTVelocity: useMTVelocity)
        }

        func send(_ at: TimeInterval, _ samples: [TouchSample], device: Int = 1, mt: Double = 0) {
            time.set(at)
            pipeline.receive(device, samples: samples, timestamp: mt)
        }

        func confirm(at start: TimeInterval = 1_000, device: Int = 1) {
            send(start, frame(0.22), device: device)
            send(start + 0.008, frame(0.15), device: device)
            send(start + 0.016, frame(0.08), device: device)
        }
    }

    @Test func mtVelocityChangesOnlyFitTime() throws {
        func release(mt: Bool) throws -> PinchGestureEvent {
            let rig = Rig(useMTVelocity: mt)
            rig.send(1000, frame(0.22), mt: 10)
            rig.send(1000.004, frame(0.16), mt: 10.008)
            rig.send(1000.008, frame(0.15), mt: 10.016)
            rig.send(1000.012, [], mt: 10.024)
            #expect(rig.pipeline.suppressor.isActive(now: 1000.008 + PinchTouchThresholds.confirmTail - 0.001))
            #expect(!rig.pipeline.suppressor.isActive(now: 1000.008 + PinchTouchThresholds.confirmTail + 0.001))
            rig.time.set(1000.012 + PinchTouchThresholds.dropoutGrace)
            rig.time.runNext()
            let endedAt = 1000.012 + PinchTouchThresholds.dropoutGrace
            #expect(rig.pipeline.suppressor.isActive(now: endedAt + PinchTouchThresholds.confirmTail - 0.001))
            #expect(!rig.pipeline.suppressor.isActive(now: endedAt + PinchTouchThresholds.confirmTail + 0.001))
            return try #require(rig.pipeline.drain().last { $0.phase == .ended })
        }
        let local = try release(mt: false)
        let sensor = try release(mt: true)
        #expect(abs(local.signedProgress - sensor.signedProgress) < 0.00001)
        #expect(sensor.velocity > 0)
        #expect(abs(local.velocity - 2 * sensor.velocity) < 0.0001)
    }

    @Test(arguments: [0, -1, Double.nan, .infinity, 10.008, 10.007, 10.00801, 18])
    func invalidMTResetsFitUntilNextSession(bad: Double) throws {
        let rig = Rig(useMTVelocity: true)
        rig.send(1000, frame(0.22), mt: 10)
        rig.send(1000.004, frame(0.16), mt: 10.008)
        rig.send(1000.008, frame(0.15), mt: bad)
        rig.send(1000.012, frame(0.15, state: 5), mt: 10.024)
        let ended = try #require(rig.pipeline.drain().last { $0.phase == .ended })
        #expect(ended.velocity == 0)
        rig.send(1001, frame(0.22), mt: 1)
        rig.send(1001.004, frame(0.16), mt: 1.008)
        rig.send(1001.008, frame(0.15), mt: 1.016)
        rig.send(1001.012, frame(0.15, state: 5), mt: 1.024)
        let next = try #require(rig.pipeline.drain().last { $0.phase == .ended })
        #expect(next.velocity > 0 && next.velocity < 10)
    }

    @Test func mtFallbackKeepsLocalTrimAndRebuildsVelocityFromLocalSamplesOnly() throws {
        func release(retract: Bool) throws -> PinchGestureEvent {
            let rig = Rig(useMTVelocity: true)
            rig.send(1000, frame(0.22), mt: 10)
            rig.send(1000.008, frame(0.12), mt: 10.008)
            rig.send(1000.030, frame(0.16), mt: 10.008) // Duplicate: first local fit sample.
            rig.send(1000.040, frame(retract ? 0.15 : 0.11), mt: 10.010)
            rig.send(1000.048, frame(0.11, state: 5), mt: 10.018)
            return try #require(rig.pipeline.drain().last { $0.phase == .ended })
        }
        let trimmed = try release(retract: true)
        #expect(trimmed.signedProgress > 0.5)
        #expect(trimmed.velocity == 0) // Anchor predates fallback.
        let growing = try release(retract: false)
        #expect(growing.velocity > 25 && growing.velocity < 30) // 10 ms local, not 2 ms MT.
    }

    @Test(arguments: [false, true]) func noFurtherFramesStillEndExactlyOnce(zero: Bool) {
        let rig = Rig()
        rig.confirm()
        let drop = 1_000.024
        if zero {
            rig.time.set(drop)
            rig.pipeline.receive(1, touches: nil, count: 0, timestamp: 1, frame: 4)
        } else {
            rig.send(drop, Array(frame(0.08).prefix(1)))
        }
        #expect(rig.time.pending == 1)
        rig.time.set(drop + 0.016)
        rig.time.runNext() // Early wakeup cannot end the session.
        #expect(rig.pipeline.drain().map(\.phase) == [.began, .changed])
        rig.time.set(drop + PinchTouchThresholds.dropoutGrace)
        rig.time.runNext()
        let end = rig.pipeline.drain()
        #expect(end.map(\.phase) == [.ended])
        #expect((end.first?.velocity ?? 0) > 0)
        rig.send(1_000.100, [])
        #expect(rig.pipeline.drain().isEmpty)
    }

    @Test func aCompleteFinalFrameDoesNotScheduleIdleCommit() {
        let rig = Rig()
        rig.confirm()
        rig.time.set(1_001)
        #expect(rig.time.pending == 0)
        #expect(rig.pipeline.drain().map(\.phase) == [.began, .changed])
        #expect(!rig.pipeline.suppressor.isActive(now: rig.time.now()))
    }

    @Test func recoveredThenSecondDropoutInvalidatesFirstTask() {
        let rig = Rig()
        rig.confirm()
        rig.send(1_000.024, [])
        rig.send(1_000.040, frame(0.075))
        rig.send(1_000.044, [])
        #expect(rig.time.pending == 2)
        rig.time.set(1_000.050)
        rig.time.runNext()
        #expect(rig.pipeline.drain().map(\.phase) == [.began, .changed])
        rig.time.set(1_000.044 + PinchTouchThresholds.dropoutGrace)
        rig.time.runNext()
        #expect(rig.pipeline.drain().map(\.phase) == [.ended])
    }

    @Test(arguments: [0.0, 0.012]) func lateRecoveryEndsBeforeFreshFrame(extraDelay: TimeInterval) {
        let rig = Rig()
        rig.confirm()
        let drop = 1_000.024
        let deadline = drop + PinchTouchThresholds.dropoutGrace
        rig.send(drop, [])
        rig.send(deadline + extraDelay, frame(0.01))
        #expect(rig.pipeline.drain().map(\.phase) == [.began, .changed, .ended])
        // Cooldown starts at the deadline, not at the delayed frame or delayed task.
        let start = deadline + PinchTouchThresholds.sessionCooldown
        rig.confirm(at: start)
        rig.time.runNext()
        #expect(rig.pipeline.drain().map(\.phase) == [.began, .changed])
    }

    @Test func explicitLiftCancelsTimeoutAndMalformedFrameIsNotZero() {
        let rig = Rig()
        rig.confirm()
        rig.pipeline.receive(1, touches: nil, count: 4, timestamp: 0, frame: 0)
        #expect(rig.time.pending == 0)
        rig.send(1_000.024, [])
        rig.send(1_000.040, frame(0.08, state: 5))
        #expect(rig.pipeline.drain().map(\.phase) == [.began, .changed, .ended])
        rig.time.set(1_000.060)
        rig.time.runNext()
        #expect(rig.pipeline.drain().isEmpty)
    }

    @Test func provisionalStaysActiveWhileFourFingersAwaitConfirmationAndConfirmExtendsTail() {
        let rig = Rig()
        rig.send(1_000, Array(frame(0.22).prefix(3)))
        #expect(!rig.pipeline.suppressor.isActive(now: 1_000))
        rig.send(1_000.008, frame(0.22))
        let firstExpiry = 1_000.008 + PinchTouchThresholds.suppressTail
        #expect(rig.pipeline.suppressor.snapshot(now: 1_000.009)?.kind == .provisional)
        // Resting or slow-starting 4 fingers must renew provisional before expiry so
        // macOS never receives a leaked type-30 Began before pinch confirmation.
        rig.send(1_000.060, frame(0.22))
        rig.send(firstExpiry, frame(0.22))
        #expect(rig.time.observations == [true, true, true, true, true, true])
        #expect(rig.pipeline.suppressor.snapshot(now: firstExpiry)?.kind == .provisional)
        rig.send(firstExpiry + 0.008, frame(0.15))
        #expect(rig.pipeline.suppressor.snapshot(now: firstExpiry + 0.008)?.kind == .confirmed)
        let liftAt = firstExpiry + 0.016
        rig.send(liftAt, frame(0.15, state: 5))
        #expect(rig.pipeline.suppressor.isActive(now: (liftAt + PinchTouchThresholds.confirmTail).nextDown))
        #expect(!rig.pipeline.suppressor.isActive(now: liftAt + PinchTouchThresholds.confirmTail))
    }

    @Test func tapFilterNeverOrphansPassedGestureWhenSuppressionActivatesMidStream() {
        var filter = GestureTapFilter()
        // 1. Cleanly suppressed gesture: macOS never sees Began, so Ended is suppressed too.
        #expect(filter.decide(phase: GestureTapFilter.phaseBegan, suppressed: true) == .suppress)
        #expect(filter.decide(phase: GestureTapFilter.phaseChanged, suppressed: true) == .suppress)
        #expect(filter.decide(phase: GestureTapFilter.phaseEnded, suppressed: true) == .suppress)
        #expect(!filter.passedGestureInFlight)

        // 2. Normal unsuppressed gesture (e.g. 3-finger swipe / 2-finger zoom): all passed.
        #expect(filter.decide(phase: GestureTapFilter.phaseBegan, suppressed: false) == .pass)
        #expect(filter.passedGestureInFlight)
        #expect(filter.decide(phase: GestureTapFilter.phaseChanged, suppressed: false) == .pass)
        #expect(filter.decide(phase: GestureTapFilter.phaseEnded, suppressed: false) == .pass)
        #expect(!filter.passedGestureInFlight)

        // 3. Race: Began slipped through before suppression turned on. Changed is suppressed,
        //    and Ended MUST pass as Cancelled so System Launchpad tears down instead of freezing.
        #expect(filter.decide(phase: GestureTapFilter.phaseBegan, suppressed: false) == .pass)
        #expect(filter.decide(phase: GestureTapFilter.phaseChanged, suppressed: true) == .suppress)
        #expect(filter.decide(phase: GestureTapFilter.phaseEnded, suppressed: true) == .passAsCancelled)
        #expect(!filter.passedGestureInFlight)

        // 4. Same for MayBegin followed by suppressed Cancelled.
        #expect(filter.decide(phase: GestureTapFilter.phaseMayBegin, suppressed: false) == .pass)
        #expect(filter.decide(phase: GestureTapFilter.phaseCancelled, suppressed: true) == .pass)
        #expect(!filter.passedGestureInFlight)

        // 5. Subsequent suppressed gesture starts fresh and is suppressed end-to-end.
        #expect(filter.decide(phase: GestureTapFilter.phaseBegan, suppressed: true) == .suppress)
        #expect(filter.decide(phase: GestureTapFilter.phaseEnded, suppressed: true) == .suppress)
    }

    @Test func incidentalReleaseClearsProvisionalOnSameClock() {
        let rig = Rig()
        rig.send(1_000, frame(0.22))
        rig.send(1_000.008, frame(0.22, state: 5))
        #expect(!rig.pipeline.suppressor.isActive(now: 1_000.008))
        #expect(rig.pipeline.drain().isEmpty)
    }

    @Test func vetoWindowCannotBeRenewedBySameContactBatch() {
        let rig = Rig()
        rig.send(1_000, frame(0.22))
        let vetoedAt = 1_000.008
        rig.send(vetoedAt, frame(0.22, dx: 0.10))
        let until = vetoedAt + PinchTouchThresholds.swipeLatchWindow
        #expect(rig.pipeline.suppressor.snapshot(now: vetoedAt)?.kind == .veto)
        rig.send(1_000.300, frame(0.22, dx: 0.10))
        rig.send(1_000.320, frame(0.22, dx: 0.20))
        #expect(rig.pipeline.suppressor.isActive(now: until.nextDown))
        #expect(!rig.pipeline.suppressor.isActive(now: until))
        rig.send(1_001, Array(frame(0.22).prefix(3)))
        rig.confirm(at: 1_001.100)
        #expect(rig.pipeline.suppressor.snapshot(now: 1_001.120)?.kind == .confirmed)
    }

    @Test func interleavedDevicesCannotEndOrTakeOverOwnedSession() {
        let rig = Rig()
        rig.pipeline.register(2, number: 2)
        rig.send(1_000, frame(0.22), device: 1)
        rig.send(1_000.004, frame(0.08), device: 2)
        rig.send(1_000.008, frame(0.10), device: 1)
        let ownerWindow = rig.pipeline.suppressor.snapshot(now: 1_000.008)
        rig.send(1_000.010, frame(0.08, dx: 0.20), device: 2)
        rig.send(1_000.012, Array(frame(0.08).prefix(3)), device: 2)
        #expect(rig.pipeline.suppressor.snapshot(now: 1_000.013)?.until == ownerWindow?.until)
        rig.send(1_000.020, frame(0.10, state: 5), device: 1)
        rig.send(1_000.030, frame(0.22), device: 2)
        rig.send(1_000.040, frame(0.28), device: 2) // Same half-gesture cannot take over.
        rig.send(1_000.050, [], device: 2)
        rig.send(1_000.060, frame(0.08), device: 2)
        rig.send(1_000.070, frame(0.22), device: 2)
        let events = rig.pipeline.drain()
        #expect(events.map(\.phase) == [.began, .changed, .ended, .began, .changed])
        #expect((events.last?.signedProgress ?? 0) < 0)
    }

    @Test func shutdownDropsQueuedCommitAndInvalidatesOldTasksAndFrames() {
        let old = Rig()
        old.confirm()
        old.send(1_000.024, [])
        old.send(1_000.042, frame(0.08, state: 5)) // Ended but not delivered to UI.
        old.pipeline.shutdown()
        let fresh = Rig(generation: 2)
        fresh.confirm()
        old.time.set(1_000.080)
        old.time.runNext()
        old.confirm(at: 1_000.100) // Simulate a callback already holding the old instance.
        #expect(old.pipeline.drain().isEmpty)
        #expect(!old.pipeline.suppressor.isActive(now: 1_000.080))
        #expect(fresh.pipeline.drain().map(\.phase) == [.began, .changed])
    }
}

private func frame(_ radius: Float, state: Int32 = 4, dx: Float = 0) -> [TouchSample] {
    [(0, radius), (radius, 0), (0, -radius), (-radius, 0)].enumerated().map { i, p in
        TouchSample(id: Int32(i + 1), state: state, x: 0.5 + p.0 + dx, y: 0.5 + p.1)
    }
}
