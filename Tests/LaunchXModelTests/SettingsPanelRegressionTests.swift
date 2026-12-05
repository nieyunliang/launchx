import AppKit
import Foundation
import Testing
@testable import LaunchXCore
import LaunchXTestSupport

// MARK: - 唤起入口判定（纯逻辑，S2 / S3）

struct EntryAvailabilityTests {

    private func settings(
        menuBar: Bool = false,
        dock: Bool = false,
        hotKey: HotKeySpec = .none,
        gesture: Bool = false
    ) -> AppSettings {
        var value = AppSettings()
        value.showMenuBarIcon = menuBar
        value.showDockIcon = dock
        value.hotKey = hotKey
        value.pinchGestureEnabled = gesture
        return value
    }

    /// S2：手势开关打开但机器没有触控板 ≠ 可用入口。
    @Test func gestureWithoutHardwareIsNotAnEntry() {
        let availability = EntryAvailability(
            settings: settings(gesture: true),
            gestureHardwareAvailable: false
        )
        #expect(!availability.isAvailable(.pinchGesture))
        #expect(availability.availableEntries.isEmpty)
        #expect(!availability.hasAnyEntry)
    }

    /// 开关 + 硬件同时成立时手势才是入口。
    @Test func gestureWithHardwareIsAnEntry() {
        let availability = EntryAvailability(
            settings: settings(gesture: true),
            gestureHardwareAvailable: true
        )
        #expect(availability.isAvailable(.pinchGesture))
        #expect(availability.hasAnyEntry)
    }

    /// 快捷键 / 程序坞图标不依赖手势硬件。
    @Test func hotKeyAndDockIconCountAsEntries() {
        var value = settings(dock: true)
        value.hotKey = HotKeySpec(keyCode: 49, modifiers: 0x0100)
        let availability = EntryAvailability(settings: value, gestureHardwareAvailable: false)

        #expect(availability.isAvailable(.dockIcon))
        #expect(availability.isAvailable(.hotKey))
        #expect(!availability.isAvailable(.menuBarIcon))
        #expect(availability.hasAlternativeEntry(excluding: .dockIcon))
        #expect(availability.hasAlternativeEntry(excluding: .hotKey))
    }

    /// 排除某一入口后没有其它入口时，守卫必须能识别「最后一个入口」。
    @Test func lastRemainingEntryHasNoAlternative() {
        let availability = EntryAvailability(
            settings: settings(menuBar: true),
            gestureHardwareAvailable: false
        )
        #expect(!availability.hasAlternativeEntry(excluding: .menuBarIcon))
        #expect(availability.hasAlternativeEntry(excluding: .dockIcon))
    }
}

// MARK: - 路径目录边界（S6）

struct PathBoundaryTests {

    @Test func matchesOnlyOnDirectoryBoundary() {
        #expect(PathBoundary.isInside("/Applications/Foo.app", directory: "/Applications"))
        #expect(!PathBoundary.isInside("/Applications2/Foo.app", directory: "/Applications"))
        #expect(PathBoundary.isInside("/Applications", directory: "/Applications/"))
        #expect(PathBoundary.isInside("/tmp/a", directory: "/"))
        #expect(!PathBoundary.isInside("", directory: "/Applications"))
        #expect(!PathBoundary.isInsideAny("/x", directories: []))
        #expect(PathBoundary.isInsideAny("/Volumes/X/a.app", directories: ["/Volumes/X/"]))
        #expect(!PathBoundary.isInsideAny("/Volumes/X2/a.app", directories: ["/Volumes/X/"]))
    }
}

// MARK: - 设置面板评审回归（S1 / S2 / S4 / S5 / S6）

@Suite(.serialized)
@MainActor
struct SettingsPanelRegressionTests {

    private func tempDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("LaunchXSettings-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makePreferences(
        store: LayoutStore,
        gestureHardwareAvailable: Bool = false
    ) -> PreferencesModel {
        PreferencesModel(store: store, gestureHardwareAvailable: { gestureHardwareAvailable })
    }

    /// 只留手势开关 + 菜单栏图标，并把「硬件在位」作为唯一变量。
    private func storeWithGestureOnlyEntry(in directory: URL) -> LayoutStore {
        let store = LayoutStore(directory: directory)
        store.updateSettings {
            $0.showMenuBarIcon = true
            $0.showDockIcon = false
            $0.hotKey = .none
            $0.pinchGestureEnabled = true
        }
        return store
    }

    // MARK: S2 入口保底不再把手势开关当硬件

