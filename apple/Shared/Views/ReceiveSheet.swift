import SwiftUI

struct ReceiveSheet: View {
    let incoming: Incoming
    @ObservedObject var service: TransferService
    @State private var remember = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(incoming.alias).font(.title3.bold())
            Text(
                incoming.text.map { String($0.prefix(250)) }
                    ?? "\(incoming.count) 个文件 · \(ByteCountFormatter.string(fromByteCount: incoming.size, countStyle: .file))"
            )
            .lineLimit(6)
            Toggle("记住此设备", isOn: $remember)
                .onChange(of: remember) { _, _ in Haptics.shared.play(.selection) }
            HStack {
                Button("拒绝", role: .cancel) {
                    Haptics.shared.play(.warning)
                    service.answer(accept: false, remember: false)
                }
                Spacer()
                Button("接收") {
                    Haptics.shared.play(.action)
                    service.answer(accept: true, remember: remember)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(minWidth: 300)
        .interactiveDismissDisabled()
    }
}
