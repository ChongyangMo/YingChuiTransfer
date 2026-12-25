import SwiftUI
import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct StatusToast: Equatable {
    let id = UUID()
    let success: Bool
    let text: String
}

@MainActor
final class TransferService: ObservableObject {
    static let shared = TransferService()
    static let group = "group.com.chongyang.quicktransfer"

    @Published var peers: [Peer] = []
    @Published var cachedPeers: [Peer] = []
    @Published var selected: String? { didSet { settings.lastPeer = selected; saveSettings() } }
    @Published var text = ""
    @Published var attachments: [URL] = []
    @Published var importingPhotos = false
    @Published var importingPhotoCount = 0
    @Published var pendingAutoSend = false
    @Published var cacheSizeBytes: Int64 = 0
    @Published var cacheItemCount = 0
    @Published var rows: [TransferRow] = []
    @Published var incoming: Incoming?
    @Published var error: String?
    @Published var toast: StatusToast?
    @Published var ready = false
    @Published var settings: Settings
    @Published var showSettings = false
    @Published var showAddress = false
    @Published var preview: URL?

    /// 收到文件或文字时回调（名称或发送方，文字内容），iOS 用于后台通知。
    var onReceive: ((String, String?) -> Void)?
    let root: URL
    var pumpTask: Task<Void, Never>?
    var bonjour: BonjourDiscovery?
    var shouldPublishBonjour = true
    var hasStarted = false
    var outgoingDrafts: [String: (String, [URL])] = [:]
    var peerGraceTask: Task<Void, Never>?
    var toastTask: Task<Void, Never>?
    #if os(iOS)
    var photoImportBatches = 0
    #endif
    #if DEBUG
    lazy var verification = NativeVerification(service: self)
    #endif

