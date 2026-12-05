import Foundation
import Testing
@testable import LaunchXCore
import LaunchXTestSupport

// MARK: - LaunchServices 注销（卸载后 Finder 残留空白图标的根因）

/// 卸载 Paseo 后 Finder 里仍能看到一个名字还在、图标是通用空白文档的残留项：
/// 应用本体已进废纸篓，但 LaunchServices 仍登记着指向已删除 bundle 的路径。
/// 这些用例锁住「注销」这条收尾路径。
struct LaunchServicesCleanerTests {

    private enum StubError: Error, Sendable {
        case failed
    }

    @Test func registrationPathsIncludesBundleAndEmbeddedHelpers() {
        // 不访问磁盘：即使 bundle 已不存在也要能推导出当年登记的路径。
        let path = LaunchServicesCleaner.registrationPaths(
            forAppAt: "/Applications/Paseo.app"
        )
        #expect(path.first == "/Applications/Paseo.app")
    }

    @Test func registrationPathsRejectsNonAppPaths() {
        #expect(LaunchServicesCleaner.registrationPaths(forAppAt: "").isEmpty)
        #expect(LaunchServicesCleaner.registrationPaths(forAppAt: "relative/Paseo.app").isEmpty)
        #expect(LaunchServicesCleaner.registrationPaths(forAppAt: "/Users/x/notes.txt").isEmpty)
    }

    @Test func unregisterUsesLsregisterDashUForEveryPath() throws {
        let invoked = Locked<[(tool: URL, args: [String])]>([])
        let outcome = LaunchServicesCleaner.unregister(
            appPath: "/Applications/Paseo.app",
            registrarExists: { _ in true },
            run: { tool, args in invoked.withLock { $0.append((tool, args)) } }
        )
        let calls = invoked.withLock { $0 }

        #expect(!outcome.attemptedPaths.isEmpty)
        #expect(outcome.failed.isEmpty)
        #expect(calls.count == outcome.attemptedPaths.count)
        #expect(calls.allSatisfy { $0.args.first == "-u" })
        // 必须注销的是应用原路径，而不是废纸篓里的新路径。
        #expect(calls.contains { $0.args.last == "/Applications/Paseo.app" })
        #expect(outcome.attemptedPaths.contains("/Applications/Paseo.app"))
    }

    @Test func unregisterReportsFailuresWithoutThrowing() {
        // 注销失败不能中断卸载：文件已经进废纸篓了，只作为可修复信息回报。
        let outcome = LaunchServicesCleaner.unregister(
            appPath: "/Applications/Paseo.app",
            registrarExists: { _ in true },
            run: { _, _ in throw StubError.failed }
        )
        #expect(!outcome.attemptedPaths.isEmpty)
        #expect(outcome.failed.count == outcome.attemptedPaths.count)
        #expect(outcome.summary.contains("未能注销"))
    }

    @Test func unregisterSkipsWhenRegistrarMissing() {
        let invoked = Locked<Int>(0)
        let outcome = LaunchServicesCleaner.unregister(
            appPath: "/Applications/Paseo.app",
            registrarExists: { _ in false },
            run: { _, _ in invoked.withLock { $0 += 1 } }
        )
        #expect(invoked.withLock { $0 } == 0)
        #expect(outcome.attemptedPaths.isEmpty)
        #expect(outcome.failed.isEmpty)
    }

    @Test func unregisterOutcomeSummaryDistinguishesSuccess() {
        let ok = LaunchServicesCleaner.unregister(
            appPath: "/Applications/Paseo.app",
            registrarExists: { _ in true },
            run: { _, _ in }
        )
        #expect(ok.summary.contains("已清除"))
    }
}

// MARK: - 卸载模型：迁出应用后触发注销

@MainActor
struct UninstallModelLaunchServicesTests {

    private func makeHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("LaunchXLS-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent("Library/Caches/sh.paseo.desktop", isDirectory: true),
            withIntermediateDirectories: true
        )
        return home
    }

    private func makeApp(_ id: String = "sh.paseo.desktop") -> AppRecord {
        AppRecord(
            id: id,
            name: "Paseo",
            bundleName: "Paseo",
            bundleId: id,
            version: "0.18.2",
            path: "/Applications/Paseo.app",
            category: nil
        )
    }

    /// 等待删除流程走完（不用固定超时把「机器忙」当成功能坏）。
    private func waitForFinish(_ model: UninstallModel) async throws {
        for _ in 0..<100 where !model.hasFinished {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(model.hasFinished)
    }

    private func makeModel(
        unregister: @escaping @Sendable (String) -> LaunchServicesCleaner.Outcome
    ) throws -> (UninstallModel, URL, URL) {
        let home = try makeHome()
        let store = FileManager.default.temporaryDirectory
            .appendingPathComponent("LaunchXLSStore-\(UUID().uuidString)", isDirectory: true)
        let model = UninstallModel(
            app: makeApp(),
            layoutStore: LayoutStore(directory: store),
            homeDirectory: home,
            fullDiskAccessCheck: { _ in .granted },
            appTrashHandler: { _ in URL(fileURLWithPath: "/tmp/.Trash/Paseo.app") },
            isRunningCheck: { _ in false },
            launchServicesUnregister: unregister
        )
        return (model, home, store)
    }

    @Test func successfulRemovalUnregistersLaunchServicesForOriginalPath() async throws {
        let recorded = Locked<[String]>([])
        let (model, home, store) = try makeModel { path in
            recorded.withLock { $0.append(path) }
            return LaunchServicesCleaner.Outcome(attemptedPaths: [path], failed: [])
        }
        defer {
            try? FileManager.default.removeItem(at: home)
            try? FileManager.default.removeItem(at: store)
        }

        model.startScan()
        for _ in 0..<100 where model.phase != .ready {
            try await Task.sleep(for: .milliseconds(30))
        }
        model.removeChecked()
        try await waitForFinish(model)

        // 注销用的是应用原路径，而不是废纸篓路径。
        #expect(recorded.withLock { $0 } == ["/Applications/Paseo.app"])
        #expect(model.report?.launchServices?.attemptedCount == 1)
        #expect(model.reportText.contains("系统记录"))
    }

    /// 应用本体没能移走时不应注销：它还在磁盘上，注销会让 Finder 找不到它。
    @Test func failedAppRemovalDoesNotUnregister() async throws {
        let home = try makeHome()
        let store = FileManager.default.temporaryDirectory
            .appendingPathComponent("LaunchXLSStore-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: home)
            try? FileManager.default.removeItem(at: store)
        }

        let calls = Locked<Int>(0)
        let model = UninstallModel(
            app: makeApp(),
            layoutStore: LayoutStore(directory: store),
            homeDirectory: home,
            fullDiskAccessCheck: { _ in .granted },
            appTrashHandler: { _ in throw FinderActionError.trashRejected("Paseo.app") },
            isRunningCheck: { _ in false },
            launchServicesUnregister: { path in
                calls.withLock { $0 += 1 }
                return LaunchServicesCleaner.Outcome(attemptedPaths: [path], failed: [])
            }
        )

        model.startScan()
        for _ in 0..<100 where model.phase != .ready {
            try await Task.sleep(for: .milliseconds(30))
        }
        model.removeChecked()
        try await waitForFinish(model)

        #expect(calls.withLock { $0 } == 0)
        #expect(model.report?.appMoved == false)
        #expect(model.report?.launchServices == nil)
    }
}

/// 极简线程安全盒子（测试内记录跨任务写入）。
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
