import AppKit
import SwiftUI
import Testing
@testable import LaunchXCore

// MARK: - 页内短行对齐回归

/// 回归背景：页内条目按列数行优先切行，页容量只是「最多几项」的上限。`store.json`
/// 重新载入（升级 / 手改 / 导入 / 改密度后恢复旧页）后，页可以停在任意一行，末行
/// 常常不满。此时 `PageGridView` 的行容器若在页宽里居中，短行会整体右移半格，
/// 最后一排图标与上面各排错列（实测 5 排 7 列、最后一排 6 个居中 = 错位）。
///
/// 这里把真实 `PageGridView` 挂进窗口，借 AppCell 自带的 frame 上报（`pageSpace`
/// 坐标，橡皮筋框选在用）读每格的实际落位，断言：每行第一格与第一行左对齐、
/// 同一列上下严格对齐。
@MainActor
struct GridRowAlignmentTests {

    /// 7 列 × 5 行的页容纳 35 项，这里只放 34 项：4 个满行 + 1 个 6 项的短行。
    private static let columns = 7
    private static let itemCount = 34
    private static let areaSize = CGSize(width: 1511, height: 1406)

    /// UI 测试目标不依赖 LaunchXTestSupport，这里只造必需的 AppRecord。
    private static func makeApp(_ id: String) -> AppRecord {
        AppRecord(
            id: id, name: id, bundleName: id, bundleId: id, version: "1.0",
            path: "/Applications/\(id).app", category: nil
        )
    }

    private func tempDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("LaunchXGridAlignment-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func shortLastRowStaysLeftAlignedWithFullRows() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LayoutStore(directory: dir)
        let model = LaunchpadModel(store: store)
        let ids = (0..<Self.itemCount).map { "app\(String(format: "%02d", $0))" }
        store.updateLayout { layout in
            for id in ids {
                layout.apps[id] = Self.makeApp(id)
            }
            layout.pages = [PageRecord(items: ids.map { .app(id: $0) })]
        }
        let metrics = GridMetrics.compute(areaSize: Self.areaSize, density: model.density)
        let box = FrameBox()

        let hosting = NSHostingView(
            rootView: FrameReadingPage(model: model, metrics: metrics, box: box)
        )
        hosting.frame = NSRect(origin: .zero, size: Self.areaSize)
        let window = NSWindow(
            contentRect: hosting.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }

        // 帧上报要过一次 SwiftUI 更新回合才到齐：最多等 2 秒
        let deadline = Date().addingTimeInterval(2)
        while box.frames.count < Self.itemCount, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        let frames = box.frames
        try #require(frames.count == Self.itemCount, "只上报到 \(frames.count)/\(Self.itemCount) 格")

        // 按行分组（同一行 y 相同）：行内按 x 升序，行间按 y 升序
        var rows: [[CGRect]] = []
        for id in ids {
            let rect = try #require(frames[id], "缺少 \(id) 的 frame")
            if let index = rows.firstIndex(where: { abs($0[0].minY - rect.minY) < 1 }) {
                rows[index].append(rect)
            } else {
                rows.append([rect])
            }
        }
        rows = rows.map { $0.sorted { $0.minX < $1.minX } }.sorted { $0[0].minY < $1[0].minY }

        #expect(rows.count == 5, "期望 5 行，实际 \(rows.count) 行")
        #expect(rows.last?.count == 6, "末行应为 6 格，实际 \(rows.last?.count ?? 0)")
        try #require(rows.count == 5 && rows.last?.count == 6)

        // 1) 每行左边界都与第一行一致（不满的行不能被居中右移）
        let firstLeft = rows[0][0].minX
        for (index, row) in rows.enumerated() {
            #expect(
                abs(row[0].minX - firstLeft) < 0.5,
                "第 \(index + 1) 行左边界 \(row[0].minX) ≠ 第一行 \(firstLeft)（短行被居中）"
            )
        }

        // 2) 同一列上下严格对齐（列位 = 首列 + 列号 × 格宽，列间距为 0）
        for (rowIndex, row) in rows.enumerated() {
            for (column, rect) in row.enumerated() {
                let expected = firstLeft + CGFloat(column) * metrics.cellWidth
                #expect(
                    abs(rect.minX - expected) < 0.5,
                    "第 \(rowIndex + 1) 行第 \(column + 1) 列 x=\(rect.minX)，期望 \(expected)"
                )
            }
        }
    }
}

/// 测试可读的帧上报盒子（`onPreferenceChange` 只对子视图生效，根视图自己读不到）。
@MainActor
final class FrameBox {
    private(set) var frames: [String: CGRect] = [:]
    func update(_ new: [String: CGRect]) { frames = new }
}

/// 真实 `PageGridView` + 帧上报读取：帧上报开关由 `PagedGridArea` 在生产路径打开，
/// 这里按同样方式打开，坐标空间同为 `pageSpace`。
private struct FrameReadingPage: View {
    let model: LaunchpadModel
    let metrics: GridMetrics
    let box: FrameBox

    var body: some View {
        PageGridView(pageIndex: 0)
            .environment(model)
            .environment(\.gridMetrics, metrics)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .environment(\.itemFrameReportingEnabled, true)
            .onPreferenceChange(ItemFramePreferenceKey.self) { frames in
                MainActor.assumeIsolated { box.update(frames) }
            }
    }
}
