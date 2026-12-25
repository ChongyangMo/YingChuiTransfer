import SwiftUI
import UniformTypeIdentifiers
import QuickLook
#if os(macOS)
import AppKit
#endif
#if os(iOS)
import PhotosUI
import UIKit
#endif

struct ContentView: View {
    @ObservedObject var service: TransferService
    var shareMode = false
    @State private var importing = false
    @State private var showTextComposer = false
    @State private var showClearHistoryConfirm = false
    @State private var isPullRefreshingHeader = false
    @FocusState private var textFocused: Bool
    #if os(iOS)
    @State private var photos: [PhotosPickerItem] = []
    @State private var showFastPhotoPicker = false
    @State private var showSystemPhotoPicker = false
    #endif

    private var hasPendingContent: Bool {
        !service.text.isEmpty || !service.attachments.isEmpty || service.importingPhotos
    }

    var body: some View {
        VStack(spacing: 0) {
            if let error = service.error {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red).padding(.top, 2)
                    Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                    Spacer(minLength: 8)
                    Button { Haptics.shared.play(.tap); service.error = nil } label: {
                        Image(systemName: "xmark").font(.caption.bold()).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭错误")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color.red.opacity(0.08))
                Divider()
            }

            deviceSection

            Divider()

            composerSection

            if !shareMode && !service.rows.isEmpty {
                Divider()
                List(service.rows) { row in
                    TransferRowView(row: row, service: service)
                        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            Button {
                                Haptics.shared.play(.pin)
                                withAnimation(.snappy(duration: 0.25)) {
                                    service.togglePinRow(row.id)
                                }
                            } label: {
                                Label(row.pinned ? "取消置顶" : "置顶", systemImage: row.pinned ? "pin.slash.fill" : "pin.fill")
                            }
                            .tint(row.pinned ? .gray : .orange)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                Haptics.shared.play(.warning)
                                withAnimation(.snappy(duration: 0.25)) {
                                    service.deleteRow(row.id)
                                }
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            if let text = row.text {
                                Button {
                                    service.copy(text)
                                    Haptics.shared.play(.complete)
                                } label: {
                                    Label("复制", systemImage: "doc.on.doc")
                                }
                                .tint(.blue)
                            } else if !row.fileURLs.isEmpty {
                                Button {
                                    Haptics.shared.play(.action)
                                    service.stageExistingRowFiles(row)
                                } label: {
                                    Label("重发", systemImage: "paperplane")
                                }
                                .tint(.blue)
                            }
                        }
                }
                .listStyle(.plain)
                .refreshable { await service.pullRefresh() }
                .ignoresSafeArea(.keyboard, edges: .bottom)
            } else if !service.rows.isEmpty {
                Divider()
                ForEach(service.rows.filter { !$0.finished }.prefix(1)) { row in
                    TransferRowView(row: row, service: service).padding(.horizontal, 16)
                }
            } else if !shareMode {
                ScrollView {
                    VStack(spacing: 6) {
                        #if os(iOS)
                        Text("下拉刷新附近设备")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .padding(.top, 32)
                        #else
                        Text("暂无记录")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .padding(.top, 32)
                        #endif
                    }
                    .frame(maxWidth: .infinity)
                }
                .refreshable { await service.pullRefresh() }
            } else {
                Spacer(minLength: 0)
            }
        }
        .navigationTitle("快传")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { toggleTextComposer() } label: {
                    Image(systemName: "character.zh")
                        .foregroundStyle((showTextComposer || !service.text.isEmpty) ? Color.accentColor : Color.primary)
                }
                .help(showTextComposer ? "收起文字输入" : "输入文字")
                .accessibilityLabel("输入文字")

