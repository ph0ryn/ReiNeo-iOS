import AVFAudio
import ReiNeoKit
import SwiftUI

struct RecordingPlayer: View {
    @Environment(GlassesModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let entry: SavedRecording
    @State private var file: URL?
    @State private var player: RecordingPlayback?
    @State private var playing = false
    @State private var position: TimeInterval = 0
    @State private var confirming = false
    @State private var issue: String?

    var body: some View {
        List {
            Section {
                VStack(spacing: 15) {
                    Image(systemName: "waveform")
                        .font(.system(size: 54))
                        .foregroundStyle(.red.gradient)
                        .symbolEffect(.variableColor.iterative, isActive: playing)
                        .accessibilityHidden(true)
                    Text(entry.started.formatted(date: .abbreviated, time: .shortened))
                        .font(.headline)
                    if !entry.complete {
                        Label("Recording interrupted", systemImage: "exclamationmark.circle")
                            .foregroundStyle(.orange)
                    }
                    VStack(spacing: 4) {
                        Slider(value: Binding(get: { position }, set: seek), in: 0...entry.duration)
                            .accessibilityLabel("Playback position")
                            .accessibilityValue(recordingTime(position))
                            .disabled(player == nil)
                        HStack {
                            Text(recordingTime(position))
                            Spacer()
                            Text(recordingTime(entry.duration))
                        }
                        .monospacedDigit()
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 20) {
                        Button("Back 10 Seconds", systemImage: "gobackward.10") { seek(position - 10) }
                        Button(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill") {
                            if !playing && position >= entry.duration { seek(0) }
                            playing.toggle()
                        }
                        .buttonStyle(.glassProminent)
                        .accessibilityIdentifier("play-recording")
                        Button("Forward 10 Seconds", systemImage: "goforward.10") { seek(position + 10) }
                    }
                    .buttonStyle(.glass)
                    .labelStyle(.iconOnly)
                    .controlSize(.large)
                    .disabled(player == nil)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical)
                if let issue { Text(issue).foregroundStyle(.red) }
            }
            if !entry.markers.isEmpty {
                Section("Markers") {
                    ForEach(entry.markers.indices, id: \.self) { index in
                        Button {
                            seek(entry.markers[index])
                        } label: {
                            LabeledContent {
                                Text(recordingTime(entry.markers[index])).monospacedDigit()
                            } label: {
                                Label("Marker \(index + 1)", systemImage: "flag.fill")
                            }
                        }.disabled(player == nil)
                    }
                }
            }
            Section {
                Button("Delete Voice Memo", systemImage: "trash", role: .destructive) {
                    confirming = true
                }
            }
        }
        .navigationTitle("Voice Memo")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let file {
                ShareLink(item: file)
            }
        }
        .alert("Delete this voice memo from your iPhone?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Delete Voice Memo", role: .destructive) {
                playing = false
                Task {
                    await player?.pause()
                    do {
                        try await model.runtime.deleteRecording(entry.id)
                        dismiss()
                    } catch { issue = error.localizedDescription }
                }
            }
        } message: {
            Text("The copy on your glasses won’t be affected.")
        }
        .task {
            let url = await model.runtime.recordings.audioURL(entry.id)
            file = url
            do {
                player = try await RecordingPlayback.open(url)
            } catch { issue = "Couldn’t open the voice memo for playback." }
        }
        .task(id: playing) {
            guard let player else { return }
            guard playing else {
                await player.pause()
                return
            }
            guard await player.play(from: position) else {
                if Task.isCancelled { return }
                playing = false
                issue = "Couldn’t start playback."
                return
            }
            issue = nil
            while !Task.isCancelled {
                let progress = await player.progress
                guard !Task.isCancelled else { return }
                position = progress.time
                if !progress.playing {
                    playing = false
                    return
                }
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            }
        }
        .onDisappear {
            Task { await player?.pause() }
            playing = false
        }
    }

    private func seek(_ seconds: TimeInterval) {
        position = min(entry.duration, max(0, seconds))
        if playing { Task { await player?.seek(to: position) } }
    }
}

/// Audio session activation and file I/O can block. Keep both off the main actor.
private actor RecordingPlayback {
    private let player: AVAudioPlayer
    private init(_ url: URL) throws { player = try AVAudioPlayer(contentsOf: url) }

    @concurrent static func open(_ url: URL) async throws -> RecordingPlayback {
        try RecordingPlayback(url)
    }

    var progress: (playing: Bool, time: TimeInterval) { (player.isPlaying, player.currentTime) }

    func seek(to seconds: TimeInterval) { player.currentTime = seconds }
    func pause() { player.pause() }
    func play(from seconds: TimeInterval) -> Bool {
        guard !Task.isCancelled else { return false }
        seek(to: seconds)
        return player.play()
    }
}
