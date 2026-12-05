import AppKit
import Foundation
import Testing
@testable import LaunchXCore
import LaunchXTestSupport

// MARK: - 卸载确认框必须是 sheet，不能是 runModal（「流程卡死」回归）

/// 实机故障：启动台面板可见时，卸载窗被抬到 `statusBar + 1`（26 层）。
/// 点「仅卸载应用」后 `NSAlert.runModal()` 的弹窗被 AppKit 钉在 modalPanel（8 层），
/// 于是弹窗被卸载窗和全屏面板完全盖住；同时主线程进入模态会话，
/// 卸载窗的标题栏关不掉、面板也关不掉 —— 整个 App 卡在这一步。
///
/// 修复口径与设置页（评审 S1）一致：确认框改用 `beginSheetModal(for:)`。
@Suite(.serialized)
@MainActor
struct UninstallConfirmationSheetTests {

    private func tempDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("LaunchXUninstallSheet-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func pump(_ seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
    }

    private func button(titled title: String, in window: NSWindow) -> NSButton? {
        guard let content = window.contentView else { return nil }
        var found: NSButton?
        func walk(_ view: NSView) {
            for subview in view.subviews {
                if found != nil { return }
                if let button = subview as? NSButton, button.title == title {
                    found = button
                    return
                }
                walk(subview)
            }
        }
        walk(content)
        return found
    }

    /// 卸载窗在 `statusBar + 1` 层时，确认框必须是挂在它上面的 sheet：
    /// 层级跟随父窗（因此在全屏面板之上）、不进入模态会话、默认按钮是安全项。
    @Test func confirmationPresentsAsSheetOnUninstallWindow() throws {
        _ = NSApplication.shared
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LayoutStore(directory: dir)

        let app = makeApp("dev.test.app", name: "演示应用", bundleId: "dev.test.app")
        let model = UninstallModel(app: app, layoutStore: store, isRunningCheck: { _ in false })
        // 摆成「清单已就绪、无勾选项」——即用户截图里的「未发现关联文件」状态
        model.phase = .ready

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 620),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.level = LaunchpadWindowController.overlayChildWindowLevel
        window.center()
        window.makeKeyAndOrderFront(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.orderOut(nil)
        }

        var chosen: Int?
        ConfirmationSheet.present(
            title: "确认卸载「演示应用」？",
            message: "未勾选关联文件，仅把应用本体移到废纸篓。",
            actions: [.init(title: "仅卸载应用"), .init(title: "取消", isSafeDefault: true)],
            on: window
        ) { chosen = $0 }

        var waited = 0.0
        while window.attachedSheet == nil, waited < 2.0 {
            pump(0.02)
            waited += 0.02
        }

        let sheet = try #require(window.attachedSheet, "确认框必须以 sheet 形式附着在卸载窗上；否则会被上层窗口盖住")
        // sheet 层级不低于父窗（父窗是 statusBar + 1，所以 sheet 也在全屏面板之上）
        #expect(sheet.level.rawValue >= window.level.rawValue)
        #expect(sheet.level.rawValue >= NSWindow.Level.statusBar.rawValue)
        // 关键：不能进入 runModal 的模态会话（那正是被盖住 + 全 App 卡死的根因）
        #expect(NSApp.modalWindow == nil)
        // 无风险项时回车执行卸载（保持既有手感），但「取消」按钮不得吃回车
        #expect(sheet.defaultButtonCell?.title == "仅卸载应用")
        // 取消只在第二位：必须保留 Esc 退路，否则弹窗出现后只能靠鼠标
        #expect(button(titled: "取消", in: sheet)?.keyEquivalent == "\u{1b}")

        // 点取消：回调 1，且 sheet 收起（窗口可以继续用，不是死锁）
        let cancelButton = try #require(button(titled: "取消", in: sheet))
        cancelButton.performClick(nil)
        pump(0.3)

