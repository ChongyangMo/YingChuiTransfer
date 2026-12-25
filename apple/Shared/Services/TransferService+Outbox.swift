import Foundation

extension TransferService {
    func isURLReferenced(_ url: URL) -> Bool {
        let target = url.standardizedFileURL.path
        if attachments.contains(where: { $0.standardizedFileURL.path == target }) { return true }
        if outgoingDrafts.values.contains(where: { $0.1.contains(where: { $0.standardizedFileURL.path == target }) }) {
            return true
        }
        if rows.contains(where: { $0.fileURLs.contains(where: { $0.standardizedFileURL.path == target }) }) {
            return true
        }
        return false
    }

    func activeOutboxFolders(includePinned: Bool = false) -> Set<String> {
        let outboxRoot = root.appendingPathComponent("outbox", isDirectory: true).standardizedFileURL
        let prefix = outboxRoot.path + "/"
        var keptFolders = Set<String>()
        let collect: (URL) -> Void = { url in
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(prefix) else { return }
            let remainder = path.dropFirst(prefix.count)
            if let folder = remainder.split(separator: "/").first {
                keptFolders.insert(String(folder))
            }
        }
        attachments.forEach(collect)
        outgoingDrafts.values.forEach { $0.1.forEach(collect) }
        if includePinned {
            rows.filter(\.pinned).forEach { $0.fileURLs.forEach(collect) }
        }
        return keptFolders
    }

    func cleanupOrphanedOutboxFiles(_ urls: [URL]) {
        let orphaned = urls.filter { !isURLReferenced($0) }
        guard !orphaned.isEmpty else { return }
        let root = self.root
        Task { [weak self] in
            await Task.detached(priority: .utility) {
                for url in orphaned {
                    Self.deleteOutboxEntryIfOwned(url, root: root)
                }
            }.value
            self?.refreshCacheStats()
        }
    }

    func refreshCacheStats() {
        let outboxRoot = root.appendingPathComponent("outbox", isDirectory: true).standardizedFileURL
        let active = activeOutboxFolders()
        Task { [weak self] in
            let stats = await Task.detached(priority: .utility) {
                Self.measureOutbox(at: outboxRoot, excluding: active)
            }.value
            self?.cacheItemCount = stats.count
            self?.cacheSizeBytes = stats.bytes
        }
    }

    func cleanExpiredOutbox() {
        let days = Settings.clampedRetentionDays(settings.cacheRetentionDays)
        let cutoff = Date().addingTimeInterval(-TimeInterval(days) * 86_400)
        let outboxRoot = root.appendingPathComponent("outbox", isDirectory: true).standardizedFileURL
        let active = activeOutboxFolders(includePinned: true)
        let snapshotRows = rows
        Task { [weak self] in
            let (stats, deadRowIDs) = await Task.detached(priority: .utility) {
                let fm = FileManager.default
                let keys: Set<URLResourceKey> = [.contentModificationDateKey, .creationDateKey]
                if let entries = try? fm.contentsOfDirectory(at: outboxRoot, includingPropertiesForKeys: Array(keys)) {
                    for entry in entries where !active.contains(entry.lastPathComponent) {
                        let values = try? entry.resourceValues(forKeys: keys)
                        let modified = values?.contentModificationDate ?? values?.creationDate
                        if let modified, modified < cutoff {
                            try? fm.removeItem(at: entry)
                        }
                    }
                }
                let measured = Self.measureOutbox(at: outboxRoot, excluding: active)
                let dead = Self.findDeadFileRowIDs(in: snapshotRows)
                return (measured, dead)
            }.value
            guard let self else { return }
            self.cacheItemCount = stats.count
            self.cacheSizeBytes = stats.bytes
            self.removeRows(withIDs: deadRowIDs)
        }
    }

    func clearOutboxCacheNow() {
        let outboxRoot = root.appendingPathComponent("outbox", isDirectory: true).standardizedFileURL
        let active = activeOutboxFolders(includePinned: false)
        let snapshotRows = rows
        Task { [weak self] in
            let (stats, deadRowIDs) = await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                if let entries = try? fm.contentsOfDirectory(at: outboxRoot, includingPropertiesForKeys: nil) {
                    for entry in entries where !active.contains(entry.lastPathComponent) {
                        try? fm.removeItem(at: entry)
                    }
                }
                let measured = Self.measureOutbox(at: outboxRoot, excluding: active)
                let dead = Self.findDeadFileRowIDs(in: snapshotRows)
                return (measured, dead)
            }.value
            guard let self else { return }
            self.cacheItemCount = stats.count
            self.cacheSizeBytes = stats.bytes
            self.removeRows(withIDs: deadRowIDs)
            Haptics.shared.play(.complete)
        }
    }

    nonisolated static func findDeadFileRowIDs(in rows: [TransferRow]) -> Set<String> {
        let fm = FileManager.default
        var dead = Set<String>()
        for row in rows {
            guard row.finished, row.text == nil else { continue }
            let urls = row.fileURLs
            guard !urls.isEmpty else { continue }
            let hasAnyAlive = urls.contains { fm.fileExists(atPath: $0.path) }
            if !hasAnyAlive {
                dead.insert(row.id)
            }
        }
        return dead
    }

    nonisolated static func measureOutbox(at outboxRoot: URL, excluding active: Set<String>) -> (count: Int, bytes: Int64) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: outboxRoot, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey]) else {
            return (0, 0)
        }
        var count = 0
        var total: Int64 = 0
        for entry in entries where !active.contains(entry.lastPathComponent) {
            count += 1
            if let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory, isDir {
                if let enumerator = fm.enumerator(at: entry, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) {
                    for case let file as URL in enumerator {
                        let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                        if values?.isRegularFile == true {
                            total += Int64(values?.fileSize ?? 0)
                        }
                    }
                }
            } else {
                let size = (try? entry.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                total += Int64(size)
            }
        }
        return (count, total)
    }

    nonisolated static func deleteOutboxEntryIfOwned(_ url: URL, root: URL) {
        let outboxRoot = root.appendingPathComponent("outbox", isDirectory: true).standardizedFileURL
        let prefix = outboxRoot.path + "/"
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(prefix) else { return }
        let remainder = path.dropFirst(prefix.count)
        guard let folder = remainder.split(separator: "/").first else { return }
        try? FileManager.default.removeItem(at: outboxRoot.appendingPathComponent(String(folder), isDirectory: true))
    }

    nonisolated static func copyToOutbox(_ source: URL, root: URL) throws -> URL {
        let dir = root.appendingPathComponent("outbox").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let destination = dir.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: destination)
        return destination
    }
}
