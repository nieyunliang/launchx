import Foundation

/// 路径与目录的包含关系判定（**唯一实现**）。
///
/// 必须按目录边界比较：`/Applications2/Foo.app` 不属于 `/Applications`。
/// 直接用 `path.hasPrefix(directory + "/")` 在两种情况下会错：
/// - 来源目录本身以 `/` 结尾（`/Volumes/X/` → 拼出 `//`）；
/// - 来源是根目录 `/`（拼出 `//`，任何真实路径都匹配不上）。
/// 设置页的来源影响统计与 `SyncEngine` 的「目录读不到」保护都依赖同一套边界语义，
/// 因此收敛到这里（评审 S6）。
enum PathBoundary {

    /// `path` 是否位于 `directory` 之下（等于目录本身也算）。
    ///
    /// 空路径一律返回 false；目录为 `/` 时任何绝对路径都算在它下面。
    static func isInside(_ path: String, directory: String) -> Bool {
        guard !path.isEmpty else { return false }
        var root = directory
        while root.count > 1, root.hasSuffix("/") {
            root.removeLast()
        }
        if root == "/" {
            return path.hasPrefix("/")
        }
        guard !root.isEmpty else { return false }
        return path == root || path.hasPrefix(root + "/")
    }

    /// `path` 是否落在任一目录下（空串目录忽略）。
    static func isInsideAny(_ path: String, directories: [String]) -> Bool {
        directories.contains { !$0.isEmpty && isInside(path, directory: $0) }
    }
}
