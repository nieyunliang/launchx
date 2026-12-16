import Foundation
import Testing
@testable import LaunchXCore

struct PinchCalibrationTests {
    private func line(_ spacing: Float, count: Int = 4, shift: Float = 0) -> [TouchSample] {
        (0..<count).map { i in
            let y = 0.5 + (Float(i) - 1.5) * spacing + shift
            return TouchSample(id: Int32(i), state: 4, x: 0.5, y: y)
        }
    }

    @Test(arguments: PinchCalibration.allCases)
    func replayIdenticalFrames(mode: PinchCalibration) throws {
        let pipeline = TouchFramePipeline()
        pipeline.register(1, number: 1, surface: (200, 100), calibration: mode)
        pipeline.receive(1, samples: line(0.20))
        pipeline.receive(1, samples: line(0.12))
        let events = pipeline.drain()
        #expect(events.map(\.phase) == [.began, .changed])
        let actual = try #require(events.last?.signedProgress)
        // Four equally spaced points have mean pairwise distance 5/3 times spacing.
        let expected: CGFloat = switch mode {
        case .baseline: 4.0 / 9
        case .aspect: 2.0 / 9
        case .relative, .combined: log(0.6) / log(0.55)
        }
        #expect(abs(actual - expected) < 0.00001)
    }

    @Test func scaleAppliesToDisplacementAndRecognitionGate() {
        let recognizer = PinchTouchRecognizer(calibration: .combined, surface: (200, 100))
        _ = recognizer.ingest(line(0.20), now: 1)
        let drift = recognizer.ingest(line(0.20, shift: 0.08), now: 1.01)
        #expect(!drift.vetoed)
        let small = recognizer.ingest(line(0.16), now: 1.02)
        #expect(small.events.isEmpty)
        #expect(recognizer.ingest(line(0.12), now: 1.03).pinchConfirmed)
    }

    @Test func invalidDimensionsAndSmallBaselineFallBackIndependently() throws {
        for surface: (Int32, Int32)? in [nil, (0, 0), (100, -1), (100, 200)] {
            #expect(PinchCalibration.combined.verticalScale(surface: surface) == 1)
        }
        let recognizer = PinchTouchRecognizer(calibration: .combined, surface: (200, 100))
        _ = recognizer.ingest(line(0.02), now: 1)
        let result = recognizer.ingest(line(0.14), now: 1.01)
        let actual = try #require(result.events.last?.signedProgress)
        #expect(abs(actual + 1.0 / 3) < 0.00001)
    }

    @Test func changingMembersPreservesUnclippedRatioAndVelocity() throws {
        let recognizer = PinchTouchRecognizer(calibration: .relative)
        _ = recognizer.ingest(line(0.16, count: 5), now: 1)
        let saturated = recognizer.ingest(line(0.064, count: 5), now: 1.01)
        #expect(saturated.events.last?.signedProgress == 1)
        let changed = recognizer.ingest(line(0.064), now: 1.02)
        #expect(changed.events.last?.signedProgress == 1)
        let reversed = recognizer.ingest(line(0.128), now: 1.10)
        let p = try #require(reversed.events.last?.signedProgress)
        #expect(abs(p - log(0.8) / log(0.55)) < 0.00001)
        let restored = recognizer.ingest(line(0.128, count: 5), now: 1.13)
        #expect(restored.events.last?.signedProgress == p)
        _ = recognizer.ingest([], now: 1.14)
        let end = try #require(recognizer.expireDropout(now: 1.17)?.events.last)
        #expect(end.signedProgress == p)
        #expect(end.velocity == 0)
    }

    @Test func relativeMappingHandlesCollapseAndReversal() throws {
        var mapping = try #require(RelativePinchProgress(spread: 0.2))
        mapping.update(spread: 0, membersChanged: false)
        #expect(mapping.progress == 1)
        mapping.update(spread: 0.2, membersChanged: false)
        #expect(mapping.progress == 0)
        mapping.update(spread: 0.3, membersChanged: false)
        #expect(abs(mapping.progress + log(1.5) / log(1.8)) < 0.00001)
        mapping.update(spread: 0.4, membersChanged: false)
        #expect(mapping.progress == -1)
    }
}
