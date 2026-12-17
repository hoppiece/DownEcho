import Foundation

// A display paragraph owns copies of its cues, never a slice retaining
// Studio's entire array. Cue IDs and times remain the unit of playback.
struct TranscriptBlock: Identifiable {
    let offset: Int
    let continuation: Bool
    private(set) var lines: [Line]
    private(set) var text: String
    private(set) var ranges: [NSRange]

    var first: Line { lines[0] }
    var id: UUID { first.id }

    init(_ line: Line, offset: Int, continuation: Bool) {
        self.offset = offset
        self.continuation = continuation
        lines = [line]
        text = line.text
        ranges = [NSRange(location: 0, length: line.text.utf16.count)]
    }

    // A new warning starts its own block so the review button always
    // points to the actual cue. Keep long monologues cheap to reflow.
    mutating func append(_ line: Line) -> Bool {
        guard !line.incomplete, !first.incomplete, lines.count < 16,
              text.utf16.count + line.text.utf16.count <= 420 else { return false }
        if let a = text.last, let b = line.text.first, Transcript.needsSpace(a, b) { text.append(" ") }
        ranges.append(NSRange(location: text.utf16.count, length: line.text.utf16.count))
        text.append(line.text)
        lines.append(line)
        return true
    }

    static func sameTurn(_ a: Line, _ b: Line) -> Bool {
        a.session == b.session && a.track == b.track &&
        a.speakers?.isEmpty == false && a.speakers == b.speakers
    }
}

struct TranscriptLayout {
    private(set) var blocks = [TranscriptBlock]()
    private(set) var positions = [UUID: Int]()
    var count: Int { positions.count }

    // A draft that changes speakers can either join the preceding
    // paragraph or split off from it. Rebuild just that suffix.
    mutating func update(_ lines: [Line], from change: Int) -> Int {
        let boundary = min(change, count, lines.count)
        let first = boundary == 0 ? 0 : (positions[lines[boundary - 1].id] ?? 0)
        let start = blocks.isEmpty ? 0 : blocks[first].offset
        for block in blocks[first...] {
            for line in block.lines { positions[line.id] = nil }
        }
        blocks.removeSubrange(first...)
        for i in start..<lines.count {
            let line = lines[i]
            let same = i > 0 && TranscriptBlock.sameTurn(lines[i - 1], line)
            if i == start || !same || !blocks[blocks.count - 1].append(line) {
                blocks.append(TranscriptBlock(line, offset: i, continuation: same))
            }
            positions[line.id] = blocks.count - 1
        }
        return first
    }
}
