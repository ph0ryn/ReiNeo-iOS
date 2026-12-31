import Foundation

/// EASession supplies a distinct stream for each direction. Only advertise a usable link
/// once both have opened, including when input was already waiting for the output stream.
@MainActor
final class AccessoryStreams: NSObject, @preconcurrency StreamDelegate {
    enum Event {
        case ready
        case received(Data)
        case written(Data, UInt16?)
        case failed(String)
    }

    private let input: InputStream
    private let output: OutputStream
    static let writeTimeout: Duration = .seconds(8)
    private let report: (Event) -> Void
    private var queue = WriteQueue()
    private var stallCheck: Task<Void, Never>?
    private var opened: Set<ObjectIdentifier> = []
    private var active = false
    var isOpen: Bool { opened.count == 2 }

    init(input: InputStream, output: OutputStream, report: @escaping (Event) -> Void) {
        self.input = input
        self.output = output
        self.report = report
    }

    func open() {
        active = true
        for stream: Stream in [input, output] {
            stream.delegate = self
            stream.schedule(in: .main, forMode: .common)
            stream.open()
        }
    }

    func close() {
        guard active else { return }
        active = false
        stallCheck?.cancel()
        stallCheck = nil
        opened.removeAll()
        queue = WriteQueue()
        for stream: Stream in [input, output] {
            stream.delegate = nil
            stream.remove(from: .main, forMode: .common)
            stream.close()
        }
    }

    private func fail(_ reason: String) {
        close()
        report(.failed(reason))
    }

    enum EnqueueResult {
        case queued, notOpen, full
    }

    func write(_ bytes: Data, receipt: UInt16?) {
        guard active else { return }
        do { try queue.append(bytes, receipt: receipt) } catch {
            fail("MFi send queue is full.")
            return
        }
        flush()
    }

    func tryWrite(_ bytes: Data) -> EnqueueResult {
        guard active, isOpen else { return .notOpen }
        do { try queue.append(bytes, receipt: nil) } catch {
            return .full
        }
        flush()
        return .queued
    }

    private func flush(checkingForStall: Bool = false) {
        guard isOpen else { return }
        var progressed = false
        while output.hasSpaceAvailable, let bytes = queue.prefix(16_384) {
            let size = bytes.withUnsafeBytes { buffer -> Int in
                guard let base = buffer.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return output.write(base, maxLength: buffer.count)
            }
            if size < 0 {
                fail("The MFi write failed.")
                return
            }
            if size == 0 { break }
            progressed = true
            let receipt = queue.consume(size)
            report(.written(Data(bytes.prefix(size)), receipt))
        }
        if progressed {
            stallCheck?.cancel()
            stallCheck = nil
        }
        guard !queue.isEmpty else { return }
        if checkingForStall && !progressed {
            fail("MFi stopped accepting data.")
            return
        }
        guard stallCheck == nil else { return }
        stallCheck = Task { [weak self] in
            do { try await Task.sleep(for: Self.writeTimeout) } catch { return }
            // After background suspension, the stream may already be writable.
            guard !Task.isCancelled else { return }
            self?.flush(checkingForStall: true)
        }
    }

    private func readAvailable() {
        guard isOpen else { return }
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while input.hasBytesAvailable {
            let count = input.read(&buffer, maxLength: buffer.count)
            if count < 0 {
                fail("The MFi read failed.")
                return
            }
            if count == 0 { return }
            report(.received(Data(buffer.prefix(count))))
        }
    }

    func stream(_ stream: Stream, handle event: Stream.Event) {
        guard active, stream === input || stream === output else { return }
        if event.contains(.errorOccurred) {
            fail("The MFi stream closed.")
            return
        }
        if event.contains(.openCompleted), opened.insert(ObjectIdentifier(stream)).inserted, isOpen {
            report(.ready)
            flush()
            readAvailable()
        } else {
            if event.contains(.hasBytesAvailable) { readAvailable() }
            if event.contains(.hasSpaceAvailable) { flush() }
        }
        if active, event.contains(.endEncountered) { fail("The MFi stream closed.") }
    }
}
