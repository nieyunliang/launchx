import Foundation

// MARK: - 唤起入口

/// 唤起入口类型：面板的每一种打开方式。
public enum EntryKind: Hashable, Sendable, CaseIterable {
    case menuBarIcon
    case dockIcon
    case hotKey
    case pinchGesture
}

/// 唤起入口可用性快照（纯逻辑：只依赖设置与手势硬件能力）。
///
/// 为什么手势要把「硬件在位」作为输入：原始触点通道虽然不需要辅助功能权限，但**必须
/// 有触控板硬件**。无触控板的 Mac（mini / Studio）或蓝牙触控板断开时，
/// `pinchGestureEnabled == true` 并不构成可用入口——否则用户关掉菜单栏图标就会被锁在
/// 面板之外，且启动兜底会做同样的误判（评审 S2）。
///
/// 入口判定必须只有这一处实现：模型（设置页守卫）、AppDelegate（启动兜底）与测试
/// 共用，避免三份手写组合各漂各的（评审 S3）。
public struct EntryAvailability: Equatable, Sendable {

    public var showMenuBarIcon: Bool
    public var showDockIcon: Bool
    public var hotKey: HotKeySpec
    public var pinchGestureEnabled: Bool
    /// 手势通道是否具备硬件条件（生产由 `TrackpadTouchMonitor.hasConnectedTrackpad` 提供）。
    public var gestureHardwareAvailable: Bool

    public init(settings: AppSettings, gestureHardwareAvailable: Bool) {
        self.init(
            showMenuBarIcon: settings.showMenuBarIcon,
            showDockIcon: settings.showDockIcon,
            hotKey: settings.hotKey,
            pinchGestureEnabled: settings.pinchGestureEnabled,
            gestureHardwareAvailable: gestureHardwareAvailable
        )
    }

    public init(
        showMenuBarIcon: Bool,
        showDockIcon: Bool,
        hotKey: HotKeySpec,
        pinchGestureEnabled: Bool,
        gestureHardwareAvailable: Bool
    ) {
        self.showMenuBarIcon = showMenuBarIcon
        self.showDockIcon = showDockIcon
        self.hotKey = hotKey
        self.pinchGestureEnabled = pinchGestureEnabled
        self.gestureHardwareAvailable = gestureHardwareAvailable
    }

    /// 某类入口当前是否真实可用。
    public func isAvailable(_ kind: EntryKind) -> Bool {
        switch kind {
        case .menuBarIcon:
            showMenuBarIcon
        case .dockIcon:
            showDockIcon
        case .hotKey:
            hotKey != .none
        case .pinchGesture:
            pinchGestureEnabled && gestureHardwareAvailable
        }
    }

    /// 当前可用入口（按 `EntryKind` 声明顺序）。
    public var availableEntries: [EntryKind] {
        EntryKind.allCases.filter(isAvailable)
    }

    /// 是否至少还有一个可用入口。
    public var hasAnyEntry: Bool {
        !availableEntries.isEmpty
    }

    /// 除指定入口外是否还有其它可用入口。
    public func hasAlternativeEntry(excluding kind: EntryKind) -> Bool {
        availableEntries.contains { $0 != kind }
    }
}
