import Foundation
import Testing

@testable import ReiNeoKit

struct OpusMeterTests {
    @Test func theMeterDecodesRealSilenceInsteadOfMeasuringCompressedBytes() throws {
        let sample = try OpusBatch(opusSilence + opusSilence + opusSilence)
        var meter = OpusMeter()
        let levels = try meter.levels(in: sample)
        #expect(levels.count == 3)
        #expect(levels.allSatisfy { $0 == 0 })
    }
}
