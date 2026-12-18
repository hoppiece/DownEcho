import Foundation

extension Tests {
    static func checkTranslation() throws {
        func row(_ text: String, draft: Bool = false, id: UUID = UUID()) -> Line {
            Line(id: id, track: .mic, start: 0, end: 1, text: text, preview: draft)
        }
        try checkTranslationContext()
        var queue = TranslationQueue()
        let a = row("tomorrow", draft: true)
        let b = row("tomorrow morning", draft: true, id: a.id)
        let c = row("tomorrow morning", id: a.id)
        queue.enqueue([a], target: .japanese)
        let first = queue.next()!
        queue.enqueue([b], target: .japanese, removed: [a.id])
        let second = queue.next()!
        queue.enqueue([c], target: .japanese, removed: [a.id])
        let final = queue.next()!
        try require(first.draft && second.draft && !final.draft && !queue.finish(second) &&
                    !queue.finish(first) && queue.finish(final) && !queue.finish(final),
                    "late 0.8B replies cannot replace a 2B final with the same cue ID and text")
        let old = row("previous")
        queue.enqueue([old], target: .automatic, backfill: true)
        queue.enqueue([a], target: .automatic)
        let before = queue.next()!
        let other = row("other track")
        queue.enqueue([other], target: .automatic)
        let committed = queue.next()!
        try require(committed.id == other.id && queue.finish(committed), "a live final preempts drafts and history")
        let resumed = queue.next()!
        // A cancelled job can return even after a retry of exactly the same draft.
        try require(before.id == resumed.id && before.ticket != resumed.ticket && !queue.finish(before) &&
                    queue.finish(resumed), "preempted drafts are retried under a fresh ticket")
        let backlog = queue.next()!
        try require(backlog.id == old.id && queue.finish(backlog), "history runs after live jobs")
        for live in [a, c] {
            let tail = row("next historical cue")
            queue.enqueue([old, tail], target: .english, backfill: true)
            let preempted = queue.next()!
            queue.enqueue([live], target: .english)
            guard let next = queue.next(), next.id == live.id, queue.finish(next),
                  let retry = queue.next(), retry.id == old.id, !queue.finish(preempted),
                  queue.finish(retry), let last = queue.next(), last.id == tail.id, queue.finish(last)
            else { throw Problem("history blocked a live translation or a cancelled request won") }
        }
        try require(true, "live drafts and finals preempt in-flight history and resume it in order")
        queue.enqueue([old], target: .english, backfill: true)
        _ = queue.next()
        queue.enqueue([c], target: .english)
        let priority = queue.next()!
        queue.enqueue([], target: .english, removed: [old.id])
        try require(queue.finish(priority) && queue.next() == nil, "removed history is never retried")
        queue.enqueue([a,b], target: .japanese)
        queue.enqueue([], target: .japanese, removed: [a.id])
        try require(queue.next() == nil, "disappearing draft turns are dropped")
        for _ in 0..<300 { queue.enqueue([a], target: .japanese) }
        let last = queue.next()!
        try require(queue.finish(last) && queue.next() == nil, "coalesce repeated previews")
        queue.enqueue([c], target: .english)
        let pending = queue.next()!
        queue = TranslationQueue()
        queue.enqueue([c], target: .japanese)
        let changed = queue.next()!
        try require(!queue.finish(pending) && changed.target == .japanese && queue.finish(changed),
                    "reset and direction changes reject old callbacks")
        var changes = TranslationChanges()
        changes.record(a.id)
        changes.record(other.id)
        try require(changes.since(0) == [a.id,other.id] && changes.since(1) == [other.id], "only translated rows resize")
        changes.record(nil)
        try require(changes.since(2) == nil && changes.since(3) == [], "disable clears every rendered translation")
        for _ in 0..<40 { changes.record(a.id) }
        try require(changes.since(0) == nil, "coalesced translation changes recover after a long UI pause")
        let lock = try String(contentsOfFile: "Dependencies.lock", encoding: .utf8)
        try require(TranslationModels.all.allSatisfy { item in
            !lock.contains(item.name) && ModelFile.allows(item.source) &&
                TranslationModels.receipt.contains(item.digest) && item.digest.count == 64 &&
                item.source.pathComponents[4].count == 40
        }, "both PLaMo revisions are pinned, bound to consent and absent from first-run weights")
        try require(Transcript.render([a, c]) == c.text, "translation leaves the original transcript and draft filtering intact")
    }

    private static func checkTranslationContext() throws {
        let session = UUID()
        var lines = [Line]()
        var results = [UUID: TranslationResult]()
        for i in 0..<14 {
            let row = Line(id: UUID(), track: i == 4 ? .mic : .system,
                           start: Double(i), end: Double(i + 1), text: "source \(i)",
                           preview: i == 5, session: i == 6 ? UUID() : session, incomplete: i == 7)
            lines.append(row)
            results[row.id] = TranslationResult(source: i == 8 ? "edited" : row.text,
                                                text: "訳 \(i)", draft: i == 9)
        }
        let input = lines[12]
        let expected = [3, 10, 11].map { TranslationPair(source: "source \($0)", translation: "訳 \($0)") }
        for draft in [true, false] {
            var cue = input
            cue.preview = draft
            let job = TranslationJob(cue, target: .automatic, backfill: !draft)
            try require(job.context(in: lines, results: [:]).isEmpty &&
                        job.context(in: lines, results: results) == expected,
                        "draft and final jobs use recent confirmed pairs in timeline order and exclude other inputs")
        }
        let job = TranslationJob(input, target: .english, backfill: false)
        lines[11].text = "correction"
        let afterEdit = job.context(in: lines, results: results)
        try require(afterEdit.map(\.source) == ["source 2", "source 3", "source 10"],
                    "an obsolete translation never enters the next prompt")
        let encoded = try JSONEncoder().encode(expected)
        let excess = try JSONEncoder().encode(expected + expected)
        let invalid = try JSONEncoder().encode([TranslationPair(source: " ", translation: "空白")])
        try require(TranslationPair.decode(encoded) == expected && TranslationPair.decode(excess) == nil &&
                    TranslationPair.decode(invalid) == nil && TranslationPair.decode(Data(count: 65_537)) == nil &&
                    !TranslationPair(source: String(repeating: "音", count: 1024), translation: "x").valid,
                    "bounded translation context survives XPC encoding without accepting partial or oversized pairs")
    }
}
