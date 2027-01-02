import SwiftUI

struct TransferProgressView: View {
    let title: LocalizedStringKey
    let completed: Int
    let total: Int
    var glassesPercent: Int?

    var body: some View {
        ProgressView(value: Double(completed), total: Double(total)) {
            Text(title)
        } currentValueLabel: {
            HStack {
                Text("\(Self.size(completed)) of \(Self.size(total))")
                if let glassesPercent {
                    Spacer()
                    Text("\(glassesPercent)% on glasses")
                }
            }
        }
        .monospacedDigit()
    }

    static func size(_ bytes: Int) -> String {
        bytes == 0 ? "0 KB" : ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
