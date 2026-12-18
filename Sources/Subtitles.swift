import Foundation
import AVFoundation
import Darwin

// SRT uses media-relative seconds. Only the document adapter adds an offset.
// Avoid passing restored subtitles through VAD or the speaker stabilizer.
struct Subtitles {
    let rows: [Line]
    let names: [SpeakerID: String]

    static let byteLimit = 8 * 1024 * 1024
    static let cueLimit = 25_000
    static let bodyLimit = 16_384
    static func validateExport(_ text: String, rows: [Line]) throws {
        // An edit can introduce blank cue separators or exceed an import
        // limit. Check before replacing any existing subtitle file.
        let expected = rows.lazy.filter { !$0.preview && !$0.text.isEmpty }
        guard let parsed = try? parse(text, duration: .greatestFiniteMagnitude, session: UUID(), origin: 0),
              parsed.rows.count == expected.count,
              zip(parsed.rows, expected).allSatisfy({ saved, original in
                  saved.text == original.text && saved.speakers?.count == original.speakers?.count
              }) else {
            throw Problem(L("このままでは字幕を復元できません。本文の空行・長さ・話者名を確認するか、テキストで保存してください。"))
        }
    }
    private static var tooLarge: Problem { Problem(L("字幕が大きすぎます。8 MB、25,000件以内に分けてください。")) }

    static func read(_ url: URL, duration: Double, session: UUID, origin: Double) throws -> Subtitles {
        guard url.isFileURL else { throw Problem(L("ローカルの字幕ファイルを選択してください。")) }
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw Problem(L("字幕ファイルを開けません。")) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw Problem(L("通常の字幕ファイルを選択してください。"))
        }
        guard info.st_size <= byteLimit else { throw tooLarge }
        // Also enforce the limit during reading in case the file grows.
        var data = Data()
        while let piece = try file.read(upToCount: min(65536, byteLimit + 1 - data.count)), !piece.isEmpty {
            data.append(piece)
            guard data.count <= byteLimit else { throw tooLarge }
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw Problem(L("字幕を UTF-8 形式で保存してください。"))
        }
        return try parse(text, duration: duration, session: session, origin: origin)
    }

    private static func seconds(_ token: String) -> Double? {
        let fields = token.replacingOccurrences(of: ",", with: ".").split(separator: ":", omittingEmptySubsequences: false)
        func digits(_ field: Substring) -> Bool {
            !field.isEmpty && field.utf8.allSatisfy { (48...57).contains($0) }
        }
        guard fields.count == 3, digits(fields[0]), digits(fields[1]),
              fields[2].split(separator: ".", omittingEmptySubsequences: false).allSatisfy(digits),
              let h = Int(fields[0]),
              let m = Int(fields[1]), (0..<60).contains(m),
              let s = Double(fields[2]), s.isFinite, s >= 0, s < 60 else { return nil }
        return Double(h) * 3600 + Double(m) * 60 + s
    }

    static func parse(_ source: String, duration: Double, session: UUID, origin: Double) throws -> Subtitles {
        guard source.utf8.count <= byteLimit else { throw tooLarge }
        let text = source.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}"))
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var lineBreaks = 0
        for byte in text.utf8 where byte == 10 {
            lineBreaks += 1
            if lineBreaks > 150_000 { throw tooLarge }
        }
        let lines = text.components(separatedBy: "\n")
        var index = 0
        var rows = [Line]()
        var names = [SpeakerID: String]()
        var ids = [Track: [String: Int]]()
        func sourceTrack(_ name: String) -> Track {
            switch name {
            case "Mac": return .system
            case "マイク", "Microphone": return .mic
            case "ファイル", "File": return .file
            default: return .app(id: "srt-" + name, name: name)
            }
        }

        while index < lines.count {
            let header = lines[index].trimmingCharacters(in: .whitespaces)
            if header.isEmpty { index += 1; continue }
            guard rows.count < cueLimit else { throw tooLarge }
            if Int(header) != nil { index += 1 }
            let invalid = Problem(L("字幕の %@ 行目付近で時間または本文を読み取れません。", String(index + 1)))
            guard index < lines.count, lines[index].utf8.count <= 1024 else { throw invalid }
            let times = lines[index].components(separatedBy: "-->")
            guard times.count == 2, let start = seconds(times[0].trimmingCharacters(in: .whitespaces)),
                  let token = times[1].split(whereSeparator: \.isWhitespace).first,
                  let end = seconds(String(token)), end > start else { throw invalid }
            if start >= duration || end > duration + 0.5 {
                throw Problem(L("字幕が音声の長さを超えています。この録音に対応する字幕を選んでください。"))
            }
            index += 1
            let from = index
            var length = 0
            while index < lines.count && !lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                length += lines[index].utf8.count + (index > from ? 1 : 0)
                guard length <= bodyLimit else { throw Problem(L("字幕の %@ 行目の発話が長すぎます。", String(from + 1))) }
                index += 1
            }
            guard index > from else { throw invalid }
            var body = lines[from..<index].joined(separator: "\n")
            var track = Track.file
            var speakers: [Int]?
            if body.first == "【", let close = body.firstIndex(of: "】") {
                let label = String(body[body.index(after: body.startIndex)..<close])
                let fields = label.components(separatedBy: " · ")
                // Preserve ordinary subtitles such as 【笑い】 verbatim.
                if fields.count >= 2 || ["Mac", "マイク", "ファイル", "Microphone", "File"].contains(label) {
                    track = sourceTrack(fields[0])
                    if fields.count >= 2 {
                        let raw = fields.dropFirst().joined(separator: " · ")
                        speakers = []
                        if raw != "話者不明" && raw != "Unknown speaker" {
                            let people = raw.components(separatedBy: "＋")
                            guard people.count <= 8 else { throw Problem(L("1件の字幕に指定できる話者は8人までです。")) }
                            for name in people where !name.isEmpty {
                                let number = ids[track]?[name] ?? ((ids[track]?.count ?? 0) + 1)
                                ids[track, default: [:]][name] = number
                                names[SpeakerID(session: session, track: track, number: number)] = name
                                speakers?.append(number)
                            }
                        }
                    }
                    body = String(body[body.index(after: close)...])
                }
            }
            guard !body.isEmpty else { throw invalid }
            rows.append(Line(id: UUID(), track: track, start: start + origin, end: min(duration, end) + origin,
                             text: body, preview: false, speakers: speakers, session: session))
        }
        guard !rows.isEmpty else { throw Problem(L("字幕に発話が見つかりません。")) }
        return Subtitles(rows: rows.sorted { $0.start < $1.start }, names: names)
    }
}
