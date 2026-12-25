import SwiftUI

struct SettingsView: View {
    @ObservedObject var service: TransferService
    @Environment(\.dismiss) private var dismiss
    @State private var showClearCacheConfirm = false
    @State private var showManualAdd = false
    @State private var initialAlias = ""
    @State private var initialPort: UInt16 = 53317
    @State private var initialPolicy: ReceivePolicy = .auto
    @State private var lastSliderHapticBucket = -1
    #if os(macOS)
    @State private var launchAtStartup = false
    #endif
    private let presetDays = [3, 7, 30, 365]

    private var retentionDaysBinding: Binding<Double> {
        Binding(
            get: { Double(service.settings.cacheRetentionDays) },
            set: {
                let next = Settings.clampedRetentionDays(Int($0.rounded()))
                if next != service.settings.cacheRetentionDays {
                    service.settings.cacheRetentionDays = next
                    let bucket = next / 5
                    if bucket != lastSliderHapticBucket {
                        lastSliderHapticBucket = bucket
                        Haptics.shared.play(.selection)
                    }
                }
            }
        )
    }

    private var connectionChanged: Bool {
        service.settings.alias != initialAlias
            || service.settings.port != initialPort
            || service.settings.receivePolicy != initialPolicy
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("设备名称") {
                        TextField("设备名称", text: $service.settings.alias)
                            .multilineTextAlignment(.trailing)
                    }
                    Picker("接收方式", selection: $service.settings.receivePolicy) {
                        ForEach(ReceivePolicy.allCases) { policy in
                            Text(policy.label).tag(policy)
                        }
                    }
                    #if os(macOS)
                    Toggle("开机自动启动", isOn: $launchAtStartup)
                        .onChange(of: launchAtStartup) { _, enabled in
                            do {
                                try AutoStartManager.setEnabled(enabled)
                            } catch {
                                service.error = "设置开机自启动失败：\(error.localizedDescription)"
                                launchAtStartup = AutoStartManager.isEnabled
                            }
                        }
                    #endif
                    Button {
                        Haptics.shared.play(.tap)
                        showManualAdd = true
                    } label: {
                        HStack {
                            Label("手动添加设备", systemImage: "network")
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if connectionChanged {
                        Button("应用并重连") {
                            saveAndDismiss(forceRestart: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                    }
                }

                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("缓存保留")
                            Spacer()
                            Text("\(service.settings.cacheRetentionDays) 天")
                                .font(.body.weight(.medium))
                                .foregroundStyle(.tint)
                                .monospacedDigit()
                        }
                        Slider(
                            value: retentionDaysBinding,
                            in: Double(Settings.minCacheRetentionDays)...Double(Settings.maxCacheRetentionDays)
                        )
                        .labelsHidden()
                        HStack(spacing: 8) {
                            ForEach(presetDays, id: \.self) { days in
                                let selected = service.settings.cacheRetentionDays == days
                                Button {
                                    Haptics.shared.play(.selection)
                                    service.settings.cacheRetentionDays = days
                                } label: {
                                    Text("\(days)天")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 6)
                                        .background(
                                            selected ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.1),
                                            in: Capsule()
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.vertical, 4)

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("发送缓存")
                            Text("\(service.cacheItemCount) 项 · \(ByteCountFormatter.string(fromByteCount: service.cacheSizeBytes, countStyle: .file))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("立即清理", role: .destructive) {
                            Haptics.shared.play(.warning)
                            showClearCacheConfirm = true
                        }
                        .buttonStyle(.borderless)
                        .disabled(service.cacheItemCount == 0)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationDestination(isPresented: $showManualAdd) {
                AddressView(service: service, onConnected: { dismiss() })
            }
            .navigationTitle("设置")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        saveAndDismiss(forceRestart: false)
                    }
                }
            }
            .alert("清除发送缓存？", isPresented: $showClearCacheConfirm) {
                Button("取消", role: .cancel) { Haptics.shared.play(.tap) }
                Button("清除", role: .destructive) {
                    Haptics.shared.play(.confirm)
                    service.clearOutboxCacheNow()
                }
            }
            .onAppear {
                initialAlias = service.settings.alias
                initialPort = service.settings.port
                initialPolicy = service.settings.receivePolicy
                lastSliderHapticBucket = service.settings.cacheRetentionDays / 5
                #if os(macOS)
                launchAtStartup = AutoStartManager.isEnabled
                #endif
                service.refreshCacheStats()
            }
        }
        .frame(minWidth: 340, minHeight: 380)
    }

    private func saveAndDismiss(forceRestart: Bool) {
        Haptics.shared.play(forceRestart || connectionChanged ? .confirm : .collapse)
        service.settings.cacheRetentionDays = Settings.clampedRetentionDays(service.settings.cacheRetentionDays)
        service.saveSettings()
        service.cleanExpiredOutbox()
        if forceRestart || connectionChanged {
            service.restart()
        }
        dismiss()
    }
}
