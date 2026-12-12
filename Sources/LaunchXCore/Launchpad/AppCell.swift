import AppKit
import SwiftUI

// MARK: - 帧上报（橡皮筋选框用）

/// 单元格在页面坐标空间的 frame 上报。
struct ItemFramePreferenceKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

/// cell frame 上报开关：只有分页网格区开启（frame 的唯一消费者是橡皮筋框选）。
/// scroll 模式下 LazyVStack 每物化/释放一行 cell 都会触发 preference 全量聚合，
/// 并把内容根的 `itemFrames` @State 重写 → 整树重算，是滚动掉帧的来源之一。
private struct ItemFrameReportingKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var itemFrameReportingEnabled: Bool {
        get { self[ItemFrameReportingKey.self] }
        set { self[ItemFrameReportingKey.self] = newValue }
    }
}

// MARK: - 修饰键归一化

/// 交互修饰键归一化（P3-1）。
///
/// Caps Lock 开启时 `modifierFlags` 会带上 `.capsLock`，`.numericPad` / `.function`
/// 等也会混入；此前直接 `contains(.command)` / 判断「无修饰键」的代码在 Caps Lock
/// 打开时语义就变了（⌘ 点击失效、输入即搜索被拦）。统一先取设备无关位，再
/// 剔除这些「非意图」标志位。
enum InteractionModifiers {
    /// 指向交互语义的修饰位集合。
    static func normalized(_ flags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        flags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function, .help])
    }

    /// 是否按住了 ⌘（多选点击 / 框选）。⌘⇧、⌘⌥ 也算——与原行为一致。
    static func hasCommand(_ flags: NSEvent.ModifierFlags) -> Bool {
        normalized(flags).contains(.command)
    }

    /// 是否带了会阻断「输入即搜索」的修饰键（⌘⌃⌥）。
    static func blocksTypeToSearch(_ flags: NSEvent.ModifierFlags) -> Bool {
        !normalized(flags).intersection([.command, .control, .option]).isEmpty
    }
}

// MARK: - 点击弹簧反馈

/// 点击图标的轻微弹簧回弹：先小幅缩小（按压感），再用轻弹跳弹簧回位，
/// 一次性微过冲后稳住。scaleEffect 是纯渲染变换不触发布局
/// （同 LaunchpadContentView 的内容缩放）。「减弱动态效果」开启时不挂动画（P3-3）。
private struct ClickSpringEffect: ViewModifier {
    /// 递增触发新一轮关键帧动画。
    let trigger: Int
    let disabled: Bool

    func body(content: Content) -> some View {
        if disabled {
            content
        } else {
            content.keyframeAnimator(
                initialValue: 1.0,
                trigger: trigger
            ) { view, scale in
                view.scaleEffect(scale)
            } keyframes: { _ in
                KeyframeTrack(\.self) {
                    // 按压阶段：快且短
                    CubicKeyframe(0.92, duration: 0.1)
                    // 回位阶段：轻弹跳，一次性微过冲
                    SpringKeyframe(1.0, duration: 0.4, spring: .bouncy(duration: 0.3, extraBounce: 0.1))
                }
            }
        }
    }
}

// MARK: - AppCell

