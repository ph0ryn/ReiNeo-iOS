import ReiNeoKit
import SwiftUI

extension RecordingState.Phase {
    var title: String {
        switch self {
        case .idle: "Ready"
        case .preparing: "Preparing…"
        case .starting: "Starting…"
        case .recording: "Recording"
        case .pausing: "Pausing…"
        case .paused: "Paused"
        case .resuming: "Resuming…"
        case .stopping: "Stopping…"
        }
    }
}

func recordingTime(_ seconds: Double) -> String {
    Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
}

struct RecordingsView: View {
    @Environment(GlassesModel.self) private var model
    @State private var entries: [SavedRecording]?
    @State private var error: String?

    private var state: RecordingState { model.state.recording }
    private var canStart: Bool {
        model.connected && model.info.microphone == true && model.info.apps.contains { $0.hasSuffix(".recorder") }
    }

    var body: some View {
        List {
            Section {
                if state.phase == .idle {
                    Button("Start Recording", systemImage: "record.circle.fill") {
                        Task { await model.runtime.startRecording() }
                    }
                    .accessibilityIdentifier("start-recording")
                    .disabled(!canStart)
                    .foregroundStyle(canStart ? Color.red : Color.secondary)
                } else {
                    RecorderControls()
                }
                Toggle(
                    "Allow Starts from Glasses",
                    isOn: Binding(
                        get: { state.allowFromGlasses },
                        set: { value in Task { await model.runtime.allowRecordingFromGlasses(value) } })
                )
                .accessibilityIdentifier("allow-recording")
                .disabled(!state.allowFromGlasses && !model.connected)
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if !model.connected {
                        Text("Connect your glasses to record.")
                    } else if model.info.microphone == false {
                        Text("Turn on the glasses microphone in Settings to record.")
                    } else if !canStart && state.phase == .idle {
                        Text("Waiting for the recorder and microphone settings.")
                    }
                    Text("Audio is saved on this iPhone. Ask for permission before you record someone.")
                    if model.state.mac.logs {
                        Text("Mac Link is also forwarding audio to your Mac.").foregroundStyle(.orange)
                    }
                }
            }
            if let issue = state.issue {
                Label(issue, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
            }
            if state.phase == .idle || entries?.isEmpty != true || error != nil {
                Section("On This iPhone") {
                    if state.pendingSaves > 0 && state.phase == .idle { ProgressView("Saving…") }
                    if let error {
                        Text(error).foregroundStyle(.secondary)
                        Button("Try Again") { Task { await load() } }
                    } else if let entries {
                        if entries.isEmpty && state.phase == .idle && state.pendingSaves == 0 {
                            ContentUnavailableView(
                                "No Recordings", systemImage: "waveform",
                                description: Text("Recordings from your glasses will appear here."))
                        }
                        ForEach(entries) { entry in
                            RecordingLink(entry: entry)
                        }
                    } else {
                        ProgressView()
                    }
                }
            }
            if model.connected {
                Section {
                    switch state.inventoryRead {
                    case .idle: EmptyView()
                    case .checking:
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Checking glasses…").foregroundStyle(.secondary)
                        }
                    case .failed(let reason):
                        Label(reason, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                    case .received(let inventory):
                        if inventory.pending && inventory.total == 0 {
                            Label("Pending recording data", systemImage: "waveform")
                        } else {
                            LabeledContent("Offline Recordings", value: String(inventory.total))
                        }
                        if inventory.pending, let size = inventory.bytes {
                            LabeledContent("On Glasses", value: size.formatted(.byteCount(style: .file)))
                        }
                    }
                    Button("Check Glasses", systemImage: "arrow.clockwise") {
                        Task { await model.runtime.checkRecordings() }
                    }
                    .disabled(state.inventoryRead == .checking)
                } footer: {
                    Text("Checking your glasses leaves their recordings in place.")
                }
            }
        }
        .navigationTitle("Recordings")
        .task(id: state.revision) { await load() }
        .task(id: model.connected) { if model.connected { await model.runtime.checkRecordings() } }
        .refreshable {
            await model.runtime.checkRecordings()
            await load()
        }
    }

