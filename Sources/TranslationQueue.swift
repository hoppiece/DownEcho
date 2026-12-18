import Foundation

struct TranslationResult: Equatable {
    let source: String
    let text: String
    let draft: Bool
}

// The ASR pair is Japanese/English. Only bypass a fixed target when
// the script is clear. A short acronym in a Japanese sentence is common,
// while a foreign clause (even "I" at the boundary) still needs the model.
extension TranslationTarget {
    func preserves(_ text: String) -> Bool {
        guard self != .automatic else { return false }
        var kana = false, latin = false
        for u in text.unicodeScalars where u.properties.isAlphabetic {
            switch u.value {
            case 0x3041...0x30ff, 0xff66...0xff9f:
                if self == .english { return false }
                kana = true
            case 0x3005, 0x3006, 0x3400...0x9fff, 0x20000...0x323af:
                if self == .english { return false }
            case 65...90: latin = true
            case 97...122:
                if self == .japanese { return false }
                latin = true
            default: return false
            }
        }
        if self == .english { return latin }
        guard kana else { return false }
        if !latin { return true }
        let words = text.split { !$0.isASCII || !$0.isLetter }
        return words.count == 1 && (2...5).contains(words[0].count)
    }
}

// Coalesce only a clear English continuation *within* a visible speaker
// paragraph. The joined string is only a translation input. The original
// Line objects, subtitle boundaries and playback positions never change.
struct TranslationPlan {
    private var layout = TranscriptLayout()
    private var offsets = [Int]()
    private(set) var inputs = [Line]()

    private static func bridge(_ a: Line, _ b: Line) -> String? {
        guard !a.preview, !b.preview, a.speakers?.count == 1,
              (-0.25...0.85).contains(b.start - a.end) else { return nil }
        var left = a.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let right = b.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard left.allSatisfy({ !$0.isLetter || $0.isASCII }),
              right.allSatisfy({ !$0.isLetter || $0.isASCII }),
              right.first?.isLetter == true else { return nil }
        if left.last == "." { left.removeLast() }
        let words = left.lowercased().split(whereSeparator: \.isWhitespace)
        guard words.count >= 3, let last = words.last else { return nil }
        let first = right.lowercased().prefix(while: \.isLetter)
        guard !["yes", "yeah", "no", "thanks", "okay", "ok", "well", "but"].contains(String(first)),
              !(["a", "an", "the"].contains(String(last)) && ["to", "and", "the"].contains(String(first)))
        else { return nil }
        let open = ["the", "a", "an", "about", "into", "by", "of", "with", "for", "from", "is", "are"]
        let negation = ["do not", "does not", "did not", "will not", "cannot", "can't", "doesn't", "don't"]
        let tail = words.suffix(2).joined(separator: " ")
        guard open.contains(String(last)) || negation.contains(tail) || negation.contains(String(last))
        else { return nil }
        return left + " " + right
    }

    // Recompute the same suffix the display reflows. Edits or late arrivals
    // can split an existing pair as well as join two previously separate cues.
    mutating func update(_ lines: [Line], from change: Int) -> (changed: [Line], removed: [UUID]) {
        let first = layout.update(lines, from: change)
        let start = first == offsets.count ? inputs.count : offsets[first]
        var old = Dictionary(uniqueKeysWithValues: inputs[start...].map { ($0.id, $0) })
        inputs.removeSubrange(start...)
        offsets.removeSubrange(first...)
        for block in layout.blocks[first...] {
            offsets.append(inputs.count)
            var i = 0
            while i < block.lines.count {
                var cue = block.lines[i]
                i += 1
                if i < block.lines.count, let joined = Self.bridge(cue, block.lines[i]) {
                    cue.text = joined
                    i += 1
                }
                inputs.append(cue)
            }
        }
        let changed = inputs[start...].filter { old.removeValue(forKey: $0.id) != $0 }
        return (changed, Array(old.keys))
    }
}

// A cue may retain its ID while every other field changes. Each inference
// gets a distinct ticket so a late draft can never win over its final.
struct TranslationJob: Equatable {
    private(set) var ticket = UUID()
    func retry() -> Self {
        var copy = self
        copy.ticket = UUID()
        return copy
    }
    let id: UUID
    let text: String
    let draft: Bool
    let target: TranslationTarget
    let historical: Bool
    private let session: UUID
    private let track: Track
    private let start: Double

