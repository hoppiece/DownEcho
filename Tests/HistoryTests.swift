import Foundation

extension Tests {
    static func checkHistory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let store = HistoryStore(directory: root.appendingPathComponent("history"))
        let first = UUID(), second = UUID()
        let a = root.appendingPathComponent("meeting A.wav"), b = root.appendingPathComponent("meeting B.wav")
        try Data("unchanged".utf8).write(to: a)
        let track = Track.app(id: "example.app", name: "Example")
        let stamp = Date(timeIntervalSinceReferenceDate: 690123456.75)
        let row = Line(id: UUID(), track: track, start: 0.125, end: 6.5, text: "Hello, world.\nこんにちは。",
                       preview: false, speakers: [2, 4], session: first, wallTime: stamp)
        let overlap = Line(id: UUID(), track: .mic, start: 2, end: 3, text: "はい。",
                           preview: false, speakers: [2], session: first)
        let draft = Line(id: UUID(), track: .mic, start: 3, end: 30, text: "not committed", preview: true, session: first)
        var book = SpeakerBook()
        book.rename(row.identities[0], to: "A")
        book.rename(overlap.identities[0], to: "B")
        let rows = [row, overlap, draft]
        let clip = MediaClip(id: first, url: a, origin: 0, rows: rows)
        var doc = HistoryDocument(title: "  Test\n会議  ", elapsed: 8, lines: rows, clips: [clip], book: book)
        let id = doc.entry.id
        let empty = try store.list()
        try require(empty.entries.isEmpty && !manager.fileExists(atPath: store.directory.path),
                    "listing an empty history creates no files")
        try require(HistoryDocument.timelineEnd(3, rows) == 6.5 && doc.entry.elapsed == 8,
                    "resume respects overlapping speech and trailing silence but excludes drafts")
        try store.save(doc)
        let saved = try store.load(id)
        try require(saved.contents.lines == [row, overlap] && saved.entry.title == "Test 会議" &&
                    saved.book.name(row.identities[0]) == "A" && saved.book.name(overlap.identities[0]) == "B",
                    "history restores original times, speaker names per track and committed text")
        let item = store.directory.appendingPathComponent(id.uuidString + ".transcript")
        let attrs = try manager.attributesOfItem(atPath: item.path)
        let privateText = try String(contentsOf: item, encoding: .utf8)
        try require((attrs[.posixPermissions] as? Int) == 0o600 && !privateText.contains(draft.text),
                    "the history file is owner-only and excludes preview text")
        let next = Line(id: UUID(), track: .mic, start: 8.5, end: 10, text: "Again", preview: false,
                        speakers: [2], session: second, incomplete: true, reference: "Again.")
        let more = saved.contents.lines + [next]
        let clip2 = MediaClip(id: second, url: b, origin: 8, rows: more)
        doc = HistoryDocument(id: id, title: doc.entry.title, elapsed: 11, lines: more,
                              clips: saved.clips + [clip2], book: saved.book)
        try store.save(doc)
        let reopened = try store.load(id)
        let renamed = try store.rename(id, to: "Updated")
        let index = try store.list()
        try require(index.entries == [renamed] && renamed.recordings == 2 && reopened.contents.lines == more &&
                    reopened.clips[0].active(at: 2.5).count == 2 &&
                    reopened.clips[1].active(at: 0.6).first?.id == next.id &&
                    reopened.book.name(next.identities[0]) != "B",
                    "resuming updates one document, preserves earlier audio and keeps new speaker IDs separate")
        var open = TranscriptDocument()
        let viewID = open.id
        open.unsavedSessions.insert(first)
        open.saved(saved.entry)
        try require(open.id == viewID && open.entry == saved.entry && open.unsavedSessions.isEmpty,
                    "first save keeps the document view and clears pending changes")
        open.unsavedSessions.insert(second)
        open.entry = renamed
        open.exported(clip: nil)
        try require(open.id == viewID && open.unsavedSessions == [second],
                    "rename and text export preserve unsaved changes in an open history entry")
        open.detach(lines: more, clips: reopened.clips)
        open.exported(clip: second)
        try require(open.id == viewID && open.entry == nil && open.unsavedSessions == [first],
                    "after deleting an open entry, exporting the newest take still protects older text")
        open.exported(clip: nil)
        let fresh = TranscriptDocument()
        try require(open.unsavedSessions.isEmpty && fresh.id != viewID && fresh.entry == nil,
                    "a new document starts with an independent view and save destination")
        let subtitle = Transcript.render([next], subtitle: true, origin: reopened.clips[1].origin)
        try require(subtitle.contains("00:00:00,500 --> 00:00:02,000") && !manager.fileExists(atPath: b.path),
                    "a missing recording preserves text and per-clip subtitle offsets")
        let duplicate = HistoryDocument(id: id, title: "Bad", elapsed: 11, lines: [row, row], clips: [], book: book)
        let rejected = (try? store.save(duplicate)) == nil
        let preserved = try store.load(id)
        try require(rejected && preserved.entry == renamed, "duplicate cue IDs cannot replace an existing document")
        let silent = HistoryDocument(title: "Silent", elapsed: 4, lines: [], clips: [MediaClip(id: first, url: a, origin: 0, rows: [])], book: book)
        try store.save(silent)
        let text = HistoryDocument(title: "Text", elapsed: 7, lines: [row], clips: [], book: book)
        try store.save(text)
        let textOnly = try store.load(text.entry.id)
        let broken = UUID()
        let bad = store.directory.appendingPathComponent(broken.uuidString + ".transcript")
        try Data("truncated".utf8).write(to: bad)
        let remaining = try store.list()
        try require(remaining.unreadable == 1 && remaining.entries.count == 3 && textOnly.clips.isEmpty &&
                    textOnly.contents.lines == [row], "one corrupt entry cannot hide text-only or audio-only sessions")
        try store.remove(id)
        let audio = try Data(contentsOf: a)
        try require(audio == Data("unchanged".utf8) && !manager.fileExists(atPath: item.path),
                    "history deletion leaves original media intact")
    }
}
