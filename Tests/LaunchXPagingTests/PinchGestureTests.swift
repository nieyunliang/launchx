import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import LaunchXCore

// MARK: - 捏合手势开关（旧档位迁移）

struct PinchGestureTests {

    /// 旧版档位字符串迁移为开关：off → 关，其余档位 → 开（统一按四指识别）。
    @Test func decodingLegacySettingsMigratesModesToToggle() throws {
        let off = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"pinchGesture":"off"}"#.utf8))
        #expect(off.pinchGestureEnabled == false)

        for legacy in ["threeFinger", "fourFinger", "fourFiveFinger", "fiveFinger"] {
            let json = #"{"pinchGesture":"\#(legacy)"}"#
            let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
            #expect(decoded.pinchGestureEnabled == true, "legacy mode \(legacy)")
        }
    }

    /// 新开关沿用旧 JSON 键「pinchGesture」往返存档。
    @Test func toggleRoundTripsUnderLegacyKey() throws {
        #expect(AppSettings().pinchGestureEnabled == true)  // 默认开启
        let encoded = try JSONEncoder().encode(AppSettings())
        #expect(String(decoding: encoded, as: UTF8.self).contains(#""pinchGesture""#))
        let roundTripped = try JSONDecoder().decode(AppSettings.self, from: encoded)
        #expect(roundTripped.pinchGestureEnabled == true)

        let disabled = AppSettings(pinchGestureEnabled: false)
        let disabledData = try JSONEncoder().encode(disabled)
        let decodedDisabled = try JSONDecoder().decode(AppSettings.self, from: disabledData)
        #expect(decodedDisabled.pinchGestureEnabled == false)
    }
}

// MARK: - 捏合手势的视觉进度（回归：收起闪烁、不抬手反向闪烁）

/// 视觉过渡进度口径为 0=收起、1=展开（内容视图 transitionProgress）。
/// 映射 = 会话起点可见性 + 有符号进度（收拢为正、张开为负），钳制 0...1：
/// - 收起会话识别瞬间保持展开态（不闪烁到 0）；
/// - 会话中途反向（不抬手捏合后再张开）过零天然连续，不弹回起点再塌缩。
@Suite
struct PinchVisualProgressTests {

    /// 展开会话（起点收起）：收拢正进度从 0 生长；反向张开过零后钳在收起态 0。
    @Test func expandingSessionGrowsFromZero() {
        #expect(LaunchpadWindowController.pinchVisualProgress(startVisible: false, signedProgress: 0) == 0)
        #expect(LaunchpadWindowController.pinchVisualProgress(startVisible: false, signedProgress: 0.4) == 0.4)
        #expect(LaunchpadWindowController.pinchVisualProgress(startVisible: false, signedProgress: 1) == 1)
        #expect(LaunchpadWindowController.pinchVisualProgress(startVisible: false, signedProgress: -0.4) == 0)
    }

    /// 收起会话（起点展开）：张开从 1 收缩；反向收拢平滑回满后钳在 1。
    @Test func collapsingSessionShrinksFromOne() {
        #expect(LaunchpadWindowController.pinchVisualProgress(startVisible: true, signedProgress: 0) == 1)
        #expect(LaunchpadWindowController.pinchVisualProgress(startVisible: true, signedProgress: -0.4) == 0.6)
        #expect(LaunchpadWindowController.pinchVisualProgress(startVisible: true, signedProgress: -1) == 0)
        #expect(LaunchpadWindowController.pinchVisualProgress(startVisible: true, signedProgress: 0.4) == 1)
    }

    /// 反向过零连续：±ε 在过零两侧衔接（两个起点方向都不跳变）。
    @Test func reversalPassesZeroContinuously() {
        let collapsingBefore = LaunchpadWindowController.pinchVisualProgress(startVisible: true, signedProgress: -0.001)
        let collapsingAfter = LaunchpadWindowController.pinchVisualProgress(startVisible: true, signedProgress: 0.001)
        #expect(abs(collapsingBefore - collapsingAfter) < 0.01)
        let expandingBefore = LaunchpadWindowController.pinchVisualProgress(startVisible: false, signedProgress: -0.001)
        let expandingAfter = LaunchpadWindowController.pinchVisualProgress(startVisible: false, signedProgress: 0.001)
        #expect(abs(expandingBefore - expandingAfter) < 0.01)
    }

