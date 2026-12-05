import AppKit
import SwiftUI

/// 取宿主 NSWindow：SwiftUI 没有"当前窗口"的环境值，用零尺寸 NSView 桥接。
///
/// 设置页 / 卸载器需要窗口对象才能把确认框以 sheet 附着上去（评审 S1）。
///
/// 读取时机是这个类型唯一容易写错的地方：`makeNSView` 执行时视图还没挂进窗口层级，
/// 在那里读一次 `view.window`（哪怕延后一个 tick）拿到的仍是 nil，而且之后没有任何
/// 重试机会——调用方的 `hostWindow` 会永远是 nil，确认框根本不出现，界面表现就是
/// 「点卸载按钮没反应」（本次实机故障）。所以窗口由 `viewDidMoveToWindow` 驱动：
/// 真正挂上窗口、被换到另一个窗口、被摘除时各回调一次，之后还随 `updateNSView` 复核。
struct WindowReader: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = HostWindowProbeView()
        view.onWindowChange = onWindow
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        // 视图重建会带来新的闭包（例如宿主窗口的 @State 换了存储位置）；
        // 顺手再复核一次窗口，覆盖「挂载时窗口还没就绪」的时序。
        guard let probe = nsView as? HostWindowProbeView else { return }
        probe.onWindowChange = onWindow
        probe.scheduleReport()
    }
}

/// 宿主窗口探测器：只在窗口真正变化时回调。
///
/// 去重是必要的：`updateNSView` 会在每次 body 求值时被调用，无脑回调会让
/// 调用方反复写 `@State`，在 SwiftUI 更新环里来回触发。
private final class HostWindowProbeView: NSView {
    var onWindowChange: ((NSWindow?) -> Void)?
    private var lastReportedWindow: NSWindow?
    private var isReportScheduled = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        scheduleReport()
    }

    /// 下一轮 runloop 再回调：回调实现通常是 `hostWindow = $0`，在布局过程中同步写
    /// `@State` 会触发「Modifying state during view update」。
    ///
    /// 用 `RunLoop.perform`（common modes）而不是 `DispatchQueue.main.async`：
    /// 前者在事件跟踪/模态循环里同样会被服务，不会因为窗口刚弹出、面板正在做入场
    /// 动画就把回填拖到几百毫秒之后——那段时间里点「卸载」正是本次故障的形态。
    func scheduleReport() {
        guard !isReportScheduled else { return }
        isReportScheduled = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isReportScheduled = false
                let window = self.window
                guard window !== self.lastReportedWindow else { return }
                self.lastReportedWindow = window
                self.onWindowChange?(window)
            }
        }
    }
}

/// 破坏性操作确认框的统一实现：**一律以 sheet 附着在调用方窗口上**。
///
/// 为什么不用 `NSAlert.runModal()`：启动台面板在屏时，面板自身是 `.statusBar`（25 层）、
/// 从面板打开的子窗口（设置 / 整理布局 / 卸载）被抬到 `statusBar + 1`（26 层），
/// 而 `runModal()` 的弹窗被 AppKit 固定在 modalPanel（8 层）——弹窗被父窗口和全屏面板
/// 完全盖住，同时主线程进入模态会话：用户看不到弹窗、也点不到，父窗口和面板都不再响应，
/// 整个 App 表现为卡死（评审 S1 在设置页实测；卸载器上同样复现）。
/// sheet 是父窗口的子窗口，层级始终跟随父窗口，永远显示在它之上，且不启动模态会话。
///
/// 关于默认按钮：`NSAlert` 的第一个按钮是默认（回车）按钮，因此**安全项必须排在首位**；
/// 破坏性按钮显式解绑所有快捷键（`keyEquivalent = ""`），回车不会执行破坏动作。
/// 调用方传入的 `Action.isSafeDefault` 只用于标记「哪个算取消」，返回下标由调用方映射意图。
@MainActor
enum ConfirmationSheet {

    /// 一个可选动作。顺序即回调下标顺序，第一项是默认按钮。
    struct Action: Equatable {
        let title: String
        var isDestructive: Bool = false
        /// 是否等价于「取消 / 保持现状」的安全项。不改变按钮顺序，
        /// 只用于让 Esc 与「未知响应」都回落到它（见 `present`）。
        var isSafeDefault: Bool = false

        init(title: String, isDestructive: Bool = false, isSafeDefault: Bool = false) {
            self.title = title
            self.isDestructive = isDestructive
            self.isSafeDefault = isSafeDefault
        }
    }

    /// 以 sheet 呈现确认框。
    ///
    /// - Parameters:
    ///   - actions: 至少一项；**第一项是默认（回车）按钮**。
    ///   - completion: 被点按动作的下标；窗口不可用 / 已有 sheet / 非预期响应（如 Esc）
    ///     统一回传 `nil`，调用方必须按「取消」处理。
    static func present(
        title: String,
        message: String,
        style: NSAlert.Style = .warning,
        actions: [Action],
        on window: NSWindow?,
        completion: @escaping (Int?) -> Void
    ) {
        guard !actions.isEmpty else {
            completion(nil)
            return
        }
        // 只有「仍在前台且没有挂着 sheet」的窗口能作为附着点。
        // 没有可用宿主时宁可放弃这次破坏性操作，也不要重新掉回被盖住的 runModal。
        guard let host = window ?? NSApp.keyWindow ?? NSApp.mainWindow,
              host.isVisible,
              host.attachedSheet == nil
        else {
            completion(nil)
            return
        }

        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = message
        for (index, action) in actions.enumerated() {
            let button = alert.addButton(withTitle: action.title)
            button.hasDestructiveAction = action.isDestructive
            if index == 0 {
                // 默认按钮吃回车
                button.keyEquivalent = "\r"
            } else if action.isSafeDefault {
                // 安全项在非首位时接管 Esc：用户永远有一条「按 Esc 退出」的退路，
                // 否则弹窗一旦出现就只能用鼠标（正是「关不掉」体验的来源）。
                button.keyEquivalent = "\u{1b}"
            } else {
                // 其余按钮全部解绑，杜绝「回车顺手执行破坏动作」。
                button.keyEquivalent = ""
            }
        }
        alert.beginSheetModal(for: host) { response in
            completion(actions.indices.first {
                NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + $0) == response
            })
        }
    }

    /// 设置页的确认框（内容来自 `PreferencesModel.confirmation(for:)`）。
    ///
    /// 按钮顺序是「取消 / 破坏动作」：破坏性操作不该被回车直接执行（评审 S5）。
    static func present(
        _ confirmation: PreferencesModel.SettingsConfirmation,
        on window: NSWindow?,
        completion: @escaping (Bool) -> Void
    ) {
        present(
            title: confirmation.title,
            message: confirmation.message,
            actions: [
                Action(title: "取消", isSafeDefault: true),
                Action(title: confirmation.confirmTitle, isDestructive: true),
            ],
            on: window
        ) { index in
            // 只有第二个按钮才算确认；Esc / 未知响应一律按取消。
            completion(index == 1)
        }
    }
}
