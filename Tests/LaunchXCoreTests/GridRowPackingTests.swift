import Foundation
import Testing
@testable import LaunchXCore

// MARK: - 页内行切分（GridDensity.rows）

/// 行切分只由列数决定：每行最多 `columns` 项、末行可以是短行。
/// 页容量（`capacity`）只约束「一页最多几项」，不能当成每行宽度——
/// 重新载入的页可以停在任意一行。
struct GridRowPackingTests {

    @Test func fullPagePacksIntoFullRows() {
        let density = GridDensity(columns: 7, rows: 5)
        let rows = density.rows(from: Array(0..<35))
        #expect(rows.count == 5)
        #expect(rows.allSatisfy { $0.count == 7 })
    }

    @Test func partialPageKeepsShortLastRowInsteadOfReflowing() {
        let density = GridDensity(columns: 7, rows: 5)
        let rows = density.rows(from: Array(0..<34))
        #expect(rows.count == 5)
        #expect(rows.dropLast().allSatisfy { $0.count == 7 })
        #expect(rows.last == [28, 29, 30, 31, 32, 33])
    }

    @Test func pageStoppedMidwayKeepsEarlierRowsFull() {
        // store.json 手改 / 导入 / 升级后恢复：一页只写了 23 项，前面各行仍然满列
        let rows = GridDensity(columns: 7, rows: 5).rows(from: Array(0..<23))
        #expect(rows.map(\.count) == [7, 7, 7, 2])
    }

    @Test func densityWithWiderColumnsRedistributesRows() {
        let rows = GridDensity(columns: 10, rows: 5).rows(from: Array(0..<34))
        #expect(rows.map(\.count) == [10, 10, 10, 4])
    }

    @Test func emptyPageHasNoRows() {
        #expect(GridDensity(columns: 7, rows: 5).rows(from: [Int]()).isEmpty)
    }
}
