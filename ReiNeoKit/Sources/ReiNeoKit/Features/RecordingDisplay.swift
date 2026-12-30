import Foundation

/// A short history of normalized packet levels, oldest first. No audio leaves the runtime.
public enum RecordingLevel: Equatable, Sendable {
    public static let capacity = 60
    case samples([Float])
    case unavailable
}

enum RecordingPage {
    case background, foreground, waveform
}

extension GlassesRuntime {
    public func recordingLevels() -> AsyncStream<RecordingLevel> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<RecordingLevel>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeRecordingDisplay(id) }
        }
        recordingDisplays[id] = continuation
        updateRecordingDisplay()
        return stream
    }

    private func removeRecordingDisplay(_ id: UUID) {
        recordingDisplays[id] = nil
        updateRecordingDisplay()
    }

    func updateRecordingDisplay() {
        guard let recording else { return }
        let phase = state.recording.phase
        let page: RecordingPage = !active ? .background : recordingDisplays.isEmpty ? .foreground : .waveform
        if page != .waveform || phase != .recording {
            stopRecordingMeter()
        } else if recording.meter == nil {
            recording.meter = RecordingMeter { [weak self] id, level in
                await self?.publishLevel(level, from: id)
            }
        }

        switch phase {
        case .idle, .preparing, .starting, .stopping: return
        case .recording, .pausing, .paused, .resuming: break
        }
        guard page != recording.display else { return }
        if sendSpeech(14, on: recording.link, try RecordingWire.foreground(active, viewing: page == .waveform))
            != nil
        {
            recording.display = page
        }
    }

    func stopRecordingMeter() {
        guard let recording, recording.meter != nil else { return }
        recording.meter = nil
        for display in recordingDisplays.values { display.yield(.samples([])) }
    }

    private func publishLevel(_ level: RecordingLevel, from id: UUID) {
        guard recording?.meter?.id == id else { return }
        for display in recordingDisplays.values { display.yield(level) }
    }
}

/// The display may skip stale packets. It never waits on or backpressures the recording sink.
final class RecordingMeter {
    let id: UUID
    private let input: AsyncStream<OpusBatch>.Continuation
    private let task: Task<Void, Never>

    init(deliver: @escaping @Sendable (UUID, RecordingLevel) async -> Void) {
        let id = UUID()
        self.id = id
        let (stream, continuation) = AsyncStream<OpusBatch>.makeStream(bufferingPolicy: .bufferingNewest(3))
        input = continuation
        task = Task.detached(priority: .utility) {
            var decoder = OpusMeter()
            var history: [Float] = []
            for await batch in stream {
                guard !Task.isCancelled else { return }
                do {
                    history.append(contentsOf: try decoder.levels(in: batch))
                    let excess = history.count - RecordingLevel.capacity
                    if excess > 0 { history.removeFirst(excess) }
                    await deliver(id, .samples(history))
                } catch {
                    decoder = OpusMeter()
                    history.removeAll()
                    await deliver(id, .unavailable)
                }
            }
        }
    }

    func append(_ batch: OpusBatch) { input.yield(batch) }

    deinit {
        task.cancel()
        input.finish()
    }
}
