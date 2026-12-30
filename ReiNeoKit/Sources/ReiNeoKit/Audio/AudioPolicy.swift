import Foundation

enum AudioFeature: String, Sendable, CaseIterable {
    case captions, assistant, recording, teleprompter, answers, lifeLog, muse, office, rewind
}

struct AudioSession: Hashable, Sendable {
    let connection: UUID
    let id = UUID()
    let feature: AudioFeature
}

enum AudioConflict: Error, Equatable, Sendable {
    case permission, interrupted, noSource
    case inUse(AudioFeature)
    case confirm(AudioSession)
}

enum AudioPolicy {
    enum Allocation { case acquire, share, replace }

    static func decide(
        _ feature: AudioFeature, owner: AudioSession?, sharing source: AudioFeature?,
        available: Bool, permitted: Bool, interrupted: Bool,
        approved: AudioSession?
    ) throws(AudioConflict) -> Allocation {
        guard permitted else { throw AudioConflict.permission }
        guard !interrupted else { throw AudioConflict.interrupted }
        if let source {
            guard feature == .assistant, [.captions, .recording, .teleprompter].contains(source),
                owner?.feature == source, available
            else { throw AudioConflict.noSource }
            return .share
        }
        guard let owner else { return .acquire }
        switch (owner.feature, feature) {
        case (.assistant, .captions), (.lifeLog, .assistant), (.lifeLog, .captions): return .replace
        case (.captions, .answers):
            guard approved == owner else { throw AudioConflict.confirm(owner) }
            return .replace
        default: throw AudioConflict.inUse(owner.feature)
        }
    }
}