    /// 越界值钳制到 0...1。
    @Test func clampsOutOfRange() {
        #expect(LaunchpadWindowController.pinchVisualProgress(startVisible: false, signedProgress: 1.5) == 1)
        #expect(LaunchpadWindowController.pinchVisualProgress(startVisible: false, signedProgress: -1.5) == 0)
        #expect(LaunchpadWindowController.pinchVisualProgress(startVisible: true, signedProgress: -1.5) == 0)
        #expect(LaunchpadWindowController.pinchVisualProgress(startVisible: true, signedProgress: 1.5) == 1)
    }
}

/// 提交判定真值表（2026-11-25 真机 trace 回归：快速捏合松手时未过半但速度很快）。
@Suite
struct PinchCommitDecisionTests {
    private func commit(_ p: CGFloat, _ v: CGFloat, cancelled: Bool = false) -> Bool {
        LaunchpadWindowController.shouldCommitPinch(progress: p, velocity: v, cancelled: cancelled)
    }

    @Test func slowPastHalfCommits() {
        #expect(commit(0.6, 0))
        #expect(commit(-0.5, 0))
    }

    @Test func slowBelowHalfRollsBack() {
        #expect(!commit(0.45, 1.0))
        #expect(!commit(-0.3, -2.0))
    }

    /// 真机样本：p=0.35~0.47、v=5.3~8.8/s 的快捏，原先全部弹回。
    @Test func fastFlickBelowHalfCommits() {
        #expect(commit(0.46, 5.32))
        #expect(commit(-0.35, -8.75))
        #expect(commit(-0.40, -7.25))
    }

    /// 往零点方向甩 = 撤回意图（真机样本：峰值 0.84 后回收到 0.35，v=-3.75/s）。
    @Test func flickTowardZeroDoesNotCommit() {
        #expect(!commit(0.35, -3.75))
        #expect(!commit(-0.4, 6.0))
    }

    /// 过半后往零点快甩同样是撤回；过半后慢速回落仍按终帧方向提交。
    @Test func fastFlickTowardZeroPastHalfDoesNotCommit() {
        #expect(!commit(0.6, -6.0))
        #expect(!commit(-0.8, 4.0))
        #expect(commit(0.6, -2.0))
    }

    @Test func tooShortFlickDoesNotCommit() {
        #expect(!commit(0.2, 9.0))
    }

    @Test func cancelledNeverCommits() {
        #expect(!commit(0.9, 9.0, cancelled: true))
    }
}

struct PinchSettleTests {
    private func initial(_ current: Double?, _ visible: Bool, _ velocity: Double,
                         cancelled: Bool = false, reduced: Bool = false) -> Double {
        LaunchpadWindowController.pinchInitialVelocity(
            current: current, targetVisible: visible, velocity: velocity,
            cancelled: cancelled, reduceMotion: reduced
        )
    }

    @Test func followsRemainingDistanceInEitherDirection() {
        #expect(initial(0.25, true, 3) == 4)
        #expect(initial(0.75, false, -3) == 4)
        #expect(initial(0.25, false, -1) == 4)
        #expect(initial(0.75, true, 1) == 4)
        #expect(initial(0.75, true, 9) == 8)
        #expect(initial(0.25, false, -9) == 8)
    }

    @Test func fallsBackToOriginalTransition() {
        for p: Double? in [nil, 0, 1, .nan, .infinity, -.infinity] {
            #expect(initial(p, true, 1) == 0)
            #expect(initial(p, false, -1) == 0)
        }
        #expect(initial(0.98, true, 1) == 0)
        #expect(initial(0.02, false, -1) == 0)
        #expect(initial(0.5, true, -1) == 0)
        #expect(initial(0.5, false, 1) == 0)
        #expect(initial(0.5, true, .infinity) == 0)
        #expect(initial(0.5, true, .nan) == 0)
        #expect(initial(0.5, true, 1, cancelled: true) == 0)
        #expect(initial(0.5, true, 1, reduced: true) == 0)
    }

    @MainActor @Test func springIsNearTargetAtHideDeadline() {
        let spring = Spring(duration: MotionPreference.standard.transitionDuration, bounce: MotionPreference.panelBounce)
        for speed in [0.0, 4.0, 8.0] {
            let value = spring.value(target: 1.0, initialVelocity: speed,
                                     time: LaunchpadWindowController.hideSettleDelay)
            #expect(abs(value - 1) < 0.005)
        }
    }
}

@MainActor
struct PinchCloseSessionTests {

