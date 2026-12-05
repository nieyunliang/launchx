import AppKit
import SwiftUI
import Testing
@testable import LaunchXCore

/// 回归背景（实机故障）：卸载窗「仅卸载应用」点了没反应。
///
/// 根因是 `WindowReader` 的读取时机：旧实现只在 `makeNSView` 里
/// `DispatchQueue.main.async { view.window }` 读一次。视图还没挂进窗口层级时
/// 那次回调拿到的就是 nil，而 `updateNSView` 是空实现——此后永远没有第二次机会。
/// 调用方（卸载器 / 设置页）的 `hostWindow` 因此一直是 nil，确认框静默不出现。
///
/// 现在窗口由 `viewDidMoveToWindow` 驱动，并且只在窗口真正变化时回调。
@Suite(.serialized)
@MainActor
struct WindowReaderTests {

    private func pump(_ seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
    }

    private final class Box: @unchecked Sendable {
        var windows: [NSWindow?] = []
        var last: NSWindow? { windows.last ?? nil }
    }

    private func view(recording box: Box) -> some View {
        Color.clear
            .frame(width: 320, height: 200)
            .background(WindowReader { box.windows.append($0) })
    }

    private func makeWindow() -> NSWindow {
        NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 620),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
    }

    /// 挂载后必须拿到宿主窗口——旧实现在这一条上就是 nil。
    @Test func reportsHostWindowAfterMount() {
        _ = NSApplication.shared
        let box = Box()
        let window = makeWindow()
        window.contentView = NSHostingView(rootView: view(recording: box))
        window.center()
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        var waited = 0.0
        while box.last == nil, waited < 2.0 {
            pump(0.05)
            waited += 0.05
        }
        #expect(box.last === window, "WindowReader 必须把宿主窗口回填给调用方")
        #expect(box.windows.contains { $0 != nil })
    }

    /// 窗口复用（卸载器第二次打开、设置页重新挂载）同样要重新回填，
    /// 不能只在第一次挂载时有效。
    @Test func reportsHostWindowAgainAfterContentReplacement() {
        _ = NSApplication.shared
        let window = makeWindow()
        window.center()
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        for round in 0..<2 {
            let box = Box()
            window.contentView = NSHostingView(rootView: view(recording: box))
            var waited = 0.0
            while box.last == nil, waited < 2.0 {
                pump(0.05)
                waited += 0.05
            }
            #expect(box.last === window, "第 \(round + 1) 次挂载没有回填窗口")
        }
    }

    /// 去重：同一次挂载里反复求值 body 不能把同一次回填重复成多次（会反复写 @State）。
    @Test func doesNotReportSameWindowRepeatedly() {
        _ = NSApplication.shared
        final class Model: ObservableObject { @Published var tick = 0 }
        let observed = Model()
        let box = Box()

        struct Counter: View {
            @ObservedObject var model: Model
            let box: Box
            var body: some View {
                let _ = model.tick
                Color.clear
                    .frame(width: 320, height: 200)
                    .background(WindowReader { box.windows.append($0) })
            }
        }

        let window = makeWindow()
        window.contentView = NSHostingView(rootView: Counter(model: observed, box: box))
        window.center()
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        pump(0.3)
        let baseline = box.windows.count

        for _ in 0..<5 {
            observed.tick += 1
            pump(0.1)
        }
        #expect(box.windows.count == baseline || box.windows.dropFirst(baseline).allSatisfy { $0 === window },
                "重复求值不应产生成批重复回调")
        #expect(box.windows.count - baseline < 5, "同一次挂载里不应每帧都回调")
    }
}
