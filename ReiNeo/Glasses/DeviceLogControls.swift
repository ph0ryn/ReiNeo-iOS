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
                if included > 0 { LabeledContent("Readable Ranges", value: included.formatted()) }
                if excluded > 0 { LabeledContent("Excluded Ranges", value: excluded.formatted()) }
                if included == 0 {
                    Label(
                        "The file passed verification, but it had no logs that could be shared safely.",
                        systemImage: "lock.shield"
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
                    "This may take a few minutes. Readable logs will be saved for your Mac. Private and unrecognized data is excluded."
                )
            } else {
                Text(
                    "This checks a diagnostic file from your glasses and discards it. To save readable logs, turn on Forward Logs before collecting."
                )
            }
        }
    }

    private func formatted(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
