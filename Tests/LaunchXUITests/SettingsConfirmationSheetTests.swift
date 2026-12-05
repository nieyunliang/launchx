import AppKit
import Foundation
import Testing
@testable import LaunchXCore
import LaunchXTestSupport

// MARK: - 设置页确认框：必须是 sheet，不能被高层级窗口盖住（S1 / S5）

@Suite(.serialized)
@MainActor
struct SettingsConfirmationSheetTests {

    private func tempDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("LaunchXSheet-\(UUID().uuidString)", isDirectory: true)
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

    /// 面板在屏时设置窗处于 statusBar + 1 层。确认框必须作为 sheet 显示在它之上，
    /// 且**不能**进入 runModal 的模态会话（那会被父窗口与全屏面板盖住）。
    @Test func confirmationPresentsAsSheetAboveChildWindow() throws {
        _ = NSApplication.shared
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LayoutStore(directory: dir)
        let prefs = PreferencesModel(store: store, gestureHardwareAvailable: { false })
        _ = try #require(store.state.layout.pages.first)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 540),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "LaunchX 设置（测试）"
        window.level = LaunchpadWindowController.overlayChildWindowLevel
        window.center()
        window.makeKeyAndOrderFront(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.orderOut(nil)
        }

        var confirmed: Bool?
        ConfirmationSheet.present(prefs.confirmation(for: .restoreLayout), on: window) { confirmed = $0 }

        var waited = 0.0
        while window.attachedSheet == nil, waited < 2.0 {
            pump(0.02)
            waited += 0.02
        }

        let sheet = try #require(window.attachedSheet)
        // sheet 是父窗口的子窗口：层级不低于父窗（父窗已是 statusBar + 1，故也在全屏面板之上）
        #expect(sheet.level.rawValue >= window.level.rawValue)
        // 不能是 runModal 的模态会话（那正是被盖住的根因）
        #expect(NSApp.modalWindow == nil)
        // 默认按钮必须是「取消」：回车不得执行破坏动作
        #expect(sheet.defaultButtonCell?.title == "取消")

        // 点「取消」：回调必须是 false（不执行恢复默认布局）
        let cancelButton = try #require(button(titled: "取消", in: sheet))
        cancelButton.performClick(nil)
        pump(0.2)

        #expect(confirmed == false)
        #expect(window.attachedSheet == nil)
    }
}
