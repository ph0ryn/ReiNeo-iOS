import Foundation

/// Match the recognized phrase near the current line. Keep original UTF-8 byte offsets
/// even when punctuation, spaces or accents differ in the transcript.
struct PromptReader {
    private var letters: [Character] = []
    private var positions: [PromptPosition] = []
    private var lines: [Int] = [0]
    private var cursor = 0
    private var last: [Character] = []
    let length: Int

    init(_ text: String, mode: PromptMode) {
        var total = 0
        var lineStart = 0
        for character in text {
            total += character.utf8.count
            if character.isNewline {
                lineStart = total
                lines.append(total)
            }
            if mode == .followSpeech, character.isLetter || character.isNumber {
                let normalized = Self.normalize(String(character))
                letters.append(contentsOf: normalized)
                positions.append(
                    contentsOf: repeatElement(
                        PromptPosition(page: lineStart, highlight: total), count: normalized.count))
            }
        }
        length = total
    }

    private static func normalize(_ text: String) -> [Character] {
        text.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
        .filter { $0.isLetter || $0.isNumber }.map { $0 }
    }

    mutating func hear(_ text: String) -> PromptPosition? {
        let query = Array(Self.normalize(text).suffix(100))
        guard query.count >= 2, query != last else { return nil }
        let first = max(0, cursor - query.count + 1)
        let lastStart = min(cursor + 160, letters.count - query.count)
        guard first <= lastStart else { return nil }
        for i in first...lastStart where letters[i] == query[0] && letters[i...].starts(with: query) {
            cursor = i + query.count
            last = query
            return positions[cursor - 1]
        }
        return nil
    }

    mutating func seek(_ value: Int) {
        var low = 0
        var high = positions.count
        while low < high {
            let middle = (low + high) / 2
            if positions[middle].highlight <= value { low = middle + 1 } else { high = middle }
        }
        cursor = low
        last = []
    }

    mutating func move(from position: PromptPosition, forward: Bool) -> PromptPosition? {
        let step = forward ? lines.first(where: { $0 > position.page }) : lines.last(where: { $0 < position.page })
        guard let step, step < length else { return nil }
        seek(step)
        return PromptPosition(page: step, highlight: step)
    }
}
