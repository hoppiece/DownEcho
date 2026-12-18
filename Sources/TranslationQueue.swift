import Foundation

struct TranslationResult: Equatable {
    let source: String
    let text: String
    let draft: Bool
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
                  !result.draft, result.source == line.text else { continue }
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
        if let job = final.popFirst() { return job }
        if !drafts.isEmpty { return drafts.removeFirst() }
        if let job = interrupted { interrupted = nil; return job }
        return history.popFirst()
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
    private var recent = [UUID?]()

    mutating func record(_ id: UUID?) {
        if recent.count == 32 { recent.removeFirst() }
        recent.append(id)
        revision += 1
    }

    func since(_ previous: Int) -> Set<UUID>? {
        guard previous >= revision - recent.count, previous <= revision else { return nil }
        let suffix = recent.suffix(revision - previous)
        if suffix.contains(nil) { return nil }
        return Set(suffix.compactMap { $0 })
    }
}