    init() {
        #if os(macOS)
        root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("QuickTransfer", isDirectory: true)
        let alias = Host.current().localizedName ?? "Mac"
        let legacyRoot: URL? = nil
        #else
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.group) else {
            fatalError("共享容器不可用，请检查开发签名")
        }
        let previous = container.appendingPathComponent("QuickTransfer", isDirectory: true)
        let location = container.appendingPathComponent("Library/Application Support/QuickTransfer", isDirectory: true)
        do {
            if FileManager.default.fileExists(atPath: previous.path),
               !FileManager.default.fileExists(atPath: location.path) {
                try FileManager.default.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: previous, to: location)
            }
        } catch {
            fatalError("迁移存储失败：\(error.localizedDescription)")
        }
        root = location
        let alias = Self.defaultDeviceAlias()
        let legacyRoot: URL? = previous
        #endif

        let config = root.appendingPathComponent("settings.json")
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: config.path) {
                settings = try JSONDecoder().decode(Settings.self, from: Data(contentsOf: config))
                #if os(iOS)
                let trimmed = settings.alias.trimmingCharacters(in: .whitespacesAndNewlines)
                if (trimmed.isEmpty || trimmed == UIDevice.current.model) && alias != trimmed {
                    settings.alias = alias
                    try? JSONEncoder().encode(settings).write(to: config, options: .atomic)
                }
                #endif
            } else {
                settings = Settings(alias: alias)
            }
        } catch {
            settings = Settings(alias: alias)
            self.error = "配置读取失败：\(error.localizedDescription)"
        }

        selected = settings.lastPeer
        loadCachedPeers()
        loadHistory(migratingFrom: legacyRoot)
        startEventPump()
        cleanExpiredOutbox()
    }

    var displayPeers: [Peer] {
        guard !cachedPeers.isEmpty else { return peers }
        var merged: [String: Peer] = [:]
        for peer in cachedPeers { merged[peer.id] = peer }
        for peer in peers { merged[peer.id] = peer }
        return merged.values.sorted { $0.alias.localizedStandardCompare($1.alias) == .orderedAscending }
    }

    var hasClearableHistory: Bool {
        rows.contains(where: \.finished)
    }

    var canSendToSelectedPeer: Bool {
        ready && selected != nil && peers.contains(where: { $0.id == selected })
    }

    func isPeerOnline(_ id: String) -> Bool {
        ready && peers.contains(where: { $0.id == id })
    }

    func start(portOverride: UInt16? = nil, publishBonjour: Bool = true) {
        guard !hasStarted else { return }
        guard error == nil else { return }
        hasStarted = true
        shouldPublishBonjour = publishBonjour
        if !cachedPeers.isEmpty {
            schedulePeerGraceTimeout()
        }
        #if os(macOS)
        let mobile = false
        let model = "Mac"
        #else
        let mobile = true
        let model = UIDevice.current.model
        #endif
        sendJSON([
            "root": root.path,
            "alias": settings.alias,
            "model": model,
            "mobile": mobile,
            "port": portOverride ?? settings.port,
            "multicast": !mobile,
            "receivePolicy": settings.receivePolicy.rawValue
        ], to: qt_start)
    }

    func stop() {
        if !peers.isEmpty {
            cachedPeers = peers
            saveCachedPeers(peers)
        }
        peerGraceTask?.cancel()
        peerGraceTask = nil
        bonjour?.stop()
        bonjour = nil
        qt_stop_wait(1500)
        ready = false
        hasStarted = false
        peers = []
    }

    func schedulePeerGraceTimeout() {
        peerGraceTask?.cancel()
        peerGraceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.cachedPeers = []
            self.peerGraceTask = nil
        }
    }

    func probeDevice(host: String, port: UInt16) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        command(["action": "probe", "host": trimmed, "port": port])
        showToast(success: true, text: "正在连接 \(trimmed)…", haptic: .action)
    }

    func dismissToast() {
        toastTask?.cancel()
        toastTask = nil
        toast = nil
    }

    func showToast(success: Bool, text: String, haptic: HapticIntent? = nil) {
        toastTask?.cancel()
        let item = StatusToast(success: success, text: text)
        toast = item
        Haptics.shared.play(haptic ?? (success ? .complete : .failure))
        let duration: UInt64 = success ? 2_200_000_000 : 3_200_000_000
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: duration)
            guard !Task.isCancelled, let self, self.toast?.id == item.id else { return }
            self.toast = nil
            self.toastTask = nil
        }
    }

    func restart() {
        error = nil
        stop()
        start()
    }

    func refresh() {
        if ready {
            command(["action": "refresh"])
            bonjour?.refresh()
        } else {
            restart()
        }
    }

    func pullRefresh() async {
        Haptics.shared.play(.pullRefresh)
        refresh()
        try? await Task.sleep(nanoseconds: 350_000_000)
    }

    func send() {
        guard ready, let selected, peers.contains(where: { $0.id == selected }) else {
            error = "请选择在线设备"
            return
        }
        if importingPhotos {
            pendingAutoSend = true
            return
        }
        guard !text.isEmpty || !attachments.isEmpty else {
            error = "请选择文件或输入文字"
            return
        }
        pendingAutoSend = false
        Haptics.shared.play(.confirm)
        let id = UUID().uuidString
        outgoingDrafts[id] = (text, attachments)
        var value: [String: Any] = ["action": "send", "peer": selected, "id": id, "paths": attachments.map(\.path)]
        if !text.isEmpty { value["text"] = text }
        command(value)
        text = ""
        attachments = []
    }

    func removeAttachment(_ url: URL) {
        attachments.removeAll { $0 == url }
        if !importingPhotos && text.isEmpty && attachments.isEmpty {
            pendingAutoSend = false
        }
        if !isURLReferenced(url) {
            let root = self.root
            Task.detached(priority: .utility) {
                Self.deleteOutboxEntryIfOwned(url, root: root)
            }
        }
    }

    func answer(accept: Bool, remember: Bool) {
        guard let incoming else { return }
        command(["action": accept ? "accept" : "decline", "id": incoming.id, "remember": remember])
        self.incoming = nil
    }

    func stage(_ urls: [URL]) {
        #if os(macOS)
        attachments.append(contentsOf: urls)
        #else
        let root = self.root
        Task {
            do {
                let copied = try await Task.detached(priority: .userInitiated) {
                    try urls.map { url in
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        return try Self.copyToOutbox(url, root: root)
                    }
                }.value
                attachments.append(contentsOf: copied)
            } catch {
                self.error = "添加文件失败：\(error.localizedDescription)"
            }
        }
        #endif
    }

    func togglePinRow(_ id: String) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[index].pinned.toggle()
        sortRows()
        saveHistory()
    }

    func deleteRow(_ id: String) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        let removed = rows.remove(at: index)
        if !removed.finished && removed.direction == "send" {
            command(["action": "cancel", "id": id])
        }
        saveHistory(replacingAll: true)
        cleanupOrphanedOutboxFiles(removed.fileURLs)
    }

    func clearHistory() {
        let finishedRows = rows.filter(\.finished)
        guard !finishedRows.isEmpty else { return }
        rows.removeAll(where: \.finished)
        saveHistory(replacingAll: true)
        let urls = finishedRows.flatMap(\.fileURLs)
        cleanupOrphanedOutboxFiles(urls)
        showToast(success: true, text: "已清理历史记录")
    }

    func stageExistingRowFiles(_ row: TransferRow) {
        let alive = row.fileURLs.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !alive.isEmpty else { return }
        let existing = Set(attachments.map { $0.standardizedFileURL.path })
        let toAdd = alive.filter { !existing.contains($0.standardizedFileURL.path) }
        if !toAdd.isEmpty {
            attachments.append(contentsOf: toAdd)
        }
    }

    func sortRows() {
        rows.sort { a, b in
            if a.pinned != b.pinned { return a.pinned && !b.pinned }
            return a.started > b.started
        }
    }

    func trimRowsIfNeeded() {
        guard rows.count > 30 else { return }
        while rows.count > 30 {
            if let lastUnpinned = rows.lastIndex(where: { !$0.pinned }) {
                rows.remove(at: lastUnpinned)
            } else {
                rows.removeLast()
            }
        }
        cleanExpiredOutbox()
    }

    func removeRows(withIDs ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let before = rows.count
        rows.removeAll { ids.contains($0.id) }
        if rows.count != before {
            saveHistory(replacingAll: true)
        }
    }
}
