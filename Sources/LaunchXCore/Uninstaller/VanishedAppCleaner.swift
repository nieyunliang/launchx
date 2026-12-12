import Foundation

/// 已卸载应用的自动收尾：注销 LaunchServices 记录 + 清理残留文件。
///
/// 为什么需要它：用户在 Finder 里删掉应用、或在 DMG 里直接运行后丢弃，LaunchX
/// 的卸载器根本没有参与，于是两样东西留了下来：
/// 1. LaunchServices 里指向已删除 bundle 的注册项 → Finder 里的「幽灵应用」；
/// 2. `~/Library` 下的缓存 / 容器 / 偏好设置 → 磁盘上的残留。
///
/// 扫描确认应用**确实已从磁盘消失**之后（见 `SyncEngine.isConfirmedVanished`），
/// 这条收尾路径自动跑，不需要用户重启、手动重扫或打开卸载器。
///
/// 安全边界（比交互式卸载更保守）：
/// - 只清理**精确归因**项（bundleId 派生的路径），不碰名称模糊匹配的东西——
///   没有用户在清单上逐个确认，同名误删是不可接受的；
/// - 用户数据类目（`~/Documents`、`~/Downloads`）与系统级自启项一律不碰；
/// - 删除走系统回收站，用户仍可恢复；
/// - 全部尽力而为：任何一步失败都只记录，不影响布局清理。
public enum VanishedAppCleaner {

    /// 一次自动收尾的结果。
    public struct Outcome: Sendable, Equatable {
        /// 已注销的 LaunchServices 路径数。
        public let unregisteredPaths: Int
        /// 已移入废纸篓的残留项数。
        public let trashedCount: Int
        /// 残留项总字节数（能统计到的部分）。
        public let trashedBytes: Int64
        /// 失败项（路径 + 原因），供诊断与提示。
        public let failures: [String]

        public init(
            unregisteredPaths: Int = 0,
            trashedCount: Int = 0,
            trashedBytes: Int64 = 0,
            failures: [String] = []
        ) {
            self.unregisteredPaths = unregisteredPaths
            self.trashedCount = trashedCount
            self.trashedBytes = trashedBytes
            self.failures = failures
        }

        public var didAnything: Bool {
            unregisteredPaths > 0 || trashedCount > 0
        }
    }

    /// 自动清理时**允许**的类目：全部由 bundleId 精确派生，不含名称模糊匹配。
    ///
    /// 刻意排除：
    /// - `.userFiles`（个人文档，名称匹配）；
    /// - `.launchItems`（系统级自启项，需要管理员权限且影响系统状态）；
    /// - `.aliasFile`（替身可能指向用户别的副本）。
    static let autoCleanupCategories: Set<UninstallCategory> = [
        .caches,
        .applicationSupport,
        .containers,
        .groupContainers,
        .applicationFiles,
        .otherFiles,
        .webKitData,
        .httpStorage,
        .savedState,
        .applicationScripts,
        .sandbox,
    ]

    /// 对一条已确认消失的应用记录做收尾。
    ///
    /// - Parameters:
    ///   - app: 已从磁盘消失的记录（`path` 是它原来的位置）。
    ///   - home: 用户主目录（测试可注入）。
    ///   - unregister: LaunchServices 注销实现（测试可注入）。
    ///   - trash: 移入废纸篓实现（测试可注入）。
    public static func clean(
        app: AppRecord,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default,
        unregister: (String, String?) -> LaunchServicesCleaner.Outcome = { path, bundleID in
            LaunchServicesCleaner.unregister(appPath: path, bundleID: bundleID)
        },
        trash: UninstallEngine.TrashHandler = UninstallEngine.systemTrash
    ) async -> Outcome {
        var failures: [String] = []

        // 1) LaunchServices：按真实登记路径注销（含 DMG 卷路径）。
        //    即使 app.path 已经不存在，这一步也必须跑——幽灵记录正是这么留下的。
        let ls = unregister(app.path, app.bundleId)
        failures.append(contentsOf: ls.failed.map { "\($0.path)：\($0.error)" })

        // 2) 残留文件：只取精确归因项。
        //    应用本体已不在，扫描器仍能按 bundleId 推出候选路径（纯路径推导，不依赖本体）。
        let candidates = UninstallScanner
            .scanPaths(app: app, home: home, fileManager: fileManager)
            .filter { autoCleanupCategories.contains($0.category) && !$0.isSpeculative }
            .filter { !$0.requiresAdmin }
            .filter { UninstallEngine.isSafeToTrash($0.url, home: home) }
            .filter { fileManager.fileExists(atPath: $0.url.path) }

        var trashedCount = 0
        var trashedBytes: Int64 = 0
        if !candidates.isEmpty {
            let result = await UninstallEngine.remove(
                items: candidates,
                home: home,
                trash: trash,
                onEvent: { _ in }
            )
            trashedCount = result.trashed
            trashedBytes = candidates
                .filter { result.trashedPaths.contains($0.url.path) }
                .compactMap { UninstallScanner.size(of: $0.url, fileManager: fileManager) }
                .reduce(0, +)
            failures.append(contentsOf: result.failed.map { "\($0.path)：\($0.error)" })
        }

        return Outcome(
            unregisteredPaths: ls.attemptedPaths.count,
            trashedCount: trashedCount,
            trashedBytes: trashedBytes,
            failures: failures
        )
    }
}
