import Foundation

/// The event tap reads only this small snapshot, never the recognition lock.
final class GestureSuppressor: @unchecked Sendable {
    enum Kind: String { case provisional, confirmed, veto }

    struct Window {
        let source: Int
        let kind: Kind
        let until: TimeInterval
    }

    private let lock = NSLock()
    private var window: Window?

    func snapshot(now: TimeInterval) -> Window? {
        lock.withLock { window.flatMap { now < $0.until ? $0 : nil } }
    }

    func isActive(now: TimeInterval = GestureClock.now()) -> Bool { snapshot(now: now) != nil }

    func provisional(source: Int, now: TimeInterval) {
        lock.withLock {
            if let existing = window, existing.until > now,
               !(existing.source == source && existing.kind == .provisional) {
                return
            }
            window = Window(source: source, kind: .provisional, until: now + PinchTouchThresholds.suppressTail)
        }
    }

    /// Publish at most once after recognition. Keep a different board's confirmed tail;
    /// only a new confirmation can replace it before expiry.
    func apply(_ outcome: IngestOutcome, source: Int, touching: Int, allowVeto: Bool, now: TimeInterval) {
        lock.withLock {
            if outcome.pinchConfirmed
                || outcome.events.contains(where: { $0.phase == .changed || $0.phase == .ended }) {
                window = Window(source: source, kind: .confirmed, until: now + PinchTouchThresholds.confirmTail)
            } else if outcome.vetoed, allowVeto {
                if let existing = window, existing.source != source, existing.until > now,
                   existing.kind != .provisional { return }
                window = Window(source: source, kind: .veto, until: now + PinchTouchThresholds.swipeLatchWindow)
            } else if let existing = window, existing.source == source,
                      existing.kind == .provisional, outcome.sessionClosed || touching < PinchTouchThresholds.minContacts {
                window = nil
            }
        }
    }

    func reset() { lock.withLock { window = nil } }
}

/// One instance per device generation. ASVS 15.4.1–3: frame filtering, recognition,
/// expiry, ownership, and posting are serialized by this lock; UI drains outside it.
final class TouchFramePipeline: @unchecked Sendable {
    typealias Scheduler = @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void

    private final class Device {
        let number: Int
        let recognizer: PinchTouchRecognizer
        var touching = 0
        var blockedUntilLift = false
        var didVeto = false

        init(number: Int, generation: UInt64, calibration: PinchCalibration,
             surface: (width: Int32, height: Int32)?, useMTVelocity: Bool) {
            self.number = number
            recognizer = PinchTouchRecognizer(traceSource: "gen=\(generation) dev=\(number)",
                                              calibration: calibration, surface: surface, useMTVelocity: useMTVelocity)
        }
    }

    let suppressor = GestureSuppressor()
    private let mailbox = PinchEventMailbox()
    private let lock = NSLock()
    private let generation: UInt64
    private let clock: @Sendable () -> TimeInterval
    private let schedule: Scheduler
    private let onReady: @Sendable (TouchFramePipeline) -> Void
    // Offline replay observes even silent candidates and vetoes before mailbox coalescing.
    // Called synchronously under the pipeline lock; must not re-enter the pipeline.
    typealias DecisionObserver = @Sendable (Int, UInt64, TimeInterval, IngestOutcome) -> Void
    private let observeDecision: DecisionObserver?
    enum ObservationPoint { case afterNote, beforePublish }
    private let observe: (@Sendable (ObservationPoint, GestureSuppressor, TimeInterval) -> Void)?
    private var devices: [Int: Device] = [:]
    private var owner: Int?
    private var closed = false

