import Foundation
import Testing
@testable import LaunchXCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["LAUNCHX_PINCH_LOG"] != nil))
func analyzePinchTraceFile() throws {
    let path = try #require(ProcessInfo.processInfo.environment["LAUNCHX_PINCH_LOG"])
    // ASVS 2.2.1: local regular file only; bound reads even if the capture is still growing.
    let url = URL(fileURLWithPath: path)
    guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw TraceError.invalidFile }
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    let limit = 64 * 1024 * 1024 + 16384
    guard let data = try file.read(upToCount: limit + 1), data.count <= limit,
          let text = String(data: data, encoding: .utf8) else { throw TraceError.invalidFile }
    print(try PinchTraceAnalysis(text).report)
}

@Suite(.enabled(if: !TrackpadTouchMonitor.traceEnabled))
struct PinchTraceAnalysisTests {
    private let device = "ts=0 DEVICE gen=1 dev=1 width=200 height=100 calibration=baseline"
    private let start = "ts=0 FRAME gen=1 dev=1 mono=1 mt=10 n=4 1:st4:(0,0) 2:st4:(0,0.3) 3:st4:(0,0.6) 4:st4:(0,0.9)"
    private let moved = "ts=0 FRAME gen=1 dev=1 mono=1.01 mt=10.01 n=4 1:st4:(0,0.15) 2:st4:(0,0.35) 3:st4:(0,0.55) 4:st4:(0,0.75)"

    @Test func replayUsesSelectedVelocityClockButSchedulesByMono() throws {
        let analysis = try PinchTraceAnalysis("""
        \(device)
        \(start)
        \(moved)
        ts=0 FRAME gen=1 dev=1 mono=1.015 mt=10.03 n=4 1:st4:(0,0.18) 2:st4:(0,0.36) 3:st4:(0,0.54) 4:st4:(0,0.72)
        ts=0 FRAME gen=1 dev=1 mono=1.02 mt=10.04 n=0
        ts=0 TIMEOUT gen=1 dev=1 mono=1.05 via=task
        """)
        let baseline = try #require(analysis.generations[1]?.replays.first { $0.mode == .baseline })
        let velocity = try #require(baseline.sessions.rows.first?.velocity)
        let expected = PinchTouchRecognizer.mtVelocityExperiment ? 5.55556 : 22.22222
        #expect(abs(velocity - expected) < 0.001)
    }

    @Test func fourModesAndSilentDropout() throws {
        let analysis = try PinchTraceAnalysis("""
        \(device)
        \(start)
        \(moved)
        ts=0 FRAME gen=1 dev=1 mono=1.02 mt=10.02 n=0
        ts=0 TIMEOUT gen=1 dev=1 mono=1.05 via=task
        """)
        let runs = try #require(analysis.generations[1]).replays
        #expect(runs.map(\.mode) == PinchCalibration.allCases)
        #expect(runs.map { $0.sessions.rows.first?.commit } == [true, false, true, true])
        for run in runs {
            let row = try #require(run.sessions.rows.first)
            #expect(row.result == "ended")
            #expect(abs((row.gateMS ?? 0) - 10) < 0.001)
        }
    }

    @Test func unconfirmedVetoAndSilentLiftDoNotManufactureCommits() throws {
        let analysis = try PinchTraceAnalysis("""
        \(device)
        \(start)
        ts=0 FRAME gen=1 dev=1 mono=1.01 mt=10.01 n=4 1:st4:(0.2,0) 2:st4:(0.2,0.3) 3:st4:(0.2,0.6) 4:st4:(0.2,0.9)
        ts=0 FRAME gen=1 dev=1 mono=1.02 mt=10.02 n=0
        \(start.replacingOccurrences(of: "mono=1 ", with: "mono=2 "))
        ts=0 FRAME gen=1 dev=1 mono=2.01 mt=11 n=1 1:st5:(0,0)
        """)
        let gen = try #require(analysis.generations[1])
        for run in gen.replays {
            #expect(run.sessions.rows.map(\.result) == ["veto", "silent"])
            #expect(run.sessions.rows.allSatisfy { $0.commit == nil })
        }
    }

