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
    func retry() -> Self { var copy = self; copy.ticket = UUID(); return copy }
    let id: UUID
    let text: String
    let draft: Bool
    let target: TranslationTarget

    init(_ row: Line, target: TranslationTarget) {
        id = row.id
        text = row.text
        draft = row.preview
        self.target = target
    }
}

struct TranslationQueue {
    private var final = ArraySlice<TranslationJob>()
    private var drafts = [TranslationJob]()
    private var history = ArraySlice<TranslationJob>()
    private var latest = [UUID: UUID]()
    private(set) var active: TranslationJob?

    mutating func enqueue(_ rows: [Line], target: TranslationTarget, removed: [UUID] = [], backfill: Bool = false) {
        let replaced = Set(removed + rows.map(\.id))
        drafts.removeAll { replaced.contains($0.id) }
        for id in replaced { latest[id] = nil }
        for row in rows where row.text.contains(where: { !$0.isWhitespace }) {
            let job = TranslationJob(row, target: target)
            latest[job.id] = job.ticket
            if job.draft { drafts.append(job) }
            else if backfill { history.append(job) }
            else { final.append(job) }
        }
        if let active, latest[active.id] != active.ticket || (active.draft && !final.isEmpty) {
            // Requeue a still-current draft preempted by another track's final.
            if latest[active.id] == active.ticket {
                let retry = active.retry()
                latest[retry.id] = retry.ticket
                drafts.append(retry)
            }
            self.active = nil
        }
    }

    mutating func next() -> TranslationJob? {
        guard active == nil else { return nil }
        while let job = final.popFirst() ?? (drafts.isEmpty ? nil : drafts.removeFirst()) ?? history.popFirst() {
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