    private func makeController() throws -> (controller: LaunchpadWindowController, model: LaunchpadModel, dir: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LaunchXPinch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = LayoutStore(directory: dir)
        // 回退路径会经 targetScreen() 定位屏幕：测试进程未创建 NSApp，
        // 「激活屏」档位会隐式解包 NSApp.keyWindow 而崩溃，固定为「主屏」档。
        store.updateSettings {
            $0.screenPosition = .main
        }
        let model = LaunchpadModel(store: store)
        return (LaunchpadWindowController(model: model), model, dir)
    }

    /// 识别瞬间面板保持展开态（1 - p），不得跳到 0；跟手阶段随手势收缩。
    @Test func closeRecognitionKeepsPanelExpandedInsteadOfFlashing() throws {
        let (controller, model, dir) = try makeController()
        defer { try? FileManager.default.removeItem(at: dir) }
        model.show()
        controller.handlePinchGesture(PinchGestureEvent(phase: .began, signedProgress: 0))
        controller.handlePinchGesture(PinchGestureEvent(phase: .changed, signedProgress: -0.05))
        // 首帧视觉 = 1 - 0.05（旧实现为 0.05，即闪烁到全透明的根因）
        #expect(abs((model.pinchTransitionProgress ?? 0) - 0.95) < 0.0001)
        controller.handlePinchGesture(PinchGestureEvent(phase: .changed, signedProgress: -0.4))
        #expect(abs((model.pinchTransitionProgress ?? 0) - 0.6) < 0.0001)
        // 松手过半：提交收起，视觉交还 isVisible 驱动（false → 0）
        controller.handlePinchGesture(PinchGestureEvent(phase: .ended, signedProgress: -0.8))
        #expect(!model.isVisible)
        #expect(model.pinchTransitionProgress == nil)
    }

    /// 松手未过半：回退到展开态，不落位收起。
    @Test func closeBelowHalfRollsBackToExpanded() throws {
        let (controller, model, dir) = try makeController()
        defer { try? FileManager.default.removeItem(at: dir) }
        model.show()
        controller.handlePinchGesture(PinchGestureEvent(phase: .began, signedProgress: 0))
        controller.handlePinchGesture(PinchGestureEvent(phase: .changed, signedProgress: -0.3))
        controller.handlePinchGesture(PinchGestureEvent(phase: .ended, signedProgress: -0.3))
        #expect(model.isVisible)
        #expect(model.pinchTransitionProgress == nil)
    }

    /// 上一手势缺终帧时，新手势 began 先无动画回退；新会话不继承半途的视觉状态。
    @Test func staleCloseGestureRollsBackOnNextBegan() throws {
        let (controller, model, dir) = try makeController()
        defer { try? FileManager.default.removeItem(at: dir) }
        model.show()
        controller.handlePinchGesture(PinchGestureEvent(phase: .began, signedProgress: 0))
        controller.handlePinchGesture(PinchGestureEvent(phase: .changed, signedProgress: -0.4))
        controller.handlePinchGesture(PinchGestureEvent(phase: .began, signedProgress: 0))
        #expect(model.isVisible)
        #expect(model.pinchTransitionProgress == nil)
    }

    /// 已投递的跟手会话在停机时回退；没有 began 的迟到 changed 不得重开。
    @Test func deviceShutdownSequenceLeavesNoStuckSession() throws {
        let (controller, model, dir) = try makeController()
        defer { try? FileManager.default.removeItem(at: dir) }
        model.show()
        controller.handlePinchGesture(PinchGestureEvent(phase: .began, signedProgress: 0))
        controller.handlePinchGesture(PinchGestureEvent(phase: .changed, signedProgress: -0.2))
        controller.handlePinchGesture(PinchGestureEvent(phase: .cancelled, signedProgress: -0.3))
        #expect(model.isVisible)
        #expect(model.pinchTransitionProgress == nil)
        #expect(!model.isPinchInteracting, "收尾后不得残留跟手态")

        controller.handlePinchGesture(PinchGestureEvent(phase: .changed, signedProgress: -0.3))
        #expect(!model.isPinchInteracting)
        #expect(model.pinchTransitionProgress == nil)
    }

    @Test func shortcutToggleInvalidatesInFlightPinch() throws {
        let (controller, model, dir) = try makeController()
        defer { try? FileManager.default.removeItem(at: dir) }
        model.show()
        controller.handlePinchGesture(PinchGestureEvent(phase: .began, signedProgress: 0))
        controller.handlePinchGesture(PinchGestureEvent(phase: .changed, signedProgress: -0.2))
        controller.toggle()
        controller.handlePinchGesture(PinchGestureEvent(phase: .changed, signedProgress: 0.8))
        controller.handlePinchGesture(PinchGestureEvent(phase: .ended, signedProgress: 0.8))
        #expect(!model.isVisible)
        #expect(!model.isPinchInteracting)
        #expect(model.pinchTransitionProgress == nil)
    }

