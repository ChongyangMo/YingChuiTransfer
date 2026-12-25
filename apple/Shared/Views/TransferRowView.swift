import SwiftUI
#if os(macOS)
import AppKit
#endif

struct TransferRowView: View {
    let row: TransferRow
    @ObservedObject var service: TransferService
    @State private var existingFileURLs: [URL] = []
    @State private var copiedFeedback = false

    private var directionIcon: String {
        row.direction == "send" ? "arrow.up.right" : "arrow.down.left"
    }

    private var directionColor: Color {
        if row.text != nil { return .purple }
        return row.direction == "send" ? .accentColor : .green
    }

    private var subtitleText: String {
        var parts = [copiedFeedback ? "已复制" : row.state]
        if row.size > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: row.size, countStyle: .file))
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            leadingThumbnail

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(row.text ?? row.name)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(row.text != nil ? 2 : 1)
                    Spacer(minLength: 4)
                    if row.pinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.orange)
                    }
                    Text(row.started, style: .time)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                if !row.finished {
                    ProgressView(value: row.progress)
                        .padding(.vertical, 1)
                }

                HStack(spacing: 4) {
                    Image(systemName: directionIcon)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(directionColor)
                    Text(subtitleText)
                        .font(.caption)
                        .foregroundStyle(copiedFeedback ? Color.accentColor : Color.secondary)
                        .lineLimit(1)
                }
            }

            if !row.finished && row.direction == "send" {
                Button { Haptics.shared.play(.warning); service.command(["action": "cancel", "id": row.id]) } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("取消传输")
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture { handleTap() }
        .contextMenu {
            Button {
                Haptics.shared.play(.pin)
                withAnimation(.snappy(duration: 0.25)) {
                    service.togglePinRow(row.id)
                }
            } label: {
                Label(row.pinned ? "取消置顶" : "置顶", systemImage: row.pinned ? "pin.slash" : "pin")
            }
            if let text = row.text {
                Button { copyWithFeedback(text) } label: {
                    Label("复制文字", systemImage: "doc.on.doc")
                }
            } else if let url = existingFileURLs.first {
                Button {
                    Haptics.shared.play(.tap)
                    service.preview = url
                } label: {
                    Label("预览", systemImage: "eye")
                }
                Button {
                    Haptics.shared.play(.action)
                    service.stageExistingRowFiles(row)
                } label: {
                    Label("重新发送", systemImage: "paperplane")
                }
                ShareLink(item: url) {
                    Label("分享", systemImage: "square.and.arrow.up")
                }
                #if os(macOS)
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } label: {
                    Label("在访达显示", systemImage: "folder")
                }
                #endif
            }
            Divider()
            Button(role: .destructive) {
                Haptics.shared.play(.warning)
                withAnimation(.snappy(duration: 0.25)) {
                    service.deleteRow(row.id)
                }
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
        .task(id: "\(row.id)-\(row.finished)-\(service.cacheItemCount)") {
            let candidates = row.fileURLs
            guard !candidates.isEmpty else {
                existingFileURLs = []
                return
            }
            let alive = await Task.detached(priority: .utility) {
                candidates.filter { FileManager.default.fileExists(atPath: $0.path) }
            }.value
            if !Task.isCancelled {
                existingFileURLs = alive
            }
        }
    }

    @ViewBuilder
    private var leadingThumbnail: some View {
        ZStack(alignment: .bottomTrailing) {
            if let firstURL = existingFileURLs.first {
                FileThumbnail(url: firstURL)
                    .frame(width: 52, height: 52)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(.primary.opacity(0.06), lineWidth: 0.5))
            } else if row.text != nil {
                Image(systemName: "text.bubble.fill")
                    .font(.title3)
                    .foregroundStyle(.purple)
                    .frame(width: 52, height: 52)
                    .background(Color.purple.opacity(0.11), in: RoundedRectangle(cornerRadius: 10))
            } else {
                Image(systemName: row.fileURLs.isEmpty ? directionIcon : "photo")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(width: 52, height: 52)
                    .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
            }

            if existingFileURLs.count > 1 {
                Text("\(existingFileURLs.count)")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(.black.opacity(0.65), in: Capsule())
                    .padding(3)
            }
        }
    }

    private func handleTap() {
        if let text = row.text {
            copyWithFeedback(text)
        } else if let url = existingFileURLs.first {
            Haptics.shared.play(.tap)
            service.preview = url
        }
    }

    private func copyWithFeedback(_ text: String) {
        service.copy(text)
        Haptics.shared.play(.complete)
        withAnimation(.easeInOut(duration: 0.15)) {
            copiedFeedback = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation(.easeInOut(duration: 0.2)) {
                copiedFeedback = false
            }
        }
    }
}
