import Foundation
import Darwin

// An entry is an explicit snapshot of a document, not a log of mic sessions.
// Only file references are stored. An audio file can be missing without
// preventing the transcript from opening.
struct HistoryEntry: Identifiable, Codable, Equatable {
    let id: UUID
    var title: String
    var modified: Date
    let elapsed: Double
    let recordings: Int

    static func title(_ text: String) -> String {
        String(text.split(whereSeparator: { $0.isNewline }).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines).prefix(96)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// The open document outlives its first save and may also survive deletion
// of its saved copy. Only changing documents should reset the transcript view.
struct TranscriptDocument {
    let id = UUID()
    var entry: HistoryEntry?
    var unsavedSessions = Set<UUID>()

    mutating func saved(_ item: HistoryEntry) {
        entry = item
        unsavedSessions.removeAll()
    }

    mutating func exported(clip: UUID?) {
        guard entry == nil else { return }
        if let clip { unsavedSessions.remove(clip) }
        else { unsavedSessions.removeAll() }
    }

    mutating func detach(lines: [Line], clips: [MediaClip]) {
        entry = nil
        unsavedSessions.formUnion(lines.map(\.session))
        unsavedSessions.formUnion(clips.map(\.id))
    }
}

struct HistoryDocument {
    struct Audio: Codable {
        let id: UUID
        let path: String
        let origin: Double
    }
    struct Name: Codable {
        let speaker: SpeakerID
        let name: String
    }
    struct Contents: Codable {
        let version: Int
        let lines: [Line]
        let audio: [Audio]
        let names: [Name]
    }

    var entry: HistoryEntry
    let contents: Contents

    static func timelineEnd(_ elapsed: Double, _ rows: [Line]) -> Double {
        rows.reduce(elapsed) { $1.preview ? $0 : max($0, $1.end) }
    }

    init(id: UUID = UUID(), title: String, elapsed: Double, lines: [Line], clips: [MediaClip], book: SpeakerBook) {
        let rows = lines.filter { !$0.preview }
        let audio = clips.map { Audio(id: $0.id, path: $0.url.path, origin: $0.origin) }
        let ids = Set(rows.flatMap(\.identities))
        let names = book.names.compactMap { ids.contains($0.key) ? Name(speaker: $0.key, name: $0.value) : nil }
        contents = Contents(version: 1, lines: rows, audio: audio, names: names)
        entry = HistoryEntry(id: id, title: HistoryEntry.title(title), modified: Date(),
                             elapsed: Self.timelineEnd(elapsed, rows), recordings: clips.count)
    }

    init(entry: HistoryEntry, contents: Contents) {
        self.entry = entry
        self.contents = contents
    }

    var book: SpeakerBook {
        var result = SpeakerBook()
        for row in contents.lines { result.register(row) }
        for alias in contents.names { result.rename(alias.speaker, to: alias.name) }
        return result
    }

    var clips: [MediaClip] {
        let sessions = Dictionary(grouping: contents.lines, by: \.session)
        return contents.audio.map {
            MediaClip(id: $0.id, url: URL(fileURLWithPath: $0.path), origin: $0.origin, rows: sessions[$0.id] ?? [])
        }
    }

    func validate() throws {
        guard contents.version == 1, !entry.title.isEmpty, entry.title == HistoryEntry.title(entry.title),
              !contents.lines.isEmpty || !contents.audio.isEmpty,
              entry.recordings == contents.audio.count, (0...1e10).contains(entry.elapsed),
              Set(contents.lines.map(\.id)).count == contents.lines.count,
              Set(contents.audio.map(\.id)).count == contents.audio.count else { throw HistoryStore.invalid }
        var last = 0.0
        for row in contents.lines {
            guard !row.preview, row.start >= last, row.end >= row.start, row.end <= entry.elapsed,
                  row.speakers?.allSatisfy({ $0 > 0 }) ?? true else { throw HistoryStore.invalid }
            last = row.start
        }
        for item in contents.audio {
            guard item.path.hasPrefix("/"), !item.path.utf8.contains(0),
                  item.origin >= 0, item.origin <= entry.elapsed else { throw HistoryStore.invalid }
        }
    }
}

struct HistoryStore {
    let directory: URL
    init(directory: URL = URL.applicationSupportDirectory.appendingPathComponent("DownEcho/History", isDirectory: true)) {
        self.directory = directory
    }

    static var invalid: Problem { Problem(L("この履歴を読み込めません。")) }
    private static let limit = 64 * 1024 * 1024
    private static let headerLimit = 4096

    private func file(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString).appendingPathExtension("transcript")
    }

    // A short JSON header and the document share one atomic, owner-only file.
    // Listing a library never decodes the full transcripts or touches the WAVs.
    private func read(_ id: UUID, headerOnly: Bool) throws -> (HistoryEntry, Data) {
        let fd = open(file(id).path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw Self.invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size <= Self.limit,
              let data = try handle.read(upToCount: headerOnly ? Self.headerLimit : Int(info.st_size)),
              let split = data.firstIndex(of: 10), split < Self.headerLimit,
              let entry = try? JSONDecoder().decode(HistoryEntry.self, from: data[..<split]),
              entry.id == id, (0...1e10).contains(entry.elapsed), entry.recordings >= 0
        else { throw Self.invalid }
        return (entry, data.dropFirst(split + 1))
    }

    func list() throws -> (entries: [HistoryEntry], unreadable: Int) {
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path) else { return ([], 0) }
        let files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        var entries = [HistoryEntry]()
        var unreadable = 0
        for url in files where url.pathExtension == "transcript" {
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  let header = try? read(id, headerOnly: true).0 else { unreadable += 1; continue }
            entries.append(header)
        }
        return (entries.sorted { $0.modified > $1.modified }, unreadable)
    }

    func load(_ id: UUID) throws -> HistoryDocument {
        let (entry, data) = try read(id, headerOnly: false)
        let document = HistoryDocument(entry: entry, contents: try JSONDecoder().decode(HistoryDocument.Contents.self, from: data))
        try document.validate()
        return document
    }

    func save(_ document: HistoryDocument) throws {
        try document.validate()
        let encoder = JSONEncoder()
        let header = try encoder.encode(document.entry)
        let body = try encoder.encode(document.contents)
        guard header.count < Self.headerLimit, header.count + 1 + body.count <= Self.limit
        else { throw Problem(L("履歴の上限（64 MB）を超えています。テキストまたは字幕で保存してください。")) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try PrivateOutput.save(String(decoding: header, as: UTF8.self) + "\n" + String(decoding: body, as: UTF8.self),
                               to: file(document.entry.id))
    }

    // Renaming an entry must not silently commit edits in the open document.
    func rename(_ id: UUID, to title: String) throws -> HistoryEntry {
        var document = try load(id)
        document.entry.title = HistoryEntry.title(title)
        try save(document)
        return document.entry
    }

    func remove(_ id: UUID) throws {
        guard unlink(file(id).path) == 0 else { throw Self.invalid }
    }
}