    @Test func observedTimingAndTerminals() throws {
        let analysis = try PinchTraceAnalysis("""
        \(device)
        \(start)
        ts=0 SESSION-OPEN gen=1 dev=1 session=1 mono=1
        ts=0 DECISION gen=1 dev=1 session=1 mono=1 until=1.1 events=
        \(moved)
        ts=0 GEOMETRY gen=1 dev=1 session=1 mono=1.01 ratio=0.5
        ts=0 DECISION gen=1 dev=1 session=1 mono=1.01 confirmed=true until=1.11 events=began:0:0,changed:0.55:0
        ts=0 POST gen=1 mono=1.011
        ts=0 SUPPRESS type=30 mono=1.012
        ts=0 DRAIN gen=1 mono=1.015 n=2
        ts=0 SESSION-END gen=1 dev=1 session=1 mono=1.02 reason=lift final=0.55 v=0
        ts=0 SESSION-END gen=1 dev=1 session=1 mono=1.02 reason=lift final=0.55 v=0
        ts=0 DECISION gen=1 dev=1 session=1 mono=1.02 closed=true until=1.11 events=ended:0.55:0
        ts=0 PASS type=30 mono=1.2
        ts=0 PANEL-SETTLE mono=1.2 commit=true
        ts=0 CALLBACK gen=1 entry=1.01 elapsed=0.002
        ts=0 CALLBACK gen=1 entry=1 elapsed=0.001
        """)
        let gen = try #require(analysis.generations[1])
        #expect(gen.observed.rows.first?.peak == 0.55)
        #expect(gen.unmatchedEnds == 1)
        #expect(analysis.report.contains("suppress=1 pass=1 panelCommits=1/1"))
        #expect(analysis.report.contains("callbackGapMS n=1 p50=10.000"))
        #expect(analysis.report.contains("callbackCostMS n=2 p50=1.000 p95=2.000"))
        #expect(analysis.report.contains("windowEstimateMS=110.000"))
        #expect(analysis.report.contains("tailRemainingMS n=1 p50=90.000"))
        #expect(analysis.report.contains("mailboxMS n=1 p50=4.000"))
        #expect(analysis.report.contains("mtGapMS n=1 p50=10.000"))
    }

    @Test func ownershipAbortAndTruncatedInput() throws {
        let analysis = try PinchTraceAnalysis("""
        \(device)
        \(device.replacingOccurrences(of: "dev=1", with: "dev=2"))
        \(start)
        \(start.replacingOccurrences(of: "dev=1", with: "dev=2"))
        \(moved)
        ts=0 ABORT gen=1 mono=1.02
        \(device.replacingOccurrences(of: "gen=1", with: "gen=2"))
        \(start.replacingOccurrences(of: "gen=1", with: "gen=2"))
        ts=0 FRAME gen=2 dev=1 mono=1.02 mt=9 n=0
        """)
        let gen = try #require(analysis.generations[1])
        for run in gen.replays { #expect(run.sessions.rows.map(\.result) == ["abort", "displaced"]) }
        #expect(analysis.generations[2]?.replays.first?.sessions.rows.first?.result == "unfinished")
        #expect(analysis.report.contains("invalidMT=1"))
    }

    @Test func corruptFramesAreNotReleases() {
        for bad in ["n=1", "n=1 1:st4:(nan,0)", "n=2 1:st4:(0,0) 1:st4:(0,1)", "n=0 extra"] {
            #expect(throws: TraceError.invalidLine(2)) {
                try PinchTraceAnalysis("\(device)\nts=0 FRAME gen=1 dev=1 mono=1 mt=1 \(bad)")
            }
        }
    }
}