    // MARK: 不抬手反向（捏合中途再张开 / 张开中途再捏合）

    /// 不抬手「张开 → 收拢」：过零后视觉钳在展开态（不弹回起点再塌缩），
    /// 终帧为收拢且过半时保持展开。回归：冻结方向的旧映射在这里先闪烁、
    /// 并把终帧 +0.6 误判成「收起提交」把面板关掉。
    @Test func spreadThenPinchWithoutLiftStaysOpen() throws {
        let (controller, model, dir) = try makeController()
        defer { try? FileManager.default.removeItem(at: dir) }
        model.show()
        controller.handlePinchGesture(PinchGestureEvent(phase: .began, signedProgress: 0))
        controller.handlePinchGesture(PinchGestureEvent(phase: .changed, signedProgress: -0.6))
        #expect(abs((model.pinchTransitionProgress ?? 0) - 0.4) < 0.0001)
        // 反向收拢：过零附近视觉 ≈1 且继续收拢钳在 1（旧实现塌回 0.8 → 闪烁）
        controller.handlePinchGesture(PinchGestureEvent(phase: .changed, signedProgress: 0.2))
        #expect(abs((model.pinchTransitionProgress ?? 0) - 1) < 0.0001)
        controller.handlePinchGesture(PinchGestureEvent(phase: .changed, signedProgress: 0.6))
        #expect(abs((model.pinchTransitionProgress ?? 0) - 1) < 0.0001)
        controller.handlePinchGesture(PinchGestureEvent(phase: .ended, signedProgress: 0.6))
        #expect(model.isVisible)
        #expect(model.pinchTransitionProgress == nil)
    }

    /// 不抬手「张开 → 收拢 → 再张开并过半」：按终帧方向收起。
    @Test func spreadThenPinchThenSpreadDeepCloses() throws {
        let (controller, model, dir) = try makeController()
        defer { try? FileManager.default.removeItem(at: dir) }
        model.show()
        controller.handlePinchGesture(PinchGestureEvent(phase: .began, signedProgress: 0))
        controller.handlePinchGesture(PinchGestureEvent(phase: .changed, signedProgress: -0.3))
        #expect(abs((model.pinchTransitionProgress ?? 0) - 0.7) < 0.0001)
        controller.handlePinchGesture(PinchGestureEvent(phase: .changed, signedProgress: 0.5))
        #expect(abs((model.pinchTransitionProgress ?? 0) - 1) < 0.0001)
        controller.handlePinchGesture(PinchGestureEvent(phase: .changed, signedProgress: -0.9))
        #expect(abs((model.pinchTransitionProgress ?? 0) - 0.1) < 0.0001)
        controller.handlePinchGesture(PinchGestureEvent(phase: .ended, signedProgress: -0.9))
        #expect(!model.isVisible)
        #expect(model.pinchTransitionProgress == nil)
    }

    /// 展开会话中途反向张开，终帧未过半：手指回撤时面板跟着收缩（有符号进度是相对
    /// 手势起点的变化量，张开过零后钳在收起态 0），终帧低于一半回退到会话起点（收起）。
    @Test func openSessionSpreadBackBelowHalfRevertsToHidden() throws {
        let (controller, model, dir) = try makeController()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(!model.isVisible)
        controller.handlePinchGesture(PinchGestureEvent(phase: .began, signedProgress: 0))
        controller.handlePinchGesture(PinchGestureEvent(phase: .changed, signedProgress: 0.7))
        #expect(abs((model.pinchTransitionProgress ?? 0) - 0.7) < 0.0001)
        // 手指回撤（仍为正）：面板从 0.7 收缩到 0.2，连续无跳变
        controller.handlePinchGesture(PinchGestureEvent(phase: .changed, signedProgress: 0.2))
        #expect(abs((model.pinchTransitionProgress ?? 0) - 0.2) < 0.0001)
        // 张开过零（进度为负）：钳在收起态 0
        controller.handlePinchGesture(PinchGestureEvent(phase: .changed, signedProgress: -0.4))
        #expect(model.pinchTransitionProgress == 0)
        controller.handlePinchGesture(PinchGestureEvent(phase: .ended, signedProgress: -0.4))
        #expect(!model.isVisible)
        #expect(model.pinchTransitionProgress == nil)
    }
}
