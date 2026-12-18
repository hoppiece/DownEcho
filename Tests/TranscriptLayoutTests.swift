import Foundation

extension Tests {
    static func checkTranscriptLayout() throws {
        try checkTranscriptViewport()
        let session = UUID()
        func line(_ i: Int, _ text: String, _ speakers: [Int]? = [1], track: Track = .system) -> Line {
            Line(id: UUID(), track: track, start: Double(i), end: Double(i + 1),
                 text: text, preview: false, speakers: speakers, session: session)
        }
        var layout = TranscriptLayout()
        var document = [line(0, "こんにちは。"), line(1, "続きです。"), line(2, "Hello", [2]),
                        line(3, "world!", [2]), line(4, "またね。", [1])]
        let saved = Transcript.render(document, subtitle: true)
        _ = layout.update(document, from: 0)
        try require(layout.blocks.map(\.text) == ["こんにちは。続きです。", "Hello world!", "またね。"] &&
                    layout.blocks.map(\.first.start) == [0, 2, 4] &&
                    layout.positions[document[1].id] == 0 && layout.positions[document[3].id] == 1,
                    "one speaker heading per turn, with every playback cue mapped to its paragraph")
        try require(layout.blocks.flatMap(\.lines) == document &&
                    Transcript.render(document, subtitle: true) == saved &&
                    saved.components(separatedBy: " --> ").count == 6,
                    "display grouping preserves five subtitle bodies, timings and identities")
        var preview = line(5, "👍🏽", [1])
        preview.preview = true
        document.append(preview)
        let start = layout.update(document, from: 5)
        let tail = layout.blocks.last!
        try require(start == 2 && !tail.first.preview && tail.lines.last?.preview == true &&
                    (tail.text as NSString).substring(with: tail.ranges[1]) == preview.text &&
                    Transcript.render(document, subtitle: true) == saved,
                    "UTF-16 highlighting separates provisional and committed text without exporting drafts")
        document[5].speakers = [2]
        _ = layout.update(document, from: 5)
        try require(layout.blocks.count == 4 && layout.positions[preview.id] == 3,
                    "a speaker correction detaches a draft without touching committed text")
        document[5].preview = false
        document[5].speakers = [1]
        _ = layout.update(document, from: 5)
        try require(layout.blocks.count == 3 && layout.positions[preview.id] == 2,
                    "a resolved draft rejoins the preceding speaker")
        document.removeLast()
        _ = layout.update(document, from: 5)
        try require(layout.positions[preview.id] == nil && layout.blocks.last?.text == "またね。",
                    "shrinking a draft removes stale playback positions")

        let boundaries = [line(0, "A"), line(1, "B", track: .mic), line(2, "C", track: .mic),
                          line(3, "D", nil), line(4, "E", nil), line(5, "F", []), line(6, "G", []),
                          line(7, "H", [1, 2]), line(8, "I", [1, 2]), line(9, "J", [2])]
        document = boundaries
        document[2].session = UUID()
        _ = layout.update(document, from: 0)
        try require(layout.blocks.map(\.text) == ["A","B","C","D","E","F","G","H I","J"],
                    "sessions, tracks, unknown speakers and different overlapping voices stay distinct")
        document = [line(0, "first"), line(1, "uncertain"), line(2, "end")]
        document[1].incomplete = true
        _ = layout.update(document, from: 0)
        try require(layout.blocks.count == 3 && layout.blocks[1].id == document[1].id &&
                    layout.blocks[1].first.incomplete && layout.blocks[1].continuation,
                    "review buttons always target the original warning within a turn")
        document[1].incomplete = false
        _ = layout.update(document, from: 1)
        try require(layout.blocks.count == 1, "reviewed text can rejoin its paragraph")

        document = (0..<1200).map { line($0, "word") }
        _ = layout.update(document, from: 0)
        let before = layout.blocks.count
        document.append(line(1200, "last"))
        let suffix = layout.update(document, from: 1200)
        try require(suffix == before - 1 && layout.blocks.dropFirst().allSatisfy(\.continuation) &&
                    layout.blocks.flatMap(\.lines) == document &&
                    layout.blocks.allSatisfy { $0.lines.count <= 16 } &&
                    layout.positions[document[1200].id] == before,
                    "long monologues keep one speaker name and rebuild only the tail")
        document.insert(line(1180, "interrupt", [2]), at: 1180)
        _ = layout.update(document, from: 1180)
        var reference = TranscriptLayout()
        _ = reference.update(document, from: 0)
        try require(reference.positions == layout.positions && reference.blocks.map(\.text) == layout.blocks.map(\.text),
                    "interleaving at a paragraph boundary matches a full rebuild")
        _ = layout.update([], from: 0)
        try require(layout.blocks.isEmpty && layout.positions.isEmpty, "new document clears all display mappings")
    }

    private static func checkTranscriptViewport() throws {
        for width: CGFloat in [518, 615, 878, 1000, 1600] {
            for play in [false, true] {
                let columns = TranscriptColumns(width, play: play, split: true)
                let single = TranscriptColumns(width, play: play, split: false)
                try require(columns.left >= 24 + (play ? 28 : 0) &&
                            columns.rightColumn - columns.left - columns.width == 24 &&
                            columns.rightColumn + columns.width <= width - columns.inset &&
                            single.width == min(width - 48, 830) - (play ? 28 : 0),
                            "equal columns clear playback and margins at width \(width) (media: \(play))")
            }
        }
        var y: CGFloat = 910
        let ends: [CGFloat] = [1450, 1390, 1430, 1390, 1410, 1390, 1327, 1450, 1470]
        var path = [CGFloat]()
        for end in ends {
            let next = TranscriptTail(origin: y, end: end, height: 480)
            guard next.destination + 480 >= end, next.destination >= y,
                  next.padding <= 160, next.padding >= 0 else { throw Problem("tail bounced") }
            y = next.destination
            path.append(y)
        }
        try require(path == Array(repeating: CGFloat(970), count: 8) + [990],
                    "draft edits, translation removal and a speaker merge never reverse the viewport")
        let large = TranscriptTail(origin: 1400, end: 1000, height: 330)
        let small = TranscriptTail(origin: 0, end: 100, height: 480)
        try require(large.padding == 110 && large.destination == 780 && small.padding == 0 && small.destination == 0,
                    "large corrections keep text visible and short transcripts stay at the top")
    }
}
