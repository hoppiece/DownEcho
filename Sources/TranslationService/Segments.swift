// Adapted from ClipBabel’s PLaMo prompt and document segmentation.
import Foundation
import NaturalLanguage

extension TranslationTarget {
    // Specification 5.1.7. When switching, all inputs (including prior pairs)
    // use the current segment's source first. All outputs then omit lang.
    func headers(for source: String, segmented: Bool) -> (String, String) {
        let lang = "<|plamo:key|>lang<|plamo:val|>"
        let input = "<|plamo:tag|>input"
        let speech = "<|plamo:key|>style<|plamo:val|>speech"
        let output = "<|plamo:tag|>output"
        let msg = "<|plamo:msg|>"
        switch self {
        case .automatic:
            var languages = "ja/en"
            if segmented {
                let recognizer = NLLanguageRecognizer()
                recognizer.languageConstraints = [.japanese, .english]
                recognizer.processString(source)
                if recognizer.dominantLanguage == .english { languages = "en/ja" }
            }
            return (input + lang + languages + speech + msg, output + msg)
        case .japanese, .english:
            return (input + speech + msg, output + lang + (self == .japanese ? "ja" : "en") + msg)
        }
    }
}

struct Segment {
    let original: String
    let tokens: [Int32]
    // Keep the exact generated text in history. Restore the document's own
    // whitespace at segment boundaries only when joining the displayed results.
    func displayed(_ translation: String) -> String {
        let before = original.prefix(while: { $0.isWhitespace })
        let after = original.reversed().prefix(while: { $0.isWhitespace }).reversed()
        return String(before) + translation.trimmingCharacters(in: .whitespacesAndNewlines) + String(after)
    }
}

struct Document {
    let sourceCount: Int
    let segments: [Segment]
    static let threshold = 900
    static let segmentLimit = 768

    init(_ source: String, tokenize: (String) throws -> [Int32]) throws {
        guard source.contains(where: { !$0.isWhitespace }) else { throw TranslationError.empty }
        let all = try tokenize(source)
        sourceCount = all.count
        if all.count < Self.threshold {
            segments = [Segment(original: source, tokens: all)]
            return
        }
        // Group blank lines with a neighbouring paragraph, never translate whitespace alone.
        var blocks: [String] = []
        var pending = ""
        var line = ""
        var hasContent = false
        for character in source {
            if !character.isWhitespace && !hasContent && !pending.isEmpty {
                if pending.contains(where: { !$0.isWhitespace }) {
                    blocks.append(pending)
                    pending = ""
                }
            }
            line.append(character)
            if !character.isWhitespace { hasContent = true }
            if character.isNewline {
                pending += line
                line = ""
                hasContent = false
            }
        }
        if !(pending + line).isEmpty { blocks.append(pending + line) }
        var pieces: [Segment] = []
        for block in blocks {
            try Task.checkCancellation()
            let ids = try tokenize(block)
            if ids.count <= Self.segmentLimit {
                pieces.append(Segment(original: block, tokens: ids))
                continue
            }
            // Prefer sentence ends. For an oversized sentence prefer whitespace,
            // then a grapheme boundary. Never cut a UTF-8 byte sequence.
            let sentences = NLTokenizer(unit: .sentence)
            sentences.string = block
            var breakpoints = sentences.tokens(for: block.startIndex..<block.endIndex).dropFirst().map(
                \.lowerBound)
            breakpoints.append(block.endIndex)
            var start = block.startIndex
            var next = 0
            while start < block.endIndex {
                try Task.checkCancellation()
                let upper = block.index(start, offsetBy: 4096, limitedBy: block.endIndex) ?? block.endIndex
                var low = 1
                var high = block.distance(from: start, to: upper)
                var best = start
                while low <= high {
                    let middle = (low + high) / 2
                    let index = block.index(start, offsetBy: middle)
                    if try tokenize(String(block[start..<index])).count <= Self.segmentLimit {
                        best = index
                        low = middle + 1
                    } else {
                        high = middle - 1
                    }
                }
                guard best > start else { throw TranslationError.size }
                var cut: String.Index?
                while next < breakpoints.count && breakpoints[next] <= best {
                    if breakpoints[next] > start { cut = breakpoints[next] }
                    next += 1
                }
                if cut == nil, let space = block[start..<best].lastIndex(where: { $0.isWhitespace }),
                    space > start
                {
                    cut = block.index(after: space)
                }
                var end = cut ?? best
                if !block[start..<end].contains(where: { !$0.isWhitespace }) { end = best }
                let slice = String(block[start..<end])
                let tokens = try tokenize(slice)
                guard tokens.count <= Self.segmentLimit else { throw TranslationError.size }
                pieces.append(Segment(original: slice, tokens: tokens))
                start = end
            }
        }
        segments = pieces
    }
}

struct Pair {
    let source: [Int32]
    let translation: [Int32]
}