    init(
        generation: UInt64 = 0,
        clock: @escaping @Sendable () -> TimeInterval = GestureClock.now,
        schedule: @escaping Scheduler = { delay, task in
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + delay, execute: task)
        },
        observe: (@Sendable (ObservationPoint, GestureSuppressor, TimeInterval) -> Void)? = nil,
        observeDecision: DecisionObserver? = nil,
        onReady: @escaping @Sendable (TouchFramePipeline) -> Void = { _ in }
    ) {
        self.generation = generation
        self.clock = clock
        self.schedule = schedule
        self.observe = observe
        self.observeDecision = observeDecision
        self.onReady = onReady
    }

    func register(_ key: Int, number: Int, surface: (width: Int32, height: Int32)? = nil,
                  calibration: PinchCalibration = .baseline, useMTVelocity: Bool = false) {
        lock.withLock {
            guard !closed else { return }
            devices[key] = Device(number: number, generation: generation, calibration: calibration,
                                  surface: surface, useMTVelocity: useMTVelocity)
            TrackpadTouchMonitor.trace("DEVICE gen=\(generation) dev=\(number) width=\(surface?.width ?? 0) height=\(surface?.height ?? 0) calibration=\(calibration.rawValue) mtVelocity=\(useMTVelocity)")
        }
    }

    /// ASVS 1.4.1–2 / 2.2.1: the framework owns the buffer; validate pointer/count
    /// consistency and bound work before reading the verified 96-byte layout.
    func receive(_ key: Int, touches: UnsafeRawPointer?, count: Int32, timestamp: Double, frame: Int32) {
        guard (0...64).contains(count), count == 0 || touches != nil else { return }
        let entry = TrackpadTouchMonitor.traceEnabled ? clock() : nil
        defer {
            if let entry {
                TrackpadTouchMonitor.trace("CALLBACK gen=\(generation) frame=\(frame) mt=\(timestamp) entry=\(entry) elapsed=\(clock() - entry)")
            }
        }
        receive(key, timestamp: timestamp, frame: frame, touching: {
            guard let touches else { return 0 }
            return (0..<Int(count)).reduce(0) { sum, i in
                let state = touches.load(fromByteOffset: i * MemoryLayout<MTTouch>.stride + 20, as: Int32.self)
                return sum + (state == 3 || state == 4 ? 1 : 0)
            }
        }, samples: {
            guard let touches else { return [] }
            return (0..<Int(count)).map { i in
                let base = touches.advanced(by: i * MemoryLayout<MTTouch>.stride)
                return TouchSample(
                    id: base.load(fromByteOffset: 16, as: Int32.self),
                    state: base.load(fromByteOffset: 20, as: Int32.self),
                    x: base.load(fromByteOffset: 32, as: Float.self),
                    y: base.load(fromByteOffset: 36, as: Float.self)
                )
            }
        })
    }

    func receive(_ key: Int, samples: [TouchSample], timestamp: Double = 0) {
        receive(key, timestamp: timestamp, frame: 0, touching: {
            samples.count(where: { $0.state == 3 || $0.state == 4 })
        }, samples: { samples })
    }

    private func receive(
        _ key: Int, timestamp: Double, frame: Int32, touching count: () -> Int, samples: () -> [TouchSample]
    ) {
        var shouldDrain = false
        var timeout: (deadline: TimeInterval, session: UInt64, dropout: UInt64)?
        lock.withLock {
            guard !closed, let device = devices[key] else { return }
            let now = clock()
            let touching = count()
            let previous = device.touching
            device.touching = touching
            let minimum = PinchTouchThresholds.minContacts
            if touching == 0 { device.didVeto = false }
            // Even a filtered frame must enforce a deadline before processing newer input.
            if let expired = device.recognizer.expireDropout(now: now) {
                TrackpadTouchMonitor.trace("TIMEOUT gen=\(generation) dev=\(device.number) session=\(device.recognizer.sessionNumber) mono=\(now) via=frame")
                shouldDrain = publish(expired, key: key, device: device, now: now)
            }
            let forward = TrackpadTouchMonitor.shouldForwardMTFrame(
                touching: touching, lastTouching: previous, sessionActive: device.recognizer.sessionActive
            ) || device.recognizer.dropoutDeadline != nil
            if let owner, owner != key {
                if touching >= minimum { device.blockedUntilLift = true }
            }
            let eligible = !device.blockedUntilLift && (owner == nil || owner == key)
            if touching == 0 { device.blockedUntilLift = false }

            let tracing = TrackpadTouchMonitor.traceEnabled
            guard (forward && eligible) || tracing else { return }
            let frameSamples = samples()
            if tracing {
                let summary = frameSamples.map { "\($0.id):st\($0.state):(\($0.x),\($0.y))" }.joined(separator: " ")
                TrackpadTouchMonitor.trace("FRAME gen=\(generation) dev=\(device.number) sessionBefore=\(device.recognizer.sessionNumber) frame=\(frame) mt=\(timestamp) mono=\(now) n=\(frameSamples.count) touching=\(touching) fwd=\(forward && eligible ? 1 : 0) \(summary)")
            }
            // Allow sensor overshoot without feeding extreme/NaN coordinates into geometry.
            guard forward, eligible, frameSamples.allSatisfy({ (-4...4).contains($0.x) && (-4...4).contains($0.y) }) else { return }
            if touching >= minimum, !device.didVeto {
                suppressor.provisional(source: key, now: now)
            }
            observe?(.afterNote, suppressor, now)
            let previousDropout = device.recognizer.dropoutDeadline
            let outcome = device.recognizer.ingest(frameSamples, now: now, timestamp: timestamp)
            observe?(.beforePublish, suppressor, now)
            shouldDrain = publish(outcome, key: key, device: device, now: now) || shouldDrain
            if previousDropout == nil, let deadline = device.recognizer.dropoutDeadline {
                timeout = (deadline, device.recognizer.sessionNumber, device.recognizer.dropoutNumber)
            }
        }
        if let timeout { scheduleTimeout(key, deadline: timeout.deadline, session: timeout.session, dropout: timeout.dropout) }
        if shouldDrain { onReady(self) }
    }

    private func scheduleTimeout(_ key: Int, deadline: TimeInterval, session: UInt64, dropout: UInt64) {
        schedule(max(0, deadline - clock())) { [weak self] in
            guard let self else { return }
            var early = false
            let shouldDrain = self.lock.withLock {
                guard !self.closed, let device = self.devices[key], device.recognizer.sessionNumber == session,
                      device.recognizer.dropoutNumber == dropout, device.recognizer.dropoutDeadline == deadline else { return false }
                let now = self.clock()
                guard let outcome = device.recognizer.expireDropout(now: now) else {
                    early = true
                    return false
                }
                TrackpadTouchMonitor.trace("TIMEOUT gen=\(self.generation) dev=\(device.number) session=\(session) mono=\(now) via=task")
                return self.publish(outcome, key: key, device: device, now: now)
            }
            if early { self.scheduleTimeout(key, deadline: deadline, session: session, dropout: dropout) }
            if shouldDrain { self.onReady(self) }
        }
    }

    /// Must be called under lock. A shared FIFO preserves order across device handoffs.
    private func publish(_ outcome: IngestOutcome, key: Int, device: Device, now: TimeInterval) -> Bool {
        if outcome.pinchConfirmed {
            owner = key
            for (otherKey, other) in devices where otherKey != key {
                other.blockedUntilLift = other.blockedUntilLift || other.touching >= PinchTouchThresholds.minContacts
                    || (other.touching > 0 && other.recognizer.dropoutDeadline != nil)
                other.recognizer.discardUnconfirmedCandidate()
            }
        }
        suppressor.apply(outcome, source: key, touching: device.touching, allowVeto: !device.didVeto, now: now)
        if outcome.vetoed { device.didVeto = true }
        if outcome.sessionClosed, owner == key { owner = nil }
        if TrackpadTouchMonitor.traceEnabled {
            let window = suppressor.snapshot(now: now)
            let events = outcome.events.map { "\($0.phase):\($0.signedProgress):\($0.velocity)" }.joined(separator: ",")
            TrackpadTouchMonitor.trace("DECISION gen=\(generation) dev=\(device.number) session=\(device.recognizer.sessionNumber) mono=\(now) active=\(outcome.sessionActive) veto=\(outcome.vetoed) confirmed=\(outcome.pinchConfirmed) closed=\(outcome.sessionClosed) dropout=\(device.recognizer.dropoutDeadline ?? 0) sup=\(window?.kind.rawValue ?? "off") until=\(window?.until ?? 0) events=\(events)")
        }
        observeDecision?(device.number, device.recognizer.sessionNumber, now, outcome)
        let ready = mailbox.post(outcome.events)
        if ready { TrackpadTouchMonitor.trace("POST gen=\(generation) mono=\(clock())") }
        return ready
    }

    func drain() -> [PinchGestureEvent] {
        let events = mailbox.drain()
        TrackpadTouchMonitor.trace("DRAIN gen=\(generation) mono=\(clock()) n=\(events.count)")
        return events
    }

    /// Invalidate before releasing native device references. Pending events from a
    /// stopped generation must not commit a gesture; the UI cancels only delivered sessions.
    func shutdown() {
        lock.withLock {
            guard !closed else { return }
            closed = true
            mailbox.close()
            suppressor.reset()
            let active = owner.flatMap { devices[$0] }
            TrackpadTouchMonitor.trace("ABORT gen=\(generation) dev=\(active?.number ?? 0) session=\(active?.recognizer.sessionNumber ?? 0) mono=\(clock())")
            owner = nil
            devices.removeAll()
        }
    }
}
