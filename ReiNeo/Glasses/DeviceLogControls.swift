import ReiNeoKit
import SwiftUI

struct DeviceLogControls: View {
    @Environment(GlassesModel.self) private var model
    private var logs: GlassesLogs { model.state.glassesLogs }

    var body: some View {
        Section {
            switch logs {
            case .idle: EmptyView()
            case .preparing: ProgressView("Preparing on glasses…")
            case .receiving(let received, let total):
                ProgressView(value: Double(received), total: Double(total)) {
                    Text("Downloading")
                } currentValueLabel: {
                    Text("\(formatted(received)) of \(formatted(total))")
                }
                .monospacedDigit()
            case .inspecting: ProgressView("Checking diagnostics…")
            case .verified(let bytes, let included, let excluded):
                LabeledContent("Verified", value: formatted(bytes))
                if included > 0 { LabeledContent("Log Fragments", value: included.formatted()) }
                if excluded > 0 { LabeledContent("Excluded Ranges", value: excluded.formatted()) }
                if included == 0 {
                    Label(
                        "The file passed verification, but ReiNeo found no supported logs.",
                        systemImage: "info.circle"
                    )
                    .font(.footnote).foregroundStyle(.secondary)
                }
            case .failed(let message):
                Text(message).font(.callout).foregroundStyle(.red)
            }
            if logs.isBusy {
                Button("Cancel Download", role: .cancel) { Task { await model.runtime.cancelGlassesLogs() } }
            } else {
                Button("Collect Glasses Logs", systemImage: "arrow.down.doc") {
                    Task { await model.runtime.collectGlassesLogs() }
                }
                .disabled(!model.connected)
                .accessibilityIdentifier("collect-logs")
            }
        } header: {
            Text("Glasses Diagnostics")
        } footer: {
            if model.state.mac.logs {
                Text(
                    "Keep Share Logs on throughout the download to save diagnostics in communication logs. Logs may include credentials."
                )
            } else {
                Text(
                    "ReiNeo checks the diagnostic file and discards it. To save logs, turn on Share Logs before collecting."
                )
            }
        }
    }

    private func formatted(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