    @Test func blocksClosingMenuBarIconWhenGestureHasNoHardware() {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = storeWithGestureOnlyEntry(in: dir)
        let prefs = makePreferences(store: store, gestureHardwareAvailable: false)

        prefs.setMenuBarIconVisible(false)
        ToastManager.shared.dismissAll()

        // 修复前：手势开关被当成入口，菜单栏图标被关掉 → 零入口
        #expect(store.state.settings.showMenuBarIcon)
        #expect(prefs.hasAnyEntry)
    }

    @Test func allowsClosingMenuBarIconWhenGestureHardwareIsPresent() {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = storeWithGestureOnlyEntry(in: dir)
        let prefs = makePreferences(store: store, gestureHardwareAvailable: true)

        prefs.setMenuBarIconVisible(false)
        ToastManager.shared.dismissAll()

        #expect(!store.state.settings.showMenuBarIcon)
    }

    @Test func allowsClosingMenuBarIconWhenHotKeyExists() {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = storeWithGestureOnlyEntry(in: dir)
        store.updateSettings { $0.hotKey = HotKeySpec(keyCode: 49, modifiers: 0x0100) }
        let prefs = makePreferences(store: store, gestureHardwareAvailable: false)

        prefs.setMenuBarIconVisible(false)
        ToastManager.shared.dismissAll()

        #expect(!store.state.settings.showMenuBarIcon)
    }

    // MARK: S4 只读会话

    @Test func readOnlySessionRefusesDestructiveSettingsActions() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let writer = LayoutStore(directory: dir)
        writer.updateLayout { layout in
            layout.apps["a"] = makeApp("a")
            layout.pages = [PageRecord(items: [.app(id: "a")])]
        }
        // 把版本号改成更高版本：模拟「更高版本写入的配置」
        let storeURL = writer.storeFileURL
        let data = try Data(contentsOf: storeURL)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        var bumped = try #require(object)
        bumped["version"] = PersistState.currentVersion + 1
        try JSONSerialization.data(withJSONObject: bumped).write(to: storeURL)

        let store = LayoutStore(directory: dir)
        #expect(store.isReadOnlyForFutureVersion)
        let prefs = makePreferences(store: store)

        let placedBefore = store.state.layout.placedAppIDs
        prefs.restoreDefaultLayout()
        ToastManager.shared.dismissAll()
        // 修复前：内存布局被清空，界面显示成功，重启才恢复
        #expect(store.state.layout.placedAppIDs == placedBefore)

