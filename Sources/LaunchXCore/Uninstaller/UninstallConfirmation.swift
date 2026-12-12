import AppKit

/// 卸载确认框的「内容 + 按钮语义」构造器。
///
/// 单独抽出来有两个目的：
/// 1. 视图层不再拼字符串，按钮顺序与语义（默认 / 破坏 / 取消）用一张表对齐，
///    避免「加了按钮忘了改下标」把取消点成删除；
/// 2. 可以在不开窗的情况下单测按钮顺序——默认按钮绝不能被回车误触成破坏动作。
@MainActor
enum UninstallConfirmation {

    /// 用户的选择（与按钮顺序一一对应）。
    enum Decision: Equatable {
        case cancel
        /// 请求应用正常退出后卸载。
        case quitThenRemove
        /// 强制退出后卸载。
        case forceQuitThenRemove
        /// 直接开始移除。
        case remove
    }

    struct Presentation {
        let title: String
        let message: String
        let style: NSAlert.Style
        /// 第一个是默认（回车）按钮。
        let actions: [ConfirmationSheet.Action]
        let decisions: [Decision]

        var defaultDecision: Decision { decisions.first ?? .cancel }
    }

    /// 构造确认框内容。
    ///
    /// - `hasCritical`：勾选项里含个人文件或名称模糊匹配项。
    /// - `isLowerBound`：计划体积是下限（有未知大小项）。
    static func make(
        for summary: UninstallModel.RemovalSummary,
        isLowerBound: Bool,
        removeTitle: String
    ) -> Presentation {
        let hasCritical = !summary.userFilePaths.isEmpty || !summary.speculativePaths.isEmpty

        var lines: [String] = []
        if let bytes = summary.estimatedBytes {
            let lower = isLowerBound ? "至少 " : ""
            lines.append("将移到废纸篓：\(lower)\(UninstallModel.formattedBytes(bytes) ?? "")（应用本体 + \(summary.itemCount) 项关联文件）")
        } else if summary.itemCount > 0 {
            lines.append("将把 \(summary.itemCount) 项关联文件移到废纸篓，并卸载应用本体。")
        } else {
            lines.append("未勾选关联文件，仅把应用本体移到废纸篓。")
        }
        lines.append("应用本体：\(summary.appPath)")
        lines.append("全部内容进入废纸篓，可随时恢复；清倒废纸篓后才会释放空间。")
        lines.append("如果系统要求管理员权限，授权后会继续本次卸载。")
        if summary.isAppRunning {
            lines.append("")
            lines.append("⚠️ 该应用正在运行：卸载前会先请求它退出，未保存的内容可能丢失。")
        }
        if !summary.userFilePaths.isEmpty {
            lines.append("")
            lines.append("⚠️ 勾选项含 \(summary.userFilePaths.count) 项个人文件（文档/下载中按名称匹配）：")
            lines.append(contentsOf: summary.userFilePaths.prefix(6).map { "· \($0)" })
            if summary.userFilePaths.count > 6 {
                lines.append("· …等共 \(summary.userFilePaths.count) 项")
            }
        }
        if !summary.speculativePaths.isEmpty {
            lines.append("")
            lines.append("其中 \(summary.speculativePaths.count) 项按名称模糊匹配，可能属于其它应用：")
            lines.append(contentsOf: summary.speculativePaths.prefix(5).map { "· \($0)" })
            if summary.speculativePaths.count > 5 {
                lines.append("· …等共 \(summary.speculativePaths.count) 项")
            }
        }
        if summary.requiresAdminCount > 0 {
            lines.append("")
            lines.append("\(summary.requiresAdminCount) 项位于 /Library，可能需要管理员授权。")
        }

        let actions: [ConfirmationSheet.Action]
        let decisions: [Decision]
        if summary.isAppRunning {
            // 运行中：是否强杀交给用户决定（P0-4），默认按钮是取消
            actions = [
                .init(title: "取消", isSafeDefault: true),
                .init(title: "请求退出后卸载"),
                .init(title: "强制退出并卸载", isDestructive: true),
            ]
            decisions = [.cancel, .quitThenRemove, .forceQuitThenRemove]
        } else if hasCritical {
            actions = [
                .init(title: "取消", isSafeDefault: true),
                .init(title: "仍要卸载（含风险项）", isDestructive: true),
            ]
            decisions = [.cancel, .remove]
        } else {
            // 无风险项：回车即执行（保持既有手感），取消排在后面且不吃回车。
            actions = [
                .init(title: removeTitle),
                .init(title: "取消", isSafeDefault: true),
            ]
            decisions = [.remove, .cancel]
        }

        return Presentation(
            title: "确认卸载「\(summary.appName)」？",
            message: lines.joined(separator: "\n"),
            style: summary.userFilePaths.isEmpty ? .warning : .critical,
            actions: actions,
            decisions: decisions
        )
    }
}
