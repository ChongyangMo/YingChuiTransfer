import Foundation
#if os(iOS)
import UIKit
#endif

extension TransferService {
    func loadCachedPeers() {
        let file = root.appendingPathComponent("last_peers.json")
        if let data = try? Data(contentsOf: file),
           let loaded = try? JSONDecoder().decode([Peer].self, from: data) {
            cachedPeers = loaded
        }
    }

    func saveCachedPeers(_ list: [Peer]) {
        guard !list.isEmpty else { return }
        let file = root.appendingPathComponent("last_peers.json")
        if let data = try? JSONEncoder().encode(list) {
            try? data.write(to: file, options: .atomic)
        }
    }

    func loadHistory(migratingFrom previousRoot: URL? = nil) {
        let history = root.appendingPathComponent("history.json")
        guard FileManager.default.fileExists(atPath: history.path) else { return }
        do {
            let loaded = try coordinatedReadHistory(at: history)
            rows = loaded
            if let previous = previousRoot {
                for index in rows.indices {
                    if let path = rows[index].path, path.hasPrefix(previous.path + "/") {
                        rows[index].path = root.path + path.dropFirst(previous.path.count)
                    }
                }
            }
            sortRows()
        } catch {
            self.error = "接收记录读取失败：\(error.localizedDescription)"
        }
    }

    func reloadHistoryFromDisk() {
        let history = root.appendingPathComponent("history.json")
        guard FileManager.default.fileExists(atPath: history.path) else { return }
        guard let diskRows = try? coordinatedReadHistory(at: history) else { return }
        let activeRows = rows.filter { !$0.finished }
        var merged: [String: TransferRow] = [:]
        for row in diskRows { merged[row.id] = row }
        for row in activeRows { merged[row.id] = row }
        rows = Array(merged.values)
        sortRows()
    }

    func saveHistory(replacingAll: Bool = false) {
        let history = root.appendingPathComponent("history.json")
        let finishedRows = rows.filter(\.finished)
        do {
            var coordinatorError: NSError?
            var writeError: Error?
            let coordinator = NSFileCoordinator()
            coordinator.coordinate(writingItemAt: history, options: .forReplacing, error: &coordinatorError) { url in
                do {
                    let finalRows: [TransferRow]
                    if replacingAll {
                        finalRows = finishedRows
                    } else if FileManager.default.fileExists(atPath: url.path),
                              let existing = try? JSONDecoder().decode([TransferRow].self, from: Data(contentsOf: url)) {
                        // 合并磁盘记录，防止主应用与分享扩展并发写回互相覆盖。
                        var merged: [String: TransferRow] = [:]
                        for item in existing { merged[item.id] = item }
                        for item in finishedRows { merged[item.id] = item }
                        finalRows = Array(merged.values).sorted {
                            if $0.pinned != $1.pinned { return $0.pinned && !$1.pinned }
                            return $0.started > $1.started
                        }
                    } else {
                        finalRows = finishedRows
                    }
                    try JSONEncoder().encode(finalRows).write(to: url, options: .atomic)
                } catch {
                    writeError = error
                }
            }
            if let coordinatorError { throw coordinatorError }
            if let writeError { throw writeError }
        } catch {
            self.error = "保存接收记录失败：\(error.localizedDescription)"
        }
    }

    private func coordinatedReadHistory(at history: URL) throws -> [TransferRow] {
        var coordinatorError: NSError?
        var result: Result<[TransferRow], Error>?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: history, options: [], error: &coordinatorError) { url in
            result = Result {
                let data = try Data(contentsOf: url)
                return try JSONDecoder().decode([TransferRow].self, from: data)
            }
        }
        if let coordinatorError { throw coordinatorError }
        guard let result else { return [] }
        return try result.get()
    }

    func importShared() {
        let manifest = root.appendingPathComponent("share.json")
        guard FileManager.default.fileExists(atPath: manifest.path) else { return }
        do {
            let value = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any]
            guard let value else { throw CocoaError(.fileReadCorruptFile) }
            text = value["text"] as? String ?? ""
            attachments = (value["paths"] as? [String] ?? []).map { URL(fileURLWithPath: $0) }
            try FileManager.default.removeItem(at: manifest)
        } catch {
            self.error = "读取分享内容失败：\(error.localizedDescription)"
        }
    }

    func saveSettings() {
        do {
            try JSONEncoder().encode(settings).write(to: root.appendingPathComponent("settings.json"), options: .atomic)
        } catch {
            self.error = "保存配置失败：\(error.localizedDescription)"
        }
    }

    #if os(iOS)
    static func defaultDeviceAlias() -> String {
        let systemName = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let genericModel = UIDevice.current.model
        if !systemName.isEmpty && systemName != genericModel {
            return systemName
        }
        return hardwareMarketingName() ?? (systemName.isEmpty ? genericModel : systemName)
    }

    private static func hardwareMarketingName() -> String? {
        var systemInfo = utsname()
        uname(&systemInfo)
        let identifier = withUnsafePointer(to: &systemInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
        let table: [String: String] = [
            "iPhone18,1": "iPhone 17 Pro",
            "iPhone18,2": "iPhone 17 Pro Max",
            "iPhone18,3": "iPhone 17",
            "iPhone18,4": "iPhone Air",
            "iPhone17,1": "iPhone 16 Pro",
            "iPhone17,2": "iPhone 16 Pro Max",
            "iPhone17,3": "iPhone 16",
            "iPhone17,4": "iPhone 16 Plus",
            "iPhone17,5": "iPhone 16e",
            "iPhone16,1": "iPhone 15 Pro",
            "iPhone16,2": "iPhone 15 Pro Max",
            "iPhone15,4": "iPhone 15",
            "iPhone15,5": "iPhone 15 Plus",
            "iPhone15,2": "iPhone 14 Pro",
            "iPhone15,3": "iPhone 14 Pro Max",
            "iPhone14,7": "iPhone 14",
            "iPhone14,8": "iPhone 14 Plus",
            "iPhone14,2": "iPhone 13 Pro",
            "iPhone14,3": "iPhone 13 Pro Max",
            "iPhone14,4": "iPhone 13 mini",
            "iPhone14,5": "iPhone 13",
            "iPhone13,1": "iPhone 12 mini",
            "iPhone13,2": "iPhone 12",
            "iPhone13,3": "iPhone 12 Pro",
            "iPhone13,4": "iPhone 12 Pro Max",
            "iPad11,3": "iPad Air",
            "iPad11,4": "iPad Air",
            "iPad13,1": "iPad Air",
            "iPad13,2": "iPad Air",
            "iPad13,16": "iPad Air",
            "iPad13,17": "iPad Air",
            "iPad14,8": "iPad Air 11\"",
            "iPad14,9": "iPad Air 11\"",
            "iPad14,10": "iPad Air 13\"",
            "iPad14,11": "iPad Air 13\"",
            "iPad16,3": "iPad Pro 11\"",
            "iPad16,4": "iPad Pro 11\"",
            "iPad16,5": "iPad Pro 13\"",
            "iPad16,6": "iPad Pro 13\""
        ]
        return table[identifier]
    }
    #endif
}
