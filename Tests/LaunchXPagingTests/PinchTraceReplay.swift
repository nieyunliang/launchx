import Foundation
@testable import LaunchXCore

func traceNumber(_ value: Double?) -> String {
    guard let value else { return "-" }
    return String(format: "%.3f", value)
}

struct TraceSession {
    let device: Int
    let number: UInt64
    let start: Double
    var gateMS: Double?
    var peak = 0.0
    var last: Double?
    var maxStep = 0.0
    var ratio: Double?
    var result = "unfinished"
    var final: Double?
    var velocity: Double?
    var commit: Bool?

    mutating func change(_ progress: Double) {
        if let last { maxStep = max(maxStep, abs(progress - last)) }
        last = progress
        peak = max(peak, abs(progress))
    }

    var summary: String {
        "dev=\(device) session=\(number) start=\(start) gateMS=\(traceNumber(gateMS)) peak=\(traceNumber(peak)) " +
        "maxStep=\(traceNumber(maxStep)) ratioLast=\(traceNumber(ratio)) result=\(result) " +
        "final=\(traceNumber(final)) v=\(traceNumber(velocity)) commit=\(commit.map(String.init) ?? "-")"
    }
}

struct TraceSessions {
    var rows: [TraceSession] = []
    var active: [Int: Int] = [:]
    var conflicts = 0

    mutating func open(_ device: Int, _ number: UInt64, _ now: Double) {
        active[device] = rows.count
        rows.append(TraceSession(device: device, number: number, start: now))
    }

    mutating func confirm(_ device: Int, _ now: Double) {
        guard let index = active[device] else { return }
        rows[index].gateMS = (now - rows[index].start) * 1000
        // Production silently discards other boards' unconfirmed candidates.
        for (other, i) in active where other != device {
            conflicts += 1
            rows[i].result = "displaced"
            active[other] = nil
        }
    }

    mutating func abort() {
        for i in active.values { rows[i].result = "abort" }
        active.removeAll()
    }
}

/// Single-threaded virtual time: both @Sendable pipeline callbacks run inline or
/// on this private queue of scheduled closures, never on a dispatch worker.
final class PinchTraceReplay: @unchecked Sendable {
    let mode: PinchCalibration
    private var now = 0.0
    private var tasks: [(deadline: Double, run: @Sendable () -> Void)] = []
    private(set) var sessions = TraceSessions()
    private lazy var pipeline = TouchFramePipeline(
        clock: { [unowned self] in now },
        schedule: { [unowned self] delay, run in tasks.append((now + delay, run)) },
        observeDecision: { [unowned self] in record($0, $1, $2, $3) },
        onReady: { _ = $0.drain() }
    )

    init(_ mode: PinchCalibration) { self.mode = mode }

    func register(_ device: Int, width: Int32, height: Int32) {
        pipeline.register(device, number: device, surface: (width, height), calibration: mode,
                          useMTVelocity: PinchTouchRecognizer.mtVelocityExperiment)
    }

    func advance(to time: Double) {
        // Every scheduled task has the same dropout grace. Never extrapolate
        // beyond the recording: a truncated gesture is not a successful release.
        while let first = tasks.first, first.deadline <= time {
            now = first.deadline
            tasks.removeFirst().run()
        }
        now = time
    }

    func receive(_ device: Int, at time: Double, timestamp: Double, samples: [TouchSample]) {
        advance(to: time)
        pipeline.receive(device, samples: samples, timestamp: timestamp)
    }

    func abort() {
        pipeline.shutdown()
        tasks.removeAll()
        sessions.abort()
    }

    private func record(_ device: Int, _ number: UInt64, _ time: Double, _ outcome: IngestOutcome) {
        if outcome.sessionActive, sessions.active[device] == nil { sessions.open(device, number, time) }
        guard let i = sessions.active[device] else { return }
        if outcome.pinchConfirmed { sessions.confirm(device, time) }
        for event in outcome.events {
            if event.phase == .changed { sessions.rows[i].change(Double(event.signedProgress)) }
            if event.phase == .ended || event.phase == .cancelled {
                sessions.rows[i].final = Double(event.signedProgress)
                sessions.rows[i].velocity = Double(event.velocity)
                sessions.rows[i].commit = LaunchpadWindowController.shouldCommitPinch(
                    progress: event.signedProgress, velocity: event.velocity, cancelled: event.phase == .cancelled
                )
            }
        }
        if outcome.sessionClosed {
            sessions.rows[i].result = outcome.vetoed ? "veto" : (sessions.rows[i].gateMS == nil ? "silent" : "ended")
            sessions.active[device] = nil
        }
    }
}
