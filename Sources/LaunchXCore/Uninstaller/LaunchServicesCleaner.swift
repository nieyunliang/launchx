import Foundation

/// 一条注销失败记录。
public struct LaunchServicesFailure: Sendable, Equatable {
    public let path: String
    public let error: String

    public init(path: String, error: String) {
        self.path = path
        self.error = error
    }
}

/// 卸载收尾：把应用从 LaunchServices 数据库里注销掉。
///
/// 只把 .app 移进废纸篓并不会让系统「忘记」这个应用。LaunchServices（Finder 的
/// 应用查找、Spotlight、共享菜单、Dock/Location 记录都读它）仍保留着指向已删除
/// bundle 的注册项，于是 Finder 里会出现一个名字还在、图标变成通用空白文档的
/// 「幽灵应用」——本体已经没了，点它只会报「应用已损坏或已删除」。这正是用户在
/// 卸载 Paseo 后看到残留空文档图标的原因。
///
/// 修复方式：在应用本体移入废纸篓之后调用 `lsregister -u <bundle 路径>`
/// （LaunchServices 官方命令行工具），逐条注销该 bundle 及其内嵌 Framework 的注册项。
///
/// 设计约束：
/// - **尽力而为**：注销失败绝不能让整个卸载被判为失败——文件已经进废纸篓了，
///   此时报错只会让用户困惑。失败信息单独返回，由界面以「可修复」口径提示。
/// - **只注销，不删库**：绝不用 `-kill` / `-delete`（前者已移除，后者需要重启且
///   会重建所有文件关联）。
/// - **可注入**：命令执行与路径探测都可替换，单测不依赖本机 LaunchServices 状态。
public enum LaunchServicesCleaner {

    /// lsregister 的标准位置。
    public static let registrarURL = URL(
        fileURLWithPath:
            "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    )

    /// 注销结果。
    public struct Outcome: Sendable, Equatable {
        /// 实际发起注销的路径（已去重）。
        public let attemptedPaths: [String]
        /// 注销失败的路径与原因。
        public let failed: [LaunchServicesFailure]

        public var attemptedCount: Int { attemptedPaths.count }
        public var failedPaths: [String] { failed.map(\.path) }

        /// 一条给用户看的口径：全成功 / 部分失败 / 无需处理。
        public var summary: String {
            if attemptedPaths.isEmpty { return "无需注销 LaunchServices 记录" }
            if failed.isEmpty { return "已清除 LaunchServices 记录 \(attemptedPaths.count) 项" }
            return "LaunchServices 记录 \(failed.count) 项未能注销，可重启后重试"
        }
    }

    /// 执行命令的实现（path, args）→ 失败时抛错。抽出来便于单测。
    public typealias Runner = @Sendable (URL, [String]) throws -> Void

    /// 注销某个应用的 LaunchServices 注册项。
    ///
    /// - Parameter appPath: 应用 bundle 的**原始**路径（移入废纸篓前的位置）。
    ///   必须用原路径：LaunchServices 里登记的就是它，废纸篓里的新路径是新注册项。
    /// - Parameter registrarAvailable: 工具存在性探测（测试可注入）。
    /// - Parameter run: 命令执行实现。
    /// - Returns: 注销结果。工具不存在/路径为空时返回空结果，不抛错。
    @discardableResult
    public static func unregister(
        appPath: String,
        registrarExists: (URL) -> Bool = { FileManager.default.isExecutableFile(atPath: $0.path) },
        run: Runner? = nil
    ) -> Outcome {
        let execute: Runner = run ?? Self.defaultRun
        let paths = registrationPaths(forAppAt: appPath)
        guard !paths.isEmpty else {
            return Outcome(attemptedPaths: [], failed: [])
        }
        guard registrarExists(registrarURL) else {
            // 工具缺失（极端情况）不算失败：没有任何可执行的清理手段，如实报告即可。
            return Outcome(attemptedPaths: [], failed: [])
        }

        var failed: [LaunchServicesFailure] = []
        for path in paths {
            do {
                // -u = unregister。路径已不存在时 lsregister 依然会按登记路径匹配删除。
                try execute(registrarURL, ["-u", path])
            } catch {
                failed.append(LaunchServicesFailure(path: path, error: error.localizedDescription))
            }
        }
        return Outcome(attemptedPaths: paths, failed: failed)
    }

    /// 需要注销的路径：应用本体 + 内嵌 Framework 中的 helper（Electron/Chromium 类应用
    /// 的 Helper.app 会各自注册出 `bundleId.helper.GPU` 等独立记录，只注销外层 bundle 时
    /// 这些子记录可能残留）。
    ///
    /// 纯路径推导，不访问磁盘：即使 bundle 已经不在，也能列出当年登记的候选路径。
    public static func registrationPaths(forAppAt appPath: String) -> [String] {
        let trimmed = appPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.hasPrefix("/") else { return [] }
        // 只处理 .app bundle；替身/普通文件不在此列。
        guard trimmed.hasSuffix(".app") || trimmed.contains(".app/") else { return [] }

        var paths: [String] = [trimmed]
        let frameworks = (trimmed as NSString).appendingPathComponent("Contents/Frameworks")
        let children = (try? FileManager.default.contentsOfDirectory(atPath: frameworks)) ?? []
        for child in children.sorted() where child.hasSuffix(".app") {
            paths.append((frameworks as NSString).appendingPathComponent(child))
        }
        // 去重并保持稳定顺序
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }

    /// 默认执行器（生产路径）。放在这里而不是默认参数里：
    /// 默认参数值不能引用 internal 成员。
    public static let defaultRun: Runner = { tool, arguments in
        try runCommand(tool, arguments)
    }

    // MARK: - 内部

    /// 同步执行命令，非零退出码抛错（携带 stderr/stdout 供诊断）。
    static func runCommand(_ tool: URL, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        // 先读完再等待退出，避免输出量大时管道写满导致子进程阻塞。
        let outputData = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let output = String(data: outputData, encoding: .utf8) ?? ""
            throw NSError(
                domain: "LaunchX.LaunchServicesCleaner",
                code: Int(process.terminationStatus),
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "\(tool.lastPathComponent) \(arguments.joined(separator: " ")) 失败：\(output)"
                ]
            )
        }
    }
}
