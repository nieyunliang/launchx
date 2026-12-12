import Foundation

struct AppInstallHistory {
    private static let historyPath = "/Library/Receipts/InstallHistory.plist"

    private var appStoreDates: [String: Date] = [:]
    private var installerDates: [String: Date] = [:]

    init(fileManager: FileManager) {
        self.init(data: fileManager.contents(atPath: Self.historyPath))
    }

    init(data: Data?) {
        guard let data,
              let entries = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [[String: Any]] else {
            return
        }
        for entry in entries {
            guard let date = entry["date"] as? Date,
                  let identifiers = entry["packageIdentifiers"] as? [String],
                  let process = entry["processName"] as? String else { continue }
            switch process.lowercased() {
            case "appstoreagent", "storedownloadd":
                for id in identifiers {
                    appStoreDates[id] = max(appStoreDates[id] ?? date, date)
                }
            case "installer", "installd":
                for id in identifiers {
                    installerDates[id] = max(installerDates[id] ?? date, date)
                }
            default:
                continue
            }
        }
    }

    func installedAt(for record: AppRecord, fileManager: FileManager) -> Date? {
        guard !record.isAlias, let bundleID = record.bundleId else { return nil }
        let receipt = URL(fileURLWithPath: record.path).appendingPathComponent("Contents/_MASReceipt/receipt")
        if let date = appStoreDates[bundleID], fileManager.fileExists(atPath: receipt.path) {
            return date
        }
        // 部分安装包的包标识与应用的 bundle ID 一致。按标识精确匹配，避免把同名应用关联到一起。
        return installerDates[bundleID]
    }
}