/// 应用单元格：图标 + 名称 + NEW/隐藏/选中角标；点击启动；⌘ 点选；拖拽源；
/// 图标区为「建文件夹」放置目标。
struct AppCell: View {
    @Environment(LaunchpadModel.self) private var model
    @Environment(\.gridMetrics) private var metrics
    /// 框选坐标上报开关（仅分页网格区开启，见 ItemFrameReportingKey）。
    @Environment(\.itemFrameReportingEnabled) private var itemFrameReportingEnabled
    let app: AppRecord
    let pageIndex: Int
    /// 所在文件夹（nil = 直接摆放在页上）。
    let folderID: UUID?
    /// 是否搜索结果模式（无拖拽、单击选中回车启动）。
    let isSearchResult: Bool
    /// 键盘导航焦点（P3-4）：仅用于显示焦点环，不改变点击/启动语义。
    var isKeyboardFocused: Bool = false
    /// 是否在 ⌘ 多选集合里。由父视图算好按值传入：格子自己读 `selectedAppIDs`
    /// 会让框选逐帧时所有物化页的 100 多个格子全部重算 body。
    var isSelected: Bool = false
    /// 是否是拖放「建文件夹」的悬停目标（父视图按 `hoverTarget` 算好传入，理由同上）。
    var isDropHighlighted: Bool = false
    /// 点击弹簧回弹的触发计数（递增一次播放一轮）。
    @State private var springTrigger = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        VStack(spacing: 7) {
            iconArea
                .overlay(alignment: .topTrailing) { badges }
            if !model.settings.hideAppNames {
                Text(app.name)
                    .font(.system(size: metrics.labelFont))
                    .foregroundStyle(.white.opacity(app.hidden ? 0.45 : 0.92))
                    .shadow(color: .black.opacity(0.8), radius: 1.5, y: 1)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    // 热区挂在截断 frame 之前的文本自身边界上：maxWidth 弹性 frame
                    // 会撑满格宽，手势挂在外面会让短名称两侧空白也可点
                    .contentShape(Rectangle())
                    .frame(maxWidth: metrics.cellWidth - 4)
                    .onTapGesture { handleTap() }
            }
        }
        .padding(.horizontal, 2)
        .background(selectionRing)
        // 键盘焦点环：与「选中」环区分（选中是填充色块，焦点是亮色描边）。
        .overlay { keyboardFocusRing }
        // VoiceOver：整格合成一个按钮元素，激活 = 与点击同语义（启动）。
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(app.name)
        .accessibilityValue(accessibilityStateDescription)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { model.launch(appID: app.id) }
        // 点击热区只覆盖图标/名称可见内容（手势挂在 iconArea 与 Text 上），
        // 格子空白落回页面背景手势（收起选区/关文件夹）；
        // 右键菜单与拖放落点仍覆盖整格，保持宽容。
        .contentShape(Rectangle())
        // 菜单抽成独立视图：内联的菜单内容会在每次格子 body 求值时一起构建
        // （含卸载判定的文件 I/O、运行状态查询），且只在格子重绘时才更新。
        .contextMenu { AppCellMenu(app: app, isSearchResult: isSearchResult) }
        .modifier(
            DragSourceModifier(
                appID: app.id,
                isEnabled: !isSearchResult,
                // 多选时拖选中项 = 拖全部选中（按页内视觉顺序）；拖未选中项 = 单拖自身。
                // 载荷在拖拽开始时才算，body 求值不再做 O(页内项数) 的排序。
                selectionSource: isSearchResult || !isSelected ? nil : model,
                pageIndex: pageIndex
            )
        )
        // 手势之后才撑满格宽：布局居中不变，热区/选中环跟随内容
        .frame(maxWidth: .infinity)
        .opacity(app.hidden ? 0.55 : 1)
        .modifier(
            AppDropTargetModifier(
                isEnabled: !isSearchResult,
                delegate: AppDropDelegate(
                    model: model,
                    pageIndex: pageIndex,
                    targetAppID: app.id,
                    isFolderTarget: false,
                    folderTargetID: nil
                )
            )
        )
        .overlay {
            if itemFrameReportingEnabled {
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: ItemFramePreferenceKey.self,
                        value: [app.id: proxy.frame(in: .named("pageSpace"))]
                    )
                }
            }
        }
    }

    // MARK: 图标

    @ViewBuilder private var iconArea: some View {
        let displayIcon = model.icons.tintedIcon(
            forPath: app.path,
            mode: model.settings.iconColorMode
        ) ?? model.icons.icon(forPath: app.path)

        Image(nsImage: displayIcon)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: metrics.iconSize, height: metrics.iconSize)
            // 点击热区=图标绘制区：外圈 4pt 留白不算热区，落回页面背景手势
            .contentShape(Rectangle())
            .frame(width: metrics.iconSize + 8, height: metrics.iconSize + 8)
            .modifier(ClickSpringEffect(trigger: springTrigger, disabled: reduceMotion))
            .overlay {
                // 放置悬停高亮：拖到该应用上将建文件夹
                if isDropHighlighted {
                    RoundedRectangle(cornerRadius: metrics.cornerRadius + 2, style: .continuous)
                        .strokeBorder(LXColors.accent, lineWidth: 2)
                }
            }
            .onTapGesture { handleTap() }
    }

    // MARK: 角标

    @ViewBuilder private var badges: some View {
        HStack(spacing: 3) {
            if app.isNew && !isSearchResult {
                Text("NEW")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(
                        Capsule().fill(LXColors.newBadge(isDark))
                    )
                    .shadow(color: .black.opacity(0.3), radius: 1)
            }
            if app.hidden {
                Image(systemName: "eye.slash.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(3)
                    .background(Circle().fill(Color.black.opacity(0.55)))
            }
        }
        .offset(x: 2, y: -2)
    }

    @ViewBuilder private var selectionRing: some View {
        if isSelected {
            RoundedRectangle(cornerRadius: metrics.cornerRadius, style: .continuous)
                .strokeBorder(LXColors.selection(isDark), lineWidth: 2)
                .background(
                    RoundedRectangle(cornerRadius: metrics.cornerRadius, style: .continuous)
                        .fill(LXColors.selection(isDark).opacity(0.12))
                )
                .padding(-4)
        }
    }

    /// VoiceOver 读出的状态（新安装 / 已隐藏）。
    private var accessibilityStateDescription: String {
        var parts: [String] = []
        if app.isNew, !isSearchResult { parts.append("新安装") }
        if app.hidden { parts.append("已隐藏") }
        return parts.joined(separator: "，")
    }

    // MARK: 交互

    private func handleTap() {
        playSpring()
        // Caps Lock / 数字键盘等标志位不能影响「⌘ 点击 = 多选」（P3-1）。
        if InteractionModifiers.hasCommand(NSEvent.modifierFlags), !isSearchResult {
            model.toggleSelection(appID: app.id)
        } else if Self.claimsClickForPinchSession() {
            // 捏合会话的收尾手指（见 LaunchpadWindowController 的 tap 认领）：只收起面板。
            model.dismissWithoutLaunch()
        } else {
            model.launch(appID: app.id, allowPressAnimation: !reduceMotion)
        }
    }

    /// 「捏合后又触发了系统 app」的兜底：捏合会话/收尾窗口内，落在图标上的点击
    /// 一律不启动应用，只收起面板。真点按（tap-to-click）本该有鼠标移动，捏合的
    /// 收尾手指滑到图标上不会有——但这不是可靠判据，宁可在 0.3s 内少认一次点击。
    static var claimsClickForPinchSession: () -> Bool = {
        LaunchpadWindowController.isPinchClickWindowOpen()
    }

    /// 播放点击弹簧回弹；「减弱动态效果」开启时静默跳过。
    private func playSpring() {
        guard !reduceMotion else { return }
        springTrigger += 1
    }

    @ViewBuilder private var keyboardFocusRing: some View {
        if isKeyboardFocused {
            RoundedRectangle(cornerRadius: metrics.cornerRadius + 3, style: .continuous)
                .strokeBorder(LXColors.accent, lineWidth: 3)
                .padding(-6)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

// MARK: - 右键菜单（GAP §2.11 全量）

/// 应用格右键菜单。独立成视图：菜单内容只在 SwiftUI 需要它时求值，
/// 不随格子每次 body 求值一起构建。
struct AppCellMenu: View {
    @Environment(LaunchpadModel.self) private var model
    let app: AppRecord
    let isSearchResult: Bool

    var body: some View {
        Button("打开") { model.launch(appID: app.id) }
        Button("显示简介") { model.showGetInfo(appID: app.id) }
        Button("在访达中显示") { model.openInFinder(appID: app.id) }
        Button("重命名…") {
            if let window = NSApp.keyWindow {
                RenameSheet.present(
                    window: window,
                    title: "重命名「\(app.name)」",
                    initial: app.name
                ) { newName in
                    model.rename(appID: app.id, to: newName)
                }
            }
        }
        Divider()
        Button(app.hidden ? "取消隐藏" : "隐藏") {
            model.toggleHidden(appID: app.id)
        }
        Button("添加到程序坞") { model.addToDock(appID: app.id) }
        Divider()
        if model.isRunning(appID: app.id) {
            Button("强制退出「\(app.name)」") {
                model.forceQuit(appID: app.id)
            }
        }
        // 替身没有关联文件（删替身即可）。系统应用直接置灰不给入口：
        // 旧文案「移除需要管理员权限，已取消操作」既误导（实际是 SIP 不可移除）
        // 又像是用户自己取消的（评审 P1-8 / P2-11）。
        if app.isAlias {
            Button("移到废纸篓…") {
                Task { await model.confirmAndTrash(appID: app.id) }
            }
        } else if let reason = model.uninstallBlockReason(appID: app.id) {
            Button("无法卸载：\(reason)") {}
                .disabled(true)
        } else {
            Button("卸载「\(app.name)」…") {
                model.onOpenUninstall?(app.id)
            }
        }
        if !isSearchResult, model.selectedAppIDs.count >= 2 {
            Divider()
            Button("合并到新文件夹") { model.mergeSelectionIntoNewFolder() }
            Button("隐藏所选 (\(model.selectedAppIDs.count))") { model.hideSelection() }
        }
    }
}

// MARK: - 拖拽源

/// 单/多选拖拽源。`selectionSource` 非 nil 时拖的是整个多选集合（按 `pageIndex`
/// 页内视觉顺序），在拖拽开始时才取；nil = 单拖当前项。
struct DragSourceModifier: ViewModifier {
    let appID: String
    /// 搜索结果等只读界面不挂拖拽源。
    var isEnabled = true
    let selectionSource: LaunchpadModel?
    let pageIndex: Int

    func body(content: Content) -> some View {
        if isEnabled {
            content.onDrag {
                let selection = selectionSource?.orderedSelection(onPage: pageIndex) ?? []
                let ids = selection.isEmpty ? [appID] : selection
                // 每次拖拽开启新会话：载荷里带上会话 id，drop 时校验，旧会话的载荷会被拒绝。
                let sessionID = DragObserver.shared.beginDrag(ids: ids)
                return DragPayload.provider(ids, sessionID: sessionID)
            }
        } else {
            content
        }
    }
}

/// 放置目标开关：搜索结果界面是只读的，不挂 drop target
/// （否则从搜索结果里拖一下就会静默建文件夹 / 把应用改写进第 1 页）。
struct AppDropTargetModifier: ViewModifier {
    let isEnabled: Bool
    let delegate: AppDropDelegate

    func body(content: Content) -> some View {
        if isEnabled {
            content.onDrop(of: [DragPayload.type], delegate: delegate)
        } else {
            content
        }
    }
}

/// 进程内拖拽状态（跨页拖拽时保存拖拽 ids；SwiftUI drop 回调数据异步不可同步读）。
@MainActor
final class DragObserver: @unchecked Sendable {
    static let shared = DragObserver()

    /// 当前拖拽会话 id；无进行中的拖拽时为 nil。
    private(set) var sessionID: UUID?
    private(set) var lastDraggedIDs: [String] = []
    private var dragStartedAt = Date.distantPast

    /// 兜底 TTL：正常路径在 drop 完成 / 面板收起时立即清理；
    /// 仅「拖出面板后松手」这类没有 drop 回调的取消场景依靠它过期。
    private let fallbackTTL: TimeInterval = 15

    /// 开始一次新拖拽并返回会话 id。
    @discardableResult
    func beginDrag(ids: [String]) -> UUID {
        let session = UUID()
        sessionID = session
        lastDraggedIDs = ids
        dragStartedAt = Date()
        return session
    }

    /// 当前会话的拖拽 ids（无有效会话时为空）。
    func currentIDs() -> [String] {
        currentSession() == nil ? [] : lastDraggedIDs
    }

    /// 当前有效会话 id（超过兜底 TTL 视为已取消）。
    func currentSession() -> UUID? {
        guard let sessionID else { return nil }
        return Date().timeIntervalSince(dragStartedAt) < fallbackTTL ? sessionID : nil
    }

    func isCurrent(_ sessionID: UUID) -> Bool {
        currentSession() == sessionID
    }

    /// 结束拖拽并清空会话 id 与 ids。
    func endDrag() {
        sessionID = nil
        lastDraggedIDs = []
        dragStartedAt = .distantPast
    }

    /// 只结束指定会话（避免旧会话的迟到 drop 把新拖拽会话清掉）。
    func endDrag(sessionID: UUID) {
        guard currentSession() == sessionID else { return }
        endDrag()
    }
}

// MARK: - 放置目标

/// 应用图标上的放置：文件（合并）与应用（建夹 / 插入排序）。
struct AppDropDelegate: DropDelegate {
    let model: LaunchpadModel
    let pageIndex: Int
    let targetAppID: String
    let isFolderTarget: Bool
    let folderTargetID: UUID?

    func dropEntered(info: DropInfo) {
        // 高亮必须与松手后的实际动作一致：只在会建夹 / 合入文件夹时显示，
        // 插入排序（多选 / 选中项）与非自定义排序（只会弹提示）不显示建夹高亮。
        let dragging = DragObserver.shared.currentIDs()
        guard model.dragAllowed, !dragging.isEmpty, dragging != [targetAppID] else { return }
        let target: DropTarget
        if isFolderTarget {
            guard let folderTargetID else { return }
            target = .onFolder(page: pageIndex, folderID: folderTargetID)
        } else {
            guard Self.createsFolder(dragging: dragging, targetAppID: targetAppID, selectedAppIDs: model.selectedAppIDs) else { return }
            target = .onApp(page: pageIndex, appID: targetAppID)
        }
        withAnimation(.easeInOut(duration: 0.15)) {
            model.hoverTarget = target
        }
    }

    /// 拖到应用上是否建文件夹（否则插到目标之后重排）。悬停高亮与 `handleDrop` 共用此判定。
    static func createsFolder(dragging: [String], targetAppID: String, selectedAppIDs: Set<String>) -> Bool {
        dragging.count == 1 && dragging[0] != targetAppID && !selectedAppIDs.contains(dragging[0])
    }

    func dropExited(info: DropInfo) {
        withAnimation(.easeInOut(duration: 0.15)) {
            model.hoverTarget = nil
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        model.hoverTarget = nil
        return DragPayload.load(from: info) { payload in
            // 会话校验：只接受本次 onDrag 产生的载荷，旧载荷 / 外部文本一律忽略。
            guard let payload, DragObserver.shared.isCurrent(payload.sessionID) else { return }
            let dragging = payload.appIDs
            DragObserver.shared.endDrag(sessionID: payload.sessionID)
            guard !dragging.isEmpty else { return }
            handleDrop(dragging: dragging)
        }
    }

    /// 校验通过后的实际放置逻辑（会话已结束）。
    @MainActor
    private func handleDrop(dragging: [String]) {
        if isFolderTarget, let folderTargetID {
            model.performDrop(draggingIDs: dragging, sourceFolderID: nil, target: .onFolder(page: pageIndex, folderID: folderTargetID))
            return
        }
        // 拖到自己身上 no-op
        guard dragging != [targetAppID] else { return }

        // 单个非选中项拖到应用上 → 建文件夹；多选/选中项 → 插到目标之后（重排）
        if Self.createsFolder(dragging: dragging, targetAppID: targetAppID, selectedAppIDs: model.selectedAppIDs) {
            model.performDrop(draggingIDs: dragging, sourceFolderID: nil, target: .onApp(page: pageIndex, appID: targetAppID))
        } else {
            model.performDrop(draggingIDs: dragging, sourceFolderID: nil, target: .slot(page: pageIndex, slot: slotAfterTarget(dragging: dragging)))
        }
    }

    /// 目标应用的插入槽位（目标之后）：先按当前布局定位，再扣除因移除拖拽项产生的前移。
    @MainActor
    private func slotAfterTarget(dragging: [String]) -> Int {
        guard pageIndex < model.layout.pages.count else { return 0 }
        let items = model.layout.pages[pageIndex].items
        guard let targetSlot = items.firstIndex(where: { $0.appID == targetAppID }) else {
            return items.count
        }
        let draggingSet = Set(dragging)
        let removedBeforeTarget = items[0..<targetSlot].filter { item in
            guard let id = item.appID else { return false }
            return draggingSet.contains(id)
        }.count
        return targetSlot - removedBeforeTarget + 1
    }
}

// MARK: - 重命名弹窗（NSAlert + 输入框）

@MainActor
enum RenameSheet {
    static func present(window: NSWindow, title: String, initial: String, onOK: @escaping (String) -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = "仅修改 LaunchX 内的显示名，不影响应用本身。"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = initial
        alert.accessoryView = field
        alert.addButton(withTitle: "好")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn {
                onOK(field.stringValue)
            }
        }
    }
}
