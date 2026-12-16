import Foundation
@testable import LaunchXCore

private struct InvalidRecord: Error {}

enum TraceError: Error, Equatable {
    case invalidLine(Int), noFrames, invalidFile, disableTouchTrace
}

private struct Record {
    let kind: Substring
    var fields: [Substring: Substring] = [:]
    var extra: [Substring] = []

    init(_ line: Substring) throws {
        let words = line.split(separator: " ")
        guard words.count >= 2, words[0].hasPrefix("ts=") else { throw InvalidRecord() }
        kind = words[1]
        for word in words.dropFirst(2) {
            if let equal = word.firstIndex(of: "=") {
                let key = word[..<equal]
                guard fields[key] == nil else { throw InvalidRecord() }
                fields[key] = word[word.index(after: equal)...]
            } else { extra.append(word) }
        }
    }

    func number<T: LosslessStringConvertible>(_ key: Substring) throws -> T {
        guard let field = fields[key], let value = T(String(field)) else { throw InvalidRecord() }
        return value
    }

    func time(_ key: Substring = "mono") throws -> Double {
        let value: Double = try number(key)
        guard (0...1e12).contains(value) else { throw InvalidRecord() }
        return value
    }

    // ASVS 2.2.1/2.2.3: validate the complete frame, never turn a parse failure into a lift.
    func samples() throws -> [TouchSample] {
        guard extra.count <= 64, try number("n") == extra.count else { throw InvalidRecord() }
        var ids = Set<Int32>()
        return try extra.map { token in
            let parts = token.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 3, let id = Int32(parts[0]), ids.insert(id).inserted,
                  parts[1].hasPrefix("st"), let state = Int32(parts[1].dropFirst(2)),
                  parts[2].first == "(", parts[2].last == ")" else { throw InvalidRecord() }
            let xy = parts[2].dropFirst().dropLast().split(separator: ",", omittingEmptySubsequences: false)
            guard xy.count == 2, let x = Float(xy[0]), let y = Float(xy[1]),
                  (-4...4).contains(x), (-4...4).contains(y) else { throw InvalidRecord() }
            return TouchSample(id: id, state: state, x: x, y: y)
        }
    }
}

private func distribution(_ name: String, _ seconds: [Double]) -> String {
    let values = seconds.sorted()
    func percentile(_ p: Double) -> String {
        guard !values.isEmpty else { return "-" }
        return traceNumber(values[Int(ceil(Double(values.count) * p)) - 1] * 1000)
    }
    return "\(name)MS n=\(values.count) p50=\(percentile(0.50)) p95=\(percentile(0.95))"
}

private struct FrameTiming {
    var previous: (mono: Double, mt: Double)?
    var local: [Double] = []
    var mt: [Double] = []
    var invalidMT = 0

    mutating func add(_ now: Double, _ timestamp: Double) {
        if let previous { local.append(now - previous.mono) }
        if !timestamp.isFinite || timestamp <= 0 { invalidMT += 1 }
        else if let last = previous?.mt, last.isFinite, last > 0 {
            if timestamp > last { mt.append(timestamp - last) } else { invalidMT += 1 }
        }
        previous = (now, timestamp)
    }
}

final class TraceGeneration {
    let replays = PinchCalibration.allCases.map(PinchTraceReplay.init)
    private(set) var observed = TraceSessions()
    private(set) var unmatchedEnds = 0
    private var timing: [Int: FrameTiming] = [:]
    private var calibration: [Int: PinchCalibration] = [:]
    private var lastFrame = 0.0
    private var posts: [Double] = []
    private var drains: [Double] = []
    private var entries: [Double] = []
    private var elapsed: [Double] = []
    private var windowStart = 0.0
    private var until = 0.0
    private var covered = 0.0
    private var tails: [Double] = []
    private var stopped = false

    fileprivate func consume(_ r: Record) throws {
        switch r.kind {
        case "CALLBACK":
            entries.append(try r.time("entry"))
            elapsed.append(try r.time("elapsed"))
        case "POST": posts.append(try r.time())
        case "DRAIN": if try r.number("n") as Int > 0 { drains.append(try r.time()) }
        case "ABORT":
            try updateWindow(at: r.time(), end: 0)
            observed.abort()
            for replay in replays { replay.abort() }
            stopped = true
        default:
            guard !stopped else { throw InvalidRecord() }
            let device: Int = try r.number("dev")
            if r.kind == "DEVICE" {
                guard timing[device] == nil, timing.count < 64 else { throw InvalidRecord() }
                timing[device] = FrameTiming()
                calibration[device] = r.fields["calibration"].flatMap { PinchCalibration(rawValue: String($0)) }
                let width: Int32 = try r.number("width")
                let height: Int32 = try r.number("height")
                for replay in replays { replay.register(device, width: width, height: height) }
                return
            }
            guard timing[device] != nil else { throw InvalidRecord() }
            let now = try r.time()
            if r.kind == "FRAME" {
                guard now >= lastFrame else { throw InvalidRecord() }
                lastFrame = now
                let samples = try r.samples()
                let timestamp: Double = try r.number("mt")
                timing[device]?.add(now, timestamp)
                for replay in replays { replay.receive(device, at: now, timestamp: timestamp, samples: samples) }
            } else if r.kind == "TIMEOUT" {
                for replay in replays { replay.advance(to: now) }
            } else {
                try sessionEvent(r, device, now)
            }
        }
    }

    private func updateWindow(at now: Double, end: Double) {
        covered += max(0, min(now, until) - windowStart)
        windowStart = now
        until = end
    }