        #expect(chosen == 1)
        #expect(window.attachedSheet == nil)
    }

    /// 点安全项后窗口必须能继续响应（能再次关闭 / 能再开一次确认框），
    /// 不能像 runModal 那样留下一个吃掉所有事件的模态会话。
    @Test func windowStaysInteractiveAfterDismissal() throws {
        _ = NSApplication.shared
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LayoutStore(directory: dir)
        let app = makeApp("dev.test.app", name: "演示应用", bundleId: "dev.test.app")
        let model = UninstallModel(app: app, layoutStore: store, isRunningCheck: { _ in false })
        model.phase = .ready

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 620),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.level = LaunchpadWindowController.overlayChildWindowLevel
        window.makeKeyAndOrderFront(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.orderOut(nil)
        }

        var first: Int?
        ConfirmationSheet.present(
            title: "确认卸载「演示应用」？",
            message: "…",
            actions: [.init(title: "取消", isSafeDefault: true), .init(title: "仍要卸载（含风险项）", isDestructive: true)],
            on: window
        ) { first = $0 }

        var waited = 0.0
        while window.attachedSheet == nil, waited < 2.0 {
            pump(0.02)
            waited += 0.02
        }
        let sheet = try #require(window.attachedSheet)
        // 有风险项时默认按钮必须是「取消」
        #expect(sheet.defaultButtonCell?.title == "取消")
        let destructive = try #require(button(titled: "仍要卸载（含风险项）", in: sheet))
        #expect(destructive.keyEquivalent != "\r", "破坏性按钮不能绑回车")
        #expect(destructive.keyEquivalent != "\u{1b}", "破坏性按钮不能绑 Esc")
        destructive.performClick(nil)
        pump(0.3)
        #expect(first == 1)
        #expect(window.attachedSheet == nil)

        // 没有任何残留模态会话：窗口仍能接收新的 sheet
        #expect(NSApp.modalWindow == nil)
        ConfirmationSheet.present(
            title: "再次确认",
            message: "…",
            actions: [.init(title: "好")],
            on: window
        ) { _ in }
        waited = 0.0
        while window.attachedSheet == nil, waited < 2.0 {
            pump(0.02)
            waited += 0.02
        }
        #expect(window.attachedSheet != nil, "关闭第一张 sheet 后必须还能再次呈现")
    }
}

// MARK: - 确认框内容与按钮语义（纯逻辑，不开窗）

@MainActor
struct UninstallConfirmationContentTests {

    private func summary(
        itemCount: Int = 0,
        userFiles: [String] = [],
        speculative: [String] = [],
        admin: Int = 0,
        running: Bool = false
    ) -> UninstallModel.RemovalSummary {
        UninstallModel.RemovalSummary(
            appName: "演示应用",
            appPath: "/Applications/演示应用.app",
            itemCount: itemCount,
            userFilePaths: userFiles,
            speculativePaths: speculative,
            requiresAdminCount: admin,
            estimatedBytes: 1_700_000,
            isAppRunning: running
        )
    }

    /// 「仅卸载应用」状态（用户截图那一步）：回车直接卸载，取消排在第二位且不吃回车。
    @Test func plainRemovalDefaultsToRemoveButKeepsCancelOffEnter() {
        let presentation = UninstallConfirmation.make(
            for: summary(),
            isLowerBound: false,
            removeTitle: "仅卸载应用"
        )
        #expect(presentation.decisions == [.remove, .cancel])
        #expect(presentation.actions.map(\.title) == ["仅卸载应用", "取消"])
        #expect(presentation.actions[0].isDestructive == false)
        #expect(presentation.actions[1].isSafeDefault)
        #expect(presentation.style == .warning)
    }

    /// 含个人文件：默认按钮必须是取消（回车不得删个人文件）。
    @Test func userFilesMakeCancelTheDefault() {
        let presentation = UninstallConfirmation.make(
            for: summary(itemCount: 3, userFiles: ["~/Documents/演示.docx"]),
            isLowerBound: false,
            removeTitle: "移除 3 项并卸载"
        )
        #expect(presentation.defaultDecision == .cancel)
        #expect(presentation.decisions == [.cancel, .remove])
        #expect(presentation.style == .critical)
    }

    /// 应用运行中：三选一，默认取消，强杀单独一项。
    @Test func runningAppOffersQuitChoicesWithCancelFirst() {
        let presentation = UninstallConfirmation.make(
            for: summary(itemCount: 1, running: true),
            isLowerBound: true,
            removeTitle: "移除 1 项并卸载"
        )
        #expect(presentation.defaultDecision == .cancel)
        #expect(presentation.decisions == [.cancel, .quitThenRemove, .forceQuitThenRemove])
        #expect(presentation.message.contains("正在运行"))
    }

    /// 体积是下限时必须写明「至少」，不能把未知大小说成确定值。
    @Test func lowerBoundBytesAreLabelled() {
        let presentation = UninstallConfirmation.make(
            for: summary(),
            isLowerBound: true,
            removeTitle: "仅卸载应用"
        )
        #expect(presentation.message.contains("至少"))
    }
}
