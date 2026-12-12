import Foundation
import Testing
@testable import LaunchXCore
import LaunchXTestSupport

// MARK: - 已卸载应用的自动清理

/// 用户在 Finder 里删掉应用、或在 DMG 里直接运行后丢弃时，LaunchX 的卸载器没有参与。
/// 旧行为是：布局里留下一个空白文档图标的格子，要等「第二次扫描」才移除——也就是
/// 用户必须重启或手动重扫。这组用例锁住「自己发现、自己复查、自己清理」这条路径。
struct VanishedAppCleanupTests {

    private func tempDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LaunchXVanished-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: 缺失判定

    @Test func confirmedVanishedOnlyWhenPathReallyGone() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let alive = dir.appendingPathComponent("Alive.app")
        try Data("x".utf8).write(to: alive)

        #expect(!SyncEngine.isConfirmedVanished(path: alive.path))
        #expect(SyncEngine.isConfirmedVanished(path: dir.appendingPathComponent("Gone.app").path))
    }

    @Test func confirmedVanishedRefusesUnreadableDirectory() {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let unreadable = dir.appendingPathComponent("Extern").path
        #expect(!SyncEngine.isConfirmedVanished(
            path: "\(unreadable)/Gone.app",
            underUnreadablePrefixes: [unreadable]
        ))
        #expect(SyncEngine.isConfirmedVanished(
            path: "\(unreadable)2/Gone.app",
            underUnreadablePrefixes: [unreadable]
        ))
    }

    @Test func unmountedVolumeIsKeptEvenWithoutScanDiagnostics() {
        var app = makeApp("gone")
        app.path = "/Volumes/LaunchX-\(UUID().uuidString)/Gone.app"
        #expect(!SyncEngine.isConfirmedVanished(
            path: app.path,
            underUnreadablePrefixes: ["/Volumes/OtherVolume"]
        ))

        var layout = LayoutSnapshot()
        app.missingScans = 1
        layout.apps[app.id] = app
        layout.pages = [PageRecord(items: [.app(id: app.id)])]
        let result = SyncEngine.merge(scanned: [], into: &layout, capacityPerPage: 35)
        #expect(result.removedAppIDs.isEmpty)
        #expect(layout.placedAppIDs == [app.id])
    }

    @Test func confirmedVanishedRejectsEmptyAndRelativePaths() {
        #expect(!SyncEngine.isConfirmedVanished(path: ""))
        #expect(!SyncEngine.isConfirmedVanished(path: "relative/Gone.app"))
    }

    // MARK: 扫描结果暴露待复查项

    @Test func firstMissReportsPendingRemoval() {
        var layout = LayoutSnapshot()
        register([makeApp("gone"), makeApp("kept")], into: &layout)
        layout.pages = [PageRecord(items: [.app(id: "gone"), .app(id: "kept")])]

        let result = SyncEngine.merge(scanned: [makeApp("kept")], into: &layout, capacityPerPage: 35)
        // 第一次缺失：不删，但必须告诉调用方「该复查了」。
        #expect(result.removedAppIDs.isEmpty)
        #expect(result.pendingRemovalIDs == ["gone"])
        #expect(layout.apps["gone"]?.missingScans == 1)
    }

    @Test func secondMissRemovesAndIsNoLongerPending() {
        var layout = LayoutSnapshot()
        register([makeApp("gone")], into: &layout)
        layout.pages = [PageRecord(items: [.app(id: "gone")])]

        _ = SyncEngine.merge(scanned: [], into: &layout, capacityPerPage: 35)
        let second = SyncEngine.merge(scanned: [], into: &layout, capacityPerPage: 35)
        #expect(second.removedAppIDs == ["gone"])
        #expect(second.pendingRemovalIDs.isEmpty)
    }

    @Test func unreadableDirectoryNeverBecomesPendingRemoval() {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let unmounted = dir.appendingPathComponent("UnmountedVolume", isDirectory: true)

        var app = makeApp("a")
        app.path = unmounted.appendingPathComponent("a.app").path
        var layout = LayoutSnapshot()
        layout.apps["a"] = app
        layout.pages = [PageRecord(items: [.app(id: "a")])]

        let result = SyncEngine.merge(
            scanned: [],
            into: &layout,
            capacityPerPage: 35,
            unreadablePrefixes: [unmounted.path]
        )
        #expect(result.pendingRemovalIDs.isEmpty)
        #expect(result.removedAppIDs.isEmpty)
        #expect(layout.apps["a"]?.missingScans == 0)
    }

    // MARK: LaunchServices 按真实登记路径注销

    @Test func registeredPathsParsesDumpBlocks() {
        // 真实 dump 的块结构：path 与 identifier 同块，块间用 --- 分隔。
        let dump = """
        ----------------------------------------------------------------
        bundle id:                  Foo (0x100)
        path:                       /Volumes/Foo/Foo.app (0x5c3c)
        identifier:                 com.example.foo
        ----------------------------------------------------------------
        bundle id:                  Bar (0x200)
        path:                       /Applications/Bar.app (0x6ab8)
        identifier:                 com.example.bar
        ----------------------------------------------------------------
        bundle id:                  Foo Helper (0x300)
        path:                       /Volumes/Foo/Foo.app/Contents/Frameworks/Foo Helper.app (0x7cd9)
        identifier:                 com.example.foo.helper
        ----------------------------------------------------------------
        """

        let paths = LaunchServicesCleaner.registeredPaths(
            forBundleID: "com.example.foo",
            dumpOutput: dump
        )
        // 必须同时命中本体与 helper 子记录，且不能串到别的应用。
        #expect(paths == [
            "/Volumes/Foo/Foo.app",
            "/Volumes/Foo/Foo.app/Contents/Frameworks/Foo Helper.app",
        ])
    }

    @Test func registeredPathsIgnoresNestedInfoDictionaryKeys() {
        // infoDictionary 里也有缩进的 "CFBundleIdentifier"，不能当成块字段。
        let dump = """
        ----------------------------------------------------------------
        path:                       /Applications/Foo.app (0x1)
        identifier:                 com.example.foo
                                    CFBundleIdentifier = "com.example.other";
        ----------------------------------------------------------------
        """
        let paths = LaunchServicesCleaner.registeredPaths(
            forBundleID: "com.example.other",
            dumpOutput: dump
        )
        #expect(paths.isEmpty)
    }

    @Test func unregisterIncludesRegisteredPathFromDump() {
        // 关键回归：DMG 里运行过的应用登记在 /Volumes/...，只按 appPath 注销会静默失败。
        let invoked = Locked<[String]>([])
        let dump = """
        ----------------------------------------------------------------
        path:                       /Volumes/CC Switch/CC Switch.app (0x5c3c)
        identifier:                 com.ccswitch.desktop
        ----------------------------------------------------------------
        """
        let outcome = LaunchServicesCleaner.unregister(
            appPath: "/Applications/CC Switch.app",
            bundleID: "com.ccswitch.desktop",
            registrarExists: { _ in true },
            run: { _, args in invoked.withLock { $0.append(args.last ?? "") } },
            dump: { _, _ in dump }
        )
        let attempted = invoked.withLock { $0 }
        #expect(attempted.contains("/Volumes/CC Switch/CC Switch.app"))
        #expect(attempted.contains("/Applications/CC Switch.app"))
        #expect(outcome.attemptedPaths.count == attempted.count)
    }

    @Test func unregisterWithoutBundleIDKeepsOldBehavior() {
        let invoked = Locked<[String]>([])
        _ = LaunchServicesCleaner.unregister(
            appPath: "/Applications/Paseo.app",
            registrarExists: { _ in true },
            run: { _, args in invoked.withLock { $0.append(args.last ?? "") } }
        )
        // 不传 bundleId 时不跑 dump，只注销推导路径（保持既有调用方行为）。
        #expect(invoked.withLock { $0 } == ["/Applications/Paseo.app"])
    }

    // MARK: 自动收尾只碰精确归因项

    @Test func autoCleanupCategoriesExcludeUserDataAndLaunchItems() {
        // 没有用户在清单上逐项确认，名称模糊匹配与系统级自启项一律不碰。
        #expect(!VanishedAppCleaner.autoCleanupCategories.contains(.userFiles))
        #expect(!VanishedAppCleaner.autoCleanupCategories.contains(.launchItems))
        #expect(!VanishedAppCleaner.autoCleanupCategories.contains(.aliasFile))
        #expect(VanishedAppCleaner.autoCleanupCategories.contains(.caches))
        #expect(VanishedAppCleaner.autoCleanupCategories.contains(.containers))
        #expect(VanishedAppCleaner.autoCleanupCategories.contains(.httpStorage))
    }

    @Test func cleanTrashesOnlyExactAttributionResidue() async throws {
        let home = tempDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let library = home.appendingPathComponent("Library", isDirectory: true)
        let bundleID = "com.example.vanished"

        // 精确归因的残留：应被清理。
        let httpStorage = library.appendingPathComponent("HTTPStorages/\(bundleID)", isDirectory: true)
        try FileManager.default.createDirectory(at: httpStorage, withIntermediateDirectories: true)
        try Data("cache".utf8).write(to: httpStorage.appendingPathComponent("blob"))

        // 名称模糊匹配到的「用户文件」：绝不能碰。
        let documents = home.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        let userFile = documents.appendingPathComponent("Vanished-notes.txt")
        try Data("mine".utf8).write(to: userFile)

        var app = makeApp("vanished", name: "Vanished", bundleId: bundleID)
        app.path = home.appendingPathComponent("Applications/Vanished.app").path

        let trashed = Locked<[String]>([])
        let outcome = await VanishedAppCleaner.clean(
            app: app,
            home: home,
            unregister: { _, _ in
                LaunchServicesCleaner.Outcome(attemptedPaths: ["/Applications/Vanished.app"], failed: [])
            },
            trash: { urls in
                trashed.withLock { $0.append(contentsOf: urls.map(\.path)) }
                var moved: [URL: URL] = [:]
                for url in urls {
                    let destination = home.appendingPathComponent(".Trash/\(url.lastPathComponent)")
                    moved[url] = destination
                }
                return moved
            }
        )

        let movedPaths = trashed.withLock { $0 }
        #expect(movedPaths.contains(httpStorage.path))
        #expect(!movedPaths.contains(userFile.path))       // 用户文件不在清理范围
        #expect(outcome.unregisteredPaths == 1)
        #expect(outcome.trashedCount == movedPaths.count)
        #expect(outcome.didAnything)
    }

    @Test func cleanReportsNothingWhenNoResidue() async {
        let home = tempDirectory()
        defer { try? FileManager.default.removeItem(at: home) }

        var app = makeApp("bare", name: "Bare", bundleId: "com.example.bare")
        app.path = home.appendingPathComponent("Applications/Bare.app").path

        let outcome = await VanishedAppCleaner.clean(
            app: app,
            home: home,
            unregister: { _, _ in LaunchServicesCleaner.Outcome(attemptedPaths: [], failed: []) },
            trash: { _ in [:] }
        )
        #expect(!outcome.didAnything)
        #expect(outcome.failures.isEmpty)
    }
}
