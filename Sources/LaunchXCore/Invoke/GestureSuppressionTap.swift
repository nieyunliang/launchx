import CoreGraphics
import Foundation

/// Tracks whether macOS has already received the start of an in-flight type-30 gesture.
/// If a gesture's Began/Changed slipped through before suppression activated, we must
/// never swallow its terminal Ended/Cancelled event — otherwise macOS leaves System
/// Launchpad's overlay frozen semi-transparent, blocking pointer drags across all apps.
struct GestureTapFilter {
    /// CGGesturePhase on CGEventField(rawValue: 132):
    /// began=1, changed=2, ended=4, cancelled=8, mayBegin=128.
    static let phaseField = CGEventField(rawValue: 132)!
    static let phaseBegan: Int64 = 1
    static let phaseChanged: Int64 = 2
    static let phaseEnded: Int64 = 4
    static let phaseCancelled: Int64 = 8
    static let phaseMayBegin: Int64 = 128

    private(set) var passedGestureInFlight = false

    enum Decision: Equatable {
        case pass
        case suppress
        case passAsCancelled
    }

    mutating func decide(phase: Int64, suppressed: Bool) -> Decision {
        let isTerminal = (phase == Self.phaseEnded || phase == Self.phaseCancelled)
        let isActivePhase = (phase == Self.phaseBegan || phase == Self.phaseChanged || phase == Self.phaseMayBegin)

        if !suppressed {
            if isTerminal {
                passedGestureInFlight = false
            } else if isActivePhase {
                passedGestureInFlight = true
            }
            return .pass
        }

        if passedGestureInFlight, isTerminal {
            passedGestureInFlight = false
            return phase == Self.phaseEnded ? .passAsCancelled : .pass
        }
        return .suppress
    }
}

/// One worker per tap start. ASVS 15.4.1–3: stop and publication share a lock;
/// a cancelled worker cannot create a late tap or re-enable a replacement tap.
final class GestureSuppressionTap: @unchecked Sendable {
    private static let eventType: UInt32 = 30
    private let lock = NSLock()
    private let isSuppressed: @Sendable () -> Bool
    private var stopped = false
    private var filter = GestureTapFilter()
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var runLoop: CFRunLoop?

    init(isSuppressed: @escaping @Sendable () -> Bool) {
        self.isSuppressed = isSuppressed
    }

    func start() {
        let thread = Thread { [self] in run() }
        thread.name = "dev.yunliang.launchx.suppressor-tap"
        thread.start()
    }

    private func run() {
        guard let loop = CFRunLoopGetCurrent() else { return }
        let source: CFRunLoopSource? = lock.withLock {
            guard !stopped, tap == nil else { return nil }
            guard let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                eventsOfInterest: 1 << Self.eventType, callback: Self.callback,
                userInfo: Unmanaged.passUnretained(self).toOpaque()
            ) else {
                TrackpadTouchMonitor.trace("SUPPRESSOR-TAP-FAILED reason=create")
                return nil
            }
            guard let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
                CFMachPortInvalidate(tap)
                TrackpadTouchMonitor.trace("SUPPRESSOR-TAP-FAILED reason=source")
                return nil
            }
            CFRunLoopAddSource(loop, source, .defaultMode)
            self.tap = tap
            self.source = source
            runLoop = loop
            CGEvent.tapEnable(tap: tap, enable: true)
            return source
        }
        guard let source else { return }
        TrackpadTouchMonitor.trace("SUPPRESSOR-TAP-CREATED")
        CFRunLoopRun()
        CFRunLoopRemoveSource(loop, source, .defaultMode)
        stop()
    }

    func stop() {
        let loop = lock.withLock {
            stopped = true
            filter = GestureTapFilter()
            if let source {
                CFRunLoopSourceInvalidate(source)
                self.source = nil
            }
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: false)
                CFMachPortInvalidate(tap)
                self.tap = nil
            }
            let loop = runLoop
            runLoop = nil
            return loop
        }
        guard let loop else { return }
        // If stop arrives before CFRunLoopRun, removing the source also lets run exit.
        CFRunLoopStop(loop)
        CFRunLoopWakeUp(loop)
    }

    private func reenable() {
        lock.withLock {
            guard !stopped, let tap else { return }
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    private func decide(phase: Int64) -> GestureTapFilter.Decision {
        let suppressed = !lock.withLock { stopped } && isSuppressed()
        return lock.withLock { filter.decide(phase: phase, suppressed: suppressed) }
    }

    private static let callback: CGEventTapCallBack = { _, type, event, context in
        guard let context else { return Unmanaged.passUnretained(event) }
        let worker = Unmanaged<GestureSuppressionTap>.fromOpaque(context).takeUnretainedValue()
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            worker.reenable()
        } else if type.rawValue == eventType {
            let phase = event.getIntegerValueField(GestureTapFilter.phaseField)
            let decision = worker.decide(phase: phase)
            let tag = switch decision {
            case .suppress: "SUPPRESS"
            case .pass: "PASS"
            case .passAsCancelled: "CANCEL-PASS"
            }
            TrackpadTouchMonitor.trace("\(tag) type=30 phase=\(phase) mono=\(GestureClock.now())")
            switch decision {
            case .suppress:
                return nil
            case .pass:
                return Unmanaged.passUnretained(event)
            case .passAsCancelled:
                event.setIntegerValueField(GestureTapFilter.phaseField, value: GestureTapFilter.phaseCancelled)
                return Unmanaged.passUnretained(event)
            }
        }
        return Unmanaged.passUnretained(event)
    }
}
