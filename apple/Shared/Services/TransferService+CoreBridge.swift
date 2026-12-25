import Foundation

extension TransferService {
    func startEventPump() {
        pumpTask?.cancel()
        pumpTask = Task.detached(priority: .userInitiated) { [weak self] in
            while !Task.isCancelled {
                if qt_wait(250) == 0 {
                    continue
                }
                var batch: [Data] = []
                for _ in 0..<64 {
                    guard let pointer = qt_poll() else { break }
                    batch.append(Data(String(cString: pointer).utf8))
                    qt_free(pointer)
                }
                if !batch.isEmpty {
                    await MainActor.run { [weak self] in
                        self?.consumeBatch(batch)
                    }
                }
            }
        }
    }

    func command(_ value: [String: Any]) {
        sendJSON(value, to: qt_command)
    }

    func sendJSON(_ value: [String: Any], to call: (UnsafePointer<CChar>?) -> Void) {
        do {
            let data = try JSONSerialization.data(withJSONObject: value)
            guard let json = String(data: data, encoding: .utf8) else {
                throw CocoaError(.fileReadInapplicableStringEncoding)
            }
            json.withCString { call($0) }
        } catch {
            self.error = "操作失败：\(error.localizedDescription)"
        }
    }

    private func consumeBatch(_ batch: [Data]) {
        for data in batch {
            do {
                guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                consume(value)
            } catch {
                self.error = "读取传输状态失败：\(error.localizedDescription)"
            }
        }
    }

    private func consume(_ value: [String: Any]) {
        let type = value["type"] as? String ?? ""
        let id = value["id"] as? String ?? ""
        switch type {
        case "ready":
            ready = true
            let port = (value["port"] as? NSNumber)?.uint16Value ?? settings.port
            bonjour?.stop()
            bonjour = BonjourDiscovery(
                alias: settings.alias,
                port: port,
                publish: shouldPublishBonjour,
                discovered: { [weak self] host, discoveredPort in
                    self?.command(["action": "probe", "host": host, "port": discoveredPort])
                },
                onError: { [weak self] message in
                    self?.error = message
                }
            )
            bonjour?.start()
            importShared()
        case "devices":
            do {
                let data = try JSONSerialization.data(withJSONObject: value["devices"] ?? [])
                peers = try JSONDecoder().decode([Peer].self, from: data)
                    .sorted { $0.alias.localizedStandardCompare($1.alias) == .orderedAscending }
                if !peers.isEmpty {
                    saveCachedPeers(peers)
                    let onlineIDs = Set(peers.map(\.id))
                    if !cachedPeers.isEmpty && cachedPeers.allSatisfy({ onlineIDs.contains($0.id) }) {
                        cachedPeers = []
                        peerGraceTask?.cancel()
                        peerGraceTask = nil
                    }
                }
                if selected == nil, displayPeers.count == 1 {
                    selected = displayPeers[0].id
                }
            } catch {
                self.error = "读取设备失败：\(error.localizedDescription)"
            }
        case "offline":
            peers.removeAll { $0.id == id }
        case "incoming":
            incoming = Incoming(
                id: id,
                alias: value["alias"] as? String ?? "",
                count: value["count"] as? Int ?? 0,
                size: (value["size"] as? NSNumber)?.int64Value ?? 0,
                text: value["text"] as? String
            )
            #if os(macOS)
            MacAppDelegate.showMainWindow()
            #endif
        case "dismiss":
            if incoming?.id == id { incoming = nil }
        case "transfer":
            rows.insert(
                TransferRow(
                    id: id,
                    name: value["name"] as? String ?? "",
                    size: (value["size"] as? NSNumber)?.int64Value ?? 0,
                    direction: value["direction"] as? String ?? "send",
                    paths: value["paths"] as? [String]
                ),
                at: 0
            )
            sortRows()
            trimRowsIfNeeded()
        case "progress":
            if let index = rows.firstIndex(where: { $0.id == id }), !rows[index].finished {
                rows[index].bytes = (value["bytes"] as? NSNumber)?.int64Value ?? 0
            }
        case "sent", "received":
            if type == "sent" {
                outgoingDrafts.removeValue(forKey: id)
                let peerName = (value["peer"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                showToast(success: true, text: peerName.isEmpty ? "发送成功" : "已发送至 \(peerName)")
            }
            if let index = rows.firstIndex(where: { $0.id == id }) {
                rows[index].finished = true
                rows[index].bytes = rows[index].size
                rows[index].state = type == "sent" ? "已发送" : "已接收"
                rows[index].path = value["path"] as? String
                saveHistory()
            }
            if type == "received" {
                onReceive?(value["name"] as? String ?? "", nil)
            }
        case "text":
            rows.insert(
                TransferRow(
                    id: id,
                    name: value["alias"] as? String ?? "文字",
                    size: 0,
                    direction: "receive",
                    state: "已接收",
                    text: value["text"] as? String,
                    finished: true
                ),
                at: 0
            )
            sortRows()
            trimRowsIfNeeded()
            saveHistory()
            onReceive?(value["alias"] as? String ?? "", value["text"] as? String ?? "")
        case "failed", "cancelled":
            if let draft = outgoingDrafts.removeValue(forKey: id), text.isEmpty, attachments.isEmpty {
                text = draft.0
                attachments = draft.1
            }
            if let index = rows.firstIndex(where: { $0.id == id }) {
                rows[index].finished = true
                rows[index].state = value["message"] as? String ?? "已取消"
            }
            if type == "failed" {
                let message = value["message"] as? String ?? "发送失败"
                error = message
                showToast(success: false, text: message)
            }
        case "error":
            error = value["message"] as? String
        default:
            break
        }
        #if DEBUG
        verification.event(value)
        #endif
    }
}
