import SwiftUI

struct AddressView: View {
    @ObservedObject var service: TransferService
    var isSheet = false
    var onConnected: (() -> Void)? = nil
    @State private var host = ""
    @State private var port: UInt16 = 53317
    @State private var showPort = false
    @FocusState private var hostFocused: Bool
    @Environment(\.dismiss) private var dismiss

    private var trimmedHost: String {
        host.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("IP 地址") {
                    TextField("192.168.1.100", text: $host)
                        .multilineTextAlignment(.trailing)
                        .autocorrectionDisabled()
                        .focused($hostFocused)
                        #if os(iOS)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        #endif
                }
                DisclosureGroup("端口（\(String(port))）", isExpanded: $showPort) {
                    LabeledContent("端口") {
                        TextField("53317", value: $port, format: .number.grouping(.never))
                            .multilineTextAlignment(.trailing)
                            .monospacedDigit()
                            #if os(iOS)
                            .keyboardType(.numberPad)
                            #endif
                    }
                }
                .onChange(of: showPort) { _, expanded in
                    Haptics.shared.play(expanded ? .expand : .collapse)
                }
            }

            Section {
                Button {
                    service.probeDevice(host: trimmedHost, port: port)
                    if let onConnected {
                        onConnected()
                    } else {
                        dismiss()
                    }
                } label: {
                    Text("连接")
                        .font(.body.weight(.medium))
                        .frame(maxWidth: .infinity, alignment: .center)
                }
                .disabled(trimmedHost.isEmpty)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("手动添加设备")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if isSheet {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { Haptics.shared.play(.collapse); dismiss() }
                }
            }
        }
        .onAppear {
            hostFocused = true
        }
    }
}