    init(_ row: Line, target: TranslationTarget, backfill: Bool) {
        session = row.session
        track = row.track
        start = row.start
        historical = backfill && !row.preview
        id = row.id
        text = row.text
        draft = row.preview
        self.target = target
    }

    // Resolve at dispatch time. Backfill can enqueue the entire document
    // before any reply exists, and a draft can be replaced out of order.
    func context(in lines: [Line], results: [UUID: TranslationResult]) -> [TranslationPair] {
        // Lines are sorted by start time. Never use the current cue or a
        // simultaneous/future cue, even if its translation arrived first.
        var low = 0, high = lines.count
        while low < high {
            let mid = low + (high - low) / 2
            if lines[mid].start < start { low = mid + 1 } else { high = mid }
        }
        var recent = [TranslationPair]()
        // Bound the scan even for hours of interleaved tracks or missing results.
        for line in lines[..<low].suffix(32).reversed() {
            guard line.session == session, line.track == track, line.id != id,
                  !line.preview, !line.incomplete, let result = results[line.id],
                  !result.draft, result.source == line.text, result.text != result.source else { continue }
            let pair = TranslationPair(source: line.text, translation: result.text)
            guard pair.valid else { continue }
            recent.append(pair)
            if recent.count == TranslationPair.limit { break }
        }
        return recent.reversed()
    }
}

struct TranslationQueue {
    private var final = ArraySlice<TranslationJob>()
    private var drafts = [TranslationJob]()
    private var history = ArraySlice<TranslationJob>()
    private var interrupted: TranslationJob?
    private var latest = [UUID: UUID]()
    private(set) var active: TranslationJob?

    mutating func enqueue(_ rows: [Line], target: TranslationTarget, removed: [UUID] = [], backfill: Bool = false) {
        let replaced = Set(removed + rows.map(\.id))
        drafts.removeAll { replaced.contains($0.id) }
        for id in replaced { latest[id] = nil }
        for row in rows where row.text.contains(where: { !$0.isWhitespace }) {
            let job = TranslationJob(row, target: target, backfill: backfill)
            latest[job.id] = job.ticket
            if job.draft { drafts.append(job) }
            else if backfill { history.append(job) }
            else { final.append(job) }
        }
        guard let active else { return }
        if latest[active.id] != active.ticket {
            self.active = nil
            return
        }
        // An older subtitle may contain several segments. Yield even to a
        // live draft and resume this cue before the rest of the history.
        if (active.historical && (!final.isEmpty || !drafts.isEmpty)) || (active.draft && !final.isEmpty) {
            let retry = active.retry()
            latest[retry.id] = retry.ticket
            if active.historical { interrupted = retry }
            else { drafts.append(retry) }
            self.active = nil
        }
    }

    private mutating func nextPending() -> TranslationJob? {
        if let job = final.popFirst() {
            if final.isEmpty { final = [] }
            return job
        }
        if !drafts.isEmpty { return drafts.removeFirst() }
        if let job = interrupted { interrupted = nil; return job }
        // ArraySlice can retain every completed job after a long import.
        guard let job = history.popFirst() else { return nil }
        if history.isEmpty { history = [] }
        return job
    }

    mutating func next() -> TranslationJob? {
        guard active == nil else { return nil }
        while let job = nextPending() {
            guard latest[job.id] == job.ticket else { continue }
            active = job
            return job
        }
        return nil
    }

    mutating func finish(_ job: TranslationJob) -> Bool {
        guard active?.ticket == job.ticket else { return false }
        active = nil
        latest[job.id] = nil
        return true
    }
}

// An XPC reply should resize its own paragraph, even in a long transcript.
// nil denotes a full refresh (direction change, reset or a long UI suspension).
struct TranslationChanges {
    private(set) var revision = 0
    private var recent = [Set<UUID>]()

    mutating func record(_ id: UUID?) {
        if let id { record(batch: [id]) }
        else { recent.removeAll(keepingCapacity: true); revision += 1 }
    }

    // A fixed target may pass through hundreds of cues in one main-thread
    // update. Keep one revision per batch and bound retained history.
    mutating func record(batch: Set<UUID>) {
        guard !batch.isEmpty else { return }
        guard batch.count <= 4096 else { record(nil); return }
        if recent.count == 32 { recent.removeFirst() }
        recent.append(batch)
        revision += 1
    }

    func since(_ previous: Int) -> Set<UUID>? {
        guard previous >= revision - recent.count, previous <= revision else { return nil }
        var ids = Set<UUID>()
        for batch in recent.suffix(revision - previous) { ids.formUnion(batch) }
        return ids
    }
}