    private func sessionEvent(_ r: Record, _ device: Int, _ now: Double) throws {
        let number: UInt64 = try r.number("session")
        if r.kind == "SESSION-OPEN" { observed.open(device, number, now); return }
        if r.kind == "DECISION" {
            try updateWindow(at: now, end: r.time("until"))
            if r.fields["closed"] == "true" { tails.append(max(0, until - now)) }
            if r.fields["confirmed"] == "true" { observed.confirm(device, now) }
        }
        guard let i = observed.active[device], observed.rows[i].number == number else {
            if r.kind == "SESSION-END" || r.kind == "SESSION-VETO" { unmatchedEnds += 1 }
            return
        }
        switch r.kind {
        case "GEOMETRY": observed.rows[i].ratio = try r.time("ratio")
        case "DECISION":
            for event in (r.fields["events"] ?? "").split(separator: ",") where event.hasPrefix("changed:") {
                let parts = event.split(separator: ":")
                guard parts.count == 3, let p = Double(parts[1]), (-1...1).contains(p) else { throw InvalidRecord() }
                observed.rows[i].change(p)
            }
        case "SESSION-END", "SESSION-VETO":
            if r.kind == "SESSION-VETO" { observed.rows[i].result = "veto" }
            else {
                guard let reason = r.fields["reason"], ["lift", "dropout"].contains(reason) else { throw InvalidRecord() }
                observed.rows[i].result = String(reason)
                if !r.extra.contains("silent") {
                    observed.rows[i].final = try r.number("final") as Double
                    observed.rows[i].velocity = try r.number("v") as Double
                }
            }
            observed.active[device] = nil
        default: break
        }
    }

    var report: [String] {
        let sorted = entries.sorted()
        let gaps = zip(sorted.dropFirst(), sorted).map(-)
        // DRAIN is logged outside the pipeline lock; a later POST can appear first.
        let waits = zip(drains, posts).map(-).filter { $0 >= 0 }
        var lines = ["windowEstimateMS=\(traceNumber((covered + max(0, until - windowStart)) * 1000)) unmatchedEnds=\(unmatchedEnds) pendingPosts=\(posts.count - waits.count)",
                     distribution("tailRemaining", tails), distribution("callbackGap", gaps),
                     distribution("callbackCost", elapsed), distribution("mailbox", waits)]
        for (device, t) in timing.sorted(by: { $0.key < $1.key }) {
            let mode = calibration[device]?.rawValue ?? "unknown"
            lines.append("dev=\(device) calibration=\(mode) invalidMT=\(t.invalidMT) " + distribution("mtGap", t.mt) + " " + distribution("frameGap", t.local))
        }
        // A veto can shift a mode's subsequent session numbers. Align by the
        // actual opening frame, not by the ordinal or the confirmation time.
        let runs = [("recorded", observed)] + replays.map { ($0.mode.rawValue, $0.sessions) }
        var comparison: [(String, TraceSession)] = []
        for (name, sessions) in runs {
            let unfinished = sessions.rows.count { $0.result == "unfinished" }
            let jumps = sessions.rows.count { $0.maxStep > 0.25 }
            let commits = sessions.rows.count { $0.commit == true }
            let decisions = sessions.rows.count { $0.commit != nil }
            lines.append("\(name) sessions=\(sessions.rows.count) unfinished=\(unfinished) displaced=\(sessions.conflicts) jumps=\(jumps) commits=\(commits)/\(decisions)")
            comparison += sessions.rows.map { (name, $0) }
        }
        comparison.sort { ($0.1.start, $0.1.device) < ($1.1.start, $1.1.device) }
        for (name, row) in comparison { lines.append("  \(name) \(row.summary)") }
        return lines
    }
}

struct PinchTraceAnalysis {
    var generations: [UInt64: TraceGeneration] = [:]
    var frames = 0
    var suppressed = 0
    var passed = 0
    var settled = 0
    var committed = 0

    init(_ text: String) throws {
        guard !TrackpadTouchMonitor.traceEnabled else { throw TraceError.disableTouchTrace }
        for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() where !line.isEmpty {
            do {
                guard line.utf8.count <= 16384 else { throw InvalidRecord() }
                let r = try Record(line)
                switch r.kind {
                case "SUPPRESS": suppressed += 1
                case "PASS": passed += 1
                case "PANEL-SETTLE":
                    settled += 1
                    if try r.number("commit") as Bool { committed += 1 }
                case "DEVICE", "FRAME", "SESSION-OPEN", "SESSION-END", "SESSION-VETO", "GEOMETRY", "DECISION",
                     "POST", "DRAIN", "CALLBACK", "TIMEOUT", "ABORT":
                    let gen: UInt64 = try r.number("gen")
                    if generations[gen] == nil { generations[gen] = TraceGeneration() }
                    try generations[gen]?.consume(r)
                    if r.kind == "FRAME" { frames += 1 }
                default: continue
                }
            } catch { throw TraceError.invalidLine(index + 1) }
        }
        guard frames > 0 else { throw TraceError.noFrames }
    }

    var report: String {
        var lines = ["frames=\(frames) suppress=\(suppressed) pass=\(passed) panelCommits=\(committed)/\(settled) replayMTVelocity=\(PinchTouchRecognizer.mtVelocityExperiment)"]
        for (gen, data) in generations.sorted(by: { $0.key < $1.key }) {
            lines.append("generation=\(gen)")
            lines += data.report
        }
        return lines.joined(separator: "\n")
    }
}