                #if os(macOS)
                Button { service.refresh() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("刷新设备")
                .accessibilityLabel("刷新设备")
                .keyboardShortcut("r", modifiers: .command)
                #endif

                if !shareMode {
                    Button {
                        Haptics.shared.play(.warning)
                        showClearHistoryConfirm = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .disabled(!service.hasClearableHistory)
                    .help("清理历史记录")
                    .accessibilityLabel("清理历史记录")
                }

                if shareMode {
                    Button { Haptics.shared.play(.expand); service.showAddress = true } label: {
                        Image(systemName: "plus")
                    }
                    .help("添加设备")
                    .accessibilityLabel("添加设备")
                } else {
                    Button { Haptics.shared.play(.expand); service.showSettings = true } label: {
                        Image(systemName: "gearshape")
                    }
                    .help("设置")
                    .accessibilityLabel("设置")
                }
            }
        }
        .alert("清理历史记录？", isPresented: $showClearHistoryConfirm) {
            Button("取消", role: .cancel) { Haptics.shared.play(.tap) }
            Button("清理", role: .destructive) {
                Haptics.shared.play(.confirm)
                withAnimation(.snappy(duration: 0.25)) {
                    service.clearHistory()
                }
            }
        } message: {
            Text("仅清理记录，不删除已保存文件")
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): service.stage(urls)
            case .failure(let error): service.error = "选择文件失败：\(error.localizedDescription)"
            }
        }
        .sheet(item: $service.incoming) { incoming in ReceiveSheet(incoming: incoming, service: service) }
        .sheet(isPresented: $service.showSettings) { SettingsView(service: service) }
        .sheet(isPresented: $service.showAddress) {
            NavigationStack {
                AddressView(service: service, isSheet: true)
            }
            .frame(minWidth: 320, minHeight: 260)
        }
        .quickLookPreview($service.preview)
        .onDrop(of: [UTType.fileURL, UTType.image, UTType.movie], isTargeted: nil) { service.importDropped($0) }
        .overlay(alignment: .bottom) {
            if let toast = service.toast {
                HStack(spacing: 8) {
                    Image(systemName: toast.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .font(.body)
                        .foregroundStyle(toast.success ? .green : .red)
                    Text(toast.text)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(toast.success ? Color.green.opacity(0.28) : Color.red.opacity(0.28), lineWidth: 0.8))
                .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
                .padding(.horizontal, 20)
                .padding(.bottom, 18)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .onTapGesture { Haptics.shared.play(.collapse); service.dismissToast() }
            }
        }
        .animation(.snappy(duration: 0.25), value: service.toast)
        .onAppear {
            if !service.text.isEmpty {
                showTextComposer = true
            }
        }
        .onChange(of: service.text) { oldValue, value in
            if oldValue.isEmpty && !value.isEmpty && !showTextComposer {
                openTextComposer(focus: false)
            }
        }
        #if os(macOS)
        .frame(minWidth: 370, minHeight: 420)
        #else
        .sheet(isPresented: $showFastPhotoPicker) {
            FastPhotoPickerSheet(service: service) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    showSystemPhotoPicker = true
                }
            }
            .presentationDetents([.fraction(0.64)])
            .presentationContentInteraction(.scrolls)
            .presentationBackgroundInteraction(.enabled(upThrough: .fraction(0.64)))
        }
        .photosPicker(isPresented: $showSystemPhotoPicker, selection: $photos, maxSelectionCount: 100, matching: .any(of: [.images, .videos]), preferredItemEncoding: .current, photoLibrary: .shared())
        .onChange(of: photos) { _, items in
            guard !items.isEmpty else { return }
            photos = []
            service.stagePhotos(items)
        }
        #endif
    }

    @ViewBuilder
    private var deviceSection: some View {
        let visiblePeers = service.displayPeers
        VStack(spacing: 0) {
            if isPullRefreshingHeader {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("正在刷新…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 8)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
            if visiblePeers.isEmpty {
                HStack(spacing: 8) {
                    Spacer()
                    if !service.ready { ProgressView().controlSize(.small) }
                    #if os(iOS)
                    Text(service.ready ? "未发现附近设备，下拉刷新" : "正在连接…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    #else
                    Text(service.ready ? "未发现附近设备" : "正在连接…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    #endif
                    Spacer()
                }
                .padding(.vertical, 20)
            } else {
                let listContent = VStack(spacing: 6) {
                    ForEach(visiblePeers) { peer in
                        let isSelected = service.selected == peer.id
                        let isOnline = service.isPeerOnline(peer.id)
                        Button {
                            if service.selected != peer.id {
                                Haptics.shared.play(.deviceSwitch)
                                service.selected = peer.id
                            } else {
                                Haptics.shared.play(.tap)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: peer.mobile ? "iphone" : "desktopcomputer")
                                    .font(.title3)
                                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                                    .frame(width: 28)
                                Text(peer.alias)
                                    .font(.body.weight(isSelected ? .medium : .regular))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer()
                                if peer.trusted {
                                    Image(systemName: "lock.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .accessibilityLabel("已记住")
                                }
                                if isSelected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.tint)
                                        .opacity(isOnline ? 1 : 0.45)
                                }
                            }
                            .opacity(isOnline ? 1 : 0.65)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 12)
                                    .fill(isSelected ? Color.accentColor.opacity(0.11) : Color.secondary.opacity(0.06))
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 12))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(peer.alias)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .animation(.easeInOut(duration: 0.2), value: visiblePeers.map(\.id))

                if visiblePeers.count > 3 {
                    ScrollView { listContent }
                        .frame(maxHeight: 184)
                        .refreshable { await service.pullRefresh() }
                } else {
                    listContent
                }
            }
        }
        .contentShape(Rectangle())
        .simultaneousGesture(
            DragGesture(minimumDistance: 28)
                .onEnded { value in
                    #if os(iOS)
                    guard !isPullRefreshingHeader,
                          value.translation.height > 44,
                          abs(value.translation.height) > abs(value.translation.width) * 1.4 else { return }
                    triggerHeaderPullRefresh()
                    #endif
                }
        )
        .animation(.snappy(duration: 0.22), value: isPullRefreshingHeader)
    }

    private func triggerHeaderPullRefresh() {
        isPullRefreshingHeader = true
        Task {
            await service.pullRefresh()
            isPullRefreshingHeader = false
        }
    }

    private var composerSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                TextField("输入要发送的文字…", text: $service.text, axis: .vertical)
                    .lineLimit(2...5)
                    .textFieldStyle(.plain)
                    .focused($textFocused)
                    .accessibilityLabel("发送文字")
                HStack(spacing: 10) {
                    Button { pasteText() } label: {
                        Label("粘贴", systemImage: "doc.on.clipboard")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.secondary.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    #if os(macOS)
                    .keyboardShortcut("v", modifiers: .command)
                    #endif

                    if !service.text.isEmpty {
                        Button("清空") { Haptics.shared.play(.tap); service.text = "" }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .buttonStyle(.plain)
                    }
                    Spacer()
                    Button { Haptics.shared.play(.collapse); closeTextComposer() } label: {
                        Text("收起")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(12)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            .frame(height: showTextComposer ? nil : 0, alignment: .top)
            .opacity(showTextComposer ? 1 : 0)
            .clipped()
            .allowsHitTesting(showTextComposer)
            .padding(.bottom, showTextComposer ? 10 : 0)

            if !service.attachments.isEmpty {
                FileStrip(urls: service.attachments, service: service, removable: true)
                    .padding(.bottom, 10)
            }

            if service.importingPhotos {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(service.pendingAutoSend ? "准备中…" : "读取中（\(max(1, service.importingPhotoCount))）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.bottom, 10)
            }

            HStack(spacing: 10) {
                #if os(iOS)
                if !shareMode {
                    Button { Haptics.shared.play(.expand); showFastPhotoPicker = true } label: {
                        Label("相册", systemImage: "photo.on.rectangle")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(Color.secondary.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                #endif

                Button { Haptics.shared.play(.tap); importing = true } label: {
                    Label("文件", systemImage: "paperclip")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Color.secondary.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)

                #if os(macOS)
                Button { service.paste() } label: {
                    Label("粘贴", systemImage: "doc.on.clipboard")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(Color.secondary.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
                .keyboardShortcut("v", modifiers: .command)
                #endif

                Spacer(minLength: 0)

                if hasPendingContent || showTextComposer {
                    Button(service.pendingAutoSend ? "等待发送" : "发送") {
                        textFocused = false
                        service.send()
                        if service.text.isEmpty { closeTextComposer() }
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.regular)
                    .disabled(!service.canSendToSelectedPeer || service.pendingAutoSend || (!service.importingPhotos && service.text.isEmpty && service.attachments.isEmpty))
                    .keyboardShortcut(.return, modifiers: .command)
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func pasteText() {
        #if os(iOS)
        if let pasted = UIPasteboard.general.string, !pasted.isEmpty {
            service.text = pasted
            Haptics.shared.play(.tap)
        }
        #else
        service.paste()
        #endif
    }

    private func toggleTextComposer() {
        if showTextComposer {
            Haptics.shared.play(.collapse)
            closeTextComposer()
        } else {
            Haptics.shared.play(.expand)
            openTextComposer(focus: true)
        }
    }

    private func openTextComposer(focus: Bool) {
        withAnimation(.spring(response: 0.32, dampingFraction: 0.9)) {
            showTextComposer = true
        }
        if focus {
            textFocused = true
        }
    }

    private func closeTextComposer() {
        textFocused = false
        withAnimation(.spring(response: 0.28, dampingFraction: 0.92)) {
            showTextComposer = false
        }
    }
}
