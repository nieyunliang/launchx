import Foundation

/// O5: opt-in calibration variants. No persistent setting or change to the default thresholds.
enum PinchCalibration: String, CaseIterable, Sendable {
    case baseline, aspect, relative, combined

    var usesRelativeProgress: Bool { self == .relative || self == .combined }

    func verticalScale(surface: (width: Int32, height: Int32)?) -> Float {
        // ASVS 2.2.1 / 2.2.3: only use positive landscape dimensions from the MT bridge.
        guard self == .aspect || self == .combined, let surface,
              surface.height > 0, surface.width >= surface.height else { return 1 }
        return Float(surface.height) / Float(surface.width)
    }
}

/// Separate from the absolute displacement used by the recognition gate and swipe veto.
struct RelativePinchProgress {
    private var baseline: Double
    private var ratio = 1.0

    init?(spread: Float) {
        guard spread.isFinite, spread >= PinchTouchThresholds.emitFloor else { return nil }
        baseline = Double(spread)
    }

    mutating func update(spread: Float, membersChanged: Bool) {
        // Retain the unclipped ratio even before confirmation and beyond full travel.
        // A collapsed cluster has no usable scale for rebasing; hold until it separates.
        guard spread.isFinite, spread >= 0 else { return }
        if membersChanged || baseline == 0 {
            // At exactly zero only the saturated visual value can be preserved.
            if ratio == 0 { ratio = 0.55 }
            let rebased = Double(spread) / ratio
            baseline = rebased.isFinite ? rebased : 0
            return
        }
        let next = Double(spread) / baseline
        if next.isFinite { ratio = next }
    }

    var progress: CGFloat {
        if ratio <= 0.55 { return 1 }
        if ratio >= 1.80 { return -1 }
        return CGFloat(ratio < 1 ? log(ratio) / log(0.55) : -log(ratio) / log(1.80))
    }
}