    private func load() async {
        do {
            let items = try await model.runtime.recordings.list()
            if Task.isCancelled { return }
            entries = items.filter { $0.kind == .recording }
            error = nil
        } catch {
            if !Task.isCancelled { self.error = "Couldn’t load recordings. \(error.localizedDescription)" }
        }
    }
}

private struct RecorderControls: View {
    @Environment(GlassesModel.self) private var model
    private var state: RecordingState { model.state.recording }

    var body: some View {
        VStack(spacing: 14) {
            Text(state.phase.title).font(.headline).foregroundStyle(.secondary)
            Text(recordingTime(Double(state.seconds)))
                .font(.largeTitle.bold().monospacedDigit())
                .contentTransition(.numericText())
            RecordingWaveform()
            HStack(spacing: 18) {
                Button("Add Marker", systemImage: "flag.fill") {
                    Task { await model.runtime.markRecording() }
                }
                .disabled(state.phase != .recording)
                Button("Stop", systemImage: "stop.fill") {
                    Task { await model.runtime.stopRecording() }
                }
                .buttonStyle(.glassProminent)
                .tint(.red)
                .disabled(state.phase == .stopping)
                if state.phase == .paused {
                    Button("Resume", systemImage: "play.fill") {
                        Task { await model.runtime.resumeRecording() }
                    }
                } else {
                    Button("Pause", systemImage: "pause.fill") {
                        Task { await model.runtime.pauseRecording() }
                    }
                    .disabled(state.phase != .recording)
                }
            }
            .buttonStyle(.glass)
            .labelStyle(.iconOnly)
            .controlSize(.large)
            if state.markers > 0 {
                Label("\(state.markers)", systemImage: "flag.fill").foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical)
    }
}

private struct RecordingWaveform: View {
    @Environment(GlassesModel.self) private var model
    @State private var level: RecordingLevel = .samples([])

    var body: some View {
        Group {
            switch level {
            case .unavailable:
                Label("Audio level unavailable", systemImage: "waveform.slash")
                    .font(.subheadline).foregroundStyle(.secondary)
            case .samples(let samples):
                Canvas { context, size in
                    let step = size.width / CGFloat(RecordingLevel.capacity)
                    let width = step * 0.6
                    let offset = RecordingLevel.capacity - samples.count
                    for i in 0..<RecordingLevel.capacity {
                        let value = i < offset ? 0 : CGFloat(samples[i - offset])
                        let height = max(width, size.height * value)
                        let rect = CGRect(
                            x: (CGFloat(i) + 0.2) * step, y: (size.height - height) / 2,
                            width: width, height: height)
                        context.fill(
                            Path(roundedRect: rect, cornerRadius: width / 2),
                            with: .color(i < offset ? .secondary.opacity(0.35) : .red))
                    }
                }
                .accessibilityElement()
                .accessibilityLabel("Recording waveform")
                .accessibilityValue(description(samples))
                .accessibilityIdentifier("recording-waveform")
            }
        }
        .frame(minHeight: 56)
        .task {
            level = .samples([])
            for await update in await model.runtime.recordingLevels() { level = update }
        }
    }

    private func description(_ samples: [Float]) -> String {
        guard !samples.isEmpty else { return "No recent audio" }
        return samples.suffix(8).contains { $0 > 0.05 } ? "Audio detected" : "Quiet"
    }
}

struct RecordingLink: View {
    let entry: SavedRecording

    var body: some View {
        NavigationLink {
            RecordingPlayer(entry: entry)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "waveform").foregroundStyle(.red).font(.title2)
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.started.formatted(date: .abbreviated, time: .shortened)).font(.headline)
                    HStack {
                        Text(recordingTime(entry.duration)).monospacedDigit()
                        if !entry.markers.isEmpty { Label("\(entry.markers.count)", systemImage: "flag.fill") }
                        if !entry.complete { Text("Interrupted").foregroundStyle(.orange) }
                    }.font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        }
    }
}