        let sourcesBefore = store.state.sources.count
        prefs.addSource(url: dir.appendingPathComponent("Extra", isDirectory: true))
        ToastManager.shared.dismissAll()
        #expect(store.state.sources.count == sourcesBefore)
    }

    // MARK: S6 来源影响统计与文案

    @Test func sourceImpactCountsPlacedAndUnplacedSeparately() {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LayoutStore(directory: dir)
        let custom = dir.appendingPathComponent("Custom", isDirectory: true)
        let sibling = dir.appendingPathComponent("Custom2", isDirectory: true)
        let source = SourceConfig(path: custom.path, enabled: true, kind: .custom)
        store.updateSources { $0 = [SourceConfig.defaultApps(), source] }

        var placed = makeApp("placed")
        placed.path = custom.appendingPathComponent("placed.app").path
        var hidden = makeApp("hidden", hidden: true)
        hidden.path = custom.appendingPathComponent("hidden.app").path
        var siblingApp = makeApp("sibling")
        siblingApp.path = sibling.appendingPathComponent("sibling.app").path
        store.updateLayout { layout in
            layout.apps["placed"] = placed
            layout.apps["hidden"] = hidden
            layout.apps["sibling"] = siblingApp
            layout.pages = [PageRecord(items: [.app(id: "placed")])]
        }

        let prefs = makePreferences(store: store)
        let impact = prefs.sourceImpact(for: source)

        #expect(impact.placed == 1)      // 只有已摆放的 placed
        #expect(impact.unplaced == 1)    // hidden 保留在注册表；Custom2 不算进来
        #expect(impact.total == 2)
    }

    @Test func disableConfirmationCopyMatchesSyncEngineSemantics() {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LayoutStore(directory: dir)
        let custom = dir.appendingPathComponent("Custom", isDirectory: true)
        let source = SourceConfig(path: custom.path, enabled: true, kind: .custom)
        store.updateSources { $0 = [source] }   // 唯一启用来源

        var placed = makeApp("placed")
        placed.path = custom.appendingPathComponent("placed.app").path
        var hidden = makeApp("hidden", hidden: true)
        hidden.path = custom.appendingPathComponent("hidden.app").path
        store.updateLayout { layout in
            layout.apps["placed"] = placed
            layout.apps["hidden"] = hidden
            layout.pages = [PageRecord(items: [.app(id: "placed")])]
        }

        let prefs = makePreferences(store: store)
        let confirmation = prefs.confirmation(for: .disableSource(source.id))

        #expect(confirmation.title.contains("关闭来源"))
        #expect(confirmation.confirmTitle == "关闭")
        #expect(confirmation.message.contains("1 个应用"))
        // 两阶段移除：第一次重扫只标记，不能承诺「立即消失」
        #expect(confirmation.message.contains("连续两次扫描"))
        // 未摆放（隐藏）应用会被保留：不再宣称「隐藏状态会被清除」
        #expect(confirmation.message.contains("未摆放"))
        #expect(!confirmation.message.contains("隐藏状态会被清除"))
        // 最后一个启用来源必须单独提示
        #expect(confirmation.message.contains("最后一个启用的来源"))
    }

    @Test func disableConfirmationOnlyWhenItReallyAffectsLayout() {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LayoutStore(directory: dir)
        let empty = SourceConfig(path: dir.appendingPathComponent("Empty", isDirectory: true).path, enabled: true, kind: .custom)
        let withApps = SourceConfig(path: dir.appendingPathComponent("Used", isDirectory: true).path, enabled: true, kind: .custom)
        store.updateSources { $0 = [SourceConfig.defaultApps(), empty, withApps] }

        var placed = makeApp("placed")
        placed.path = withApps.path + "/placed.app"
        store.updateLayout { layout in
            layout.apps["placed"] = placed
            layout.pages = [PageRecord(items: [.app(id: "placed")])]
        }
        let prefs = makePreferences(store: store)

        #expect(!prefs.needsDisableConfirmation(for: empty))     // 空来源：直接关，不打断
        #expect(prefs.needsDisableConfirmation(for: withApps))   // 有已摆放应用：要确认
        #expect(prefs.needsDisableConfirmation(for: store.state.sources[0])) // 内置来源：始终确认

        // 只剩一个启用来源时也要确认
        store.updateSources { sources in
            for index in sources.indices { sources[index].enabled = false }
            if let index = sources.firstIndex(where: { $0.id == empty.id }) {
                sources[index].enabled = true
            }
        }
        #expect(prefs.needsDisableConfirmation(for: empty))
    }

    @Test func confirmationForMissingSourceIsSafe() {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let prefs = makePreferences(store: LayoutStore(directory: dir))

        let confirmation = prefs.confirmation(for: .removeSource(UUID()))
        #expect(confirmation.title.contains("已不存在"))
    }

    // MARK: S1 / S5 破坏性操作：确认与执行分离后可测

    @Test func removeSourceAppliesAfterConfirmation() {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LayoutStore(directory: dir)
        let source = SourceConfig(path: dir.path, enabled: true, kind: .custom)
        store.updateSources { $0.append(source) }
        let prefs = makePreferences(store: store)
        var rescanCount = 0
        prefs.onRescan = { rescanCount += 1 }

        prefs.removeSource(id: source.id)
        ToastManager.shared.dismissAll()

        #expect(!store.state.sources.contains { $0.id == source.id })
        #expect(rescanCount == 1)
    }

    @Test func builtInSourceCannotBeRemoved() throws {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LayoutStore(directory: dir)
        let builtInID = try #require(store.state.sources.first { $0.kind == .defaultApps }?.id)
        let prefs = makePreferences(store: store)

        prefs.removeSource(id: builtInID)
        ToastManager.shared.dismissAll()

        #expect(store.state.sources.contains { $0.kind == .defaultApps })
    }

    @Test func performDisablesSourceAndTriggersRescan() {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LayoutStore(directory: dir)
        let source = SourceConfig(path: dir.path, enabled: true, kind: .custom)
        store.updateSources { $0.append(source) }
        let prefs = makePreferences(store: store)
        var rescanCount = 0
        prefs.onRescan = { rescanCount += 1 }

        prefs.perform(.disableSource(source.id))
        ToastManager.shared.dismissAll()

        #expect(store.state.sources.first { $0.id == source.id }?.enabled == false)
        #expect(rescanCount == 1)
    }

    @Test func performRestoreLayoutRescans() {
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LayoutStore(directory: dir)
        store.updateLayout { layout in
            layout.apps["a"] = makeApp("a")
            layout.pages = [PageRecord(items: [.app(id: "a")])]
        }
        let prefs = makePreferences(store: store)
        var rescanCount = 0
        prefs.onRescan = { rescanCount += 1 }

        prefs.perform(.restoreLayout)
        ToastManager.shared.dismissAll()

        #expect(rescanCount == 1)
        #expect(store.state.layout.placedAppIDs.contains("a"))
    }
}
