import Foundation
import Testing

@testable import ReiNeoKit

@MainActor
struct AccessoryStreamTests {
    private func pipe() throws -> (input: InputStream, output: OutputStream) {
        var input: InputStream?
        var output: OutputStream?
        Stream.getBoundStreams(withBufferSize: 256, inputStream: &input, outputStream: &output)
        return try (#require(input), #require(output))
    }

    @Test func closingThePairDropsUnsentBytesAndIgnoresLateStreamEvents() throws {
        let input = InputStream(data: Data([1, 2]))
        let output = OutputStream.toMemory()
        var events = 0
        let streams = AccessoryStreams(input: input, output: output) { _ in events += 1 }
        streams.open()
        streams.write(Data([3, 4]), receipt: 1)
        streams.close()
        streams.stream(input, handle: [.openCompleted, .hasBytesAvailable])
        streams.stream(output, handle: [.openCompleted, .hasSpaceAvailable])
        streams.stream(input, handle: .endEncountered)
        #expect(!streams.isOpen)
        #expect(events == 0)
    }

    @Test func anUnresponsiveWriterFailsOnceEvenIfInputAndEnqueuesContinue() async throws {
        let sender = try pipe()
        let receiver = try pipe()
        var written = 0
        var read = 0
        var receipts: [UInt16] = []
        var failures: [String] = []
        let pair = AccessoryStreams(
            input: sender.input, output: receiver.output, writeTimeout: .milliseconds(200)
        ) { event in
            switch event {
            case .ready: break
            case .received(let bytes): read += bytes.count
            case .written(let bytes, let receipt):
                written += bytes.count
                if let receipt { receipts.append(receipt) }
            case .failed(let reason): failures.append(reason)
            }
        }
        for stream: Stream in [sender.output, receiver.input] {
            stream.schedule(in: .main, forMode: .common)
            stream.open()
        }
        defer {
            pair.close()
            for stream: Stream in [sender.output, receiver.input] {
                stream.remove(from: .main, forMode: .common)
                stream.close()
            }
        }
        pair.open()
        // Buffer a byte before either open callback. Test input even if the run loop
        // delivers the first writable event late during a concurrent test run.
        try #require(sender.output.write([1], maxLength: 1) == 1)
        pair.write(Data(repeating: 0, count: 1024), receipt: 11)
        let limit = ContinuousClock.now + .seconds(3)
        while failures.isEmpty {
            try #require(ContinuousClock.now < limit)
            if pair.isOpen {
                pair.write(Data([9]), receipt: 12)
                _ = sender.output.write([1], maxLength: 1)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(read > 0)
        #expect(written == 256)
        #expect(receipts.isEmpty)
        #expect(!pair.isOpen)
        pair.stream(receiver.output, handle: [.hasSpaceAvailable, .endEncountered])
        #expect(failures == ["MFi stopped accepting data."])
    }

    @Test func boundedStreamsMoveBytesInBothDirectionsAndCompleteReceiptsAtFrameBoundaries() async throws {
        let fromGlasses = try pipe()
        let toGlasses = try pipe()
        var opened = 0
        var received = Data()
        var sent = Data()
        var receipts: [Int: UInt16] = [:]
        var stopped = 0
        let streams = AccessoryStreams(
            input: fromGlasses.input, output: toGlasses.output, writeTimeout: .milliseconds(500)
        ) { event in
            switch event {
            case .ready: opened += 1
            case .received(let bytes):
                #expect(opened == 1)
                received.append(bytes)
            case .written(let bytes, let receipt):
                #expect(opened == 1)
                sent.append(bytes)
                if let receipt { receipts[sent.count] = receipt }
            case .failed: stopped += 1
            }
        }
        // Both ends of a bound pair need a run loop for subsequent space and byte events.
        for peer: Stream in [fromGlasses.output, toGlasses.input] {
            peer.schedule(in: .main, forMode: .common)
            peer.open()
        }
        defer {
            streams.close()
            for peer: Stream in [fromGlasses.output, toGlasses.input] {
                peer.remove(from: .main, forMode: .common)
                peer.close()
            }
        }
        streams.open()
        let early = [UInt8](repeating: 7, count: 30)
        #expect(fromGlasses.output.write(early, maxLength: early.count) == early.count)
        let first = Data(repeating: 0x31, count: 615)
        let second = Data(repeating: 0x72, count: 420)
        streams.write(first, receipt: 91)
        streams.write(second, receipt: 92)
        var read = Data()
        let limit = ContinuousClock.now + .seconds(3)
        while read.count < first.count + second.count || received.isEmpty {
            try #require(
                ContinuousClock.now < limit,
                "opened \(opened), received \(received.count), sent \(sent.count), read \(read.count), stopped \(stopped)"
            )
            try await Task.sleep(for: .milliseconds(5))
            if toGlasses.input.hasBytesAvailable {
                var chunk = [UInt8](repeating: 0, count: 143)
                let count = toGlasses.input.read(&chunk, maxLength: chunk.count)
                try #require(count > 0)
                read.append(contentsOf: chunk.prefix(count))
            }
        }
        #expect(received == Data(early))
        #expect(sent == first + second)
        #expect(read == sent)
        #expect(receipts == [615: 91, 1035: 92])
        try await Task.sleep(for: .milliseconds(550))
        #expect(opened == 1 && stopped == 0)

        fromGlasses.output.close()
        let timeout = ContinuousClock.now + .seconds(3)
        while stopped == 0 {
            try #require(ContinuousClock.now < timeout)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(stopped == 1)
        #expect(!streams.isOpen)
    }
}
