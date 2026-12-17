import Foundation
import AVFoundation

// SRT uses media-relative seconds. Only the document adapter adds an offset.
// Avoid passing restored subtitles through VAD or the speaker stabilizer.
struct Subtitles {
    let rows: [Line]
    let names: [SpeakerID: String]

    static func read(_ url: URL, duration: Double, session: UUID, origin: Double) throws -> Subtitles {
        let data = try Data(contentsOf: url)
        guard let text = String(data: data, encoding: .utf8) else {
            throw Problem("字幕を UTF-8 形式で保存してください。")
        }
        return try parse(text, duration: duration, session: session, origin: origin)
    }

    private static func seconds(_ token: String) -> Double? {
        let fields = token.replacingOccurrences(of: ",", with: ".").split(separator: ":")
        guard fields.count == 3, let h = Int(fields[0]), h >= 0,
              let m = Int(fields[1]), (0..<60).contains(m),
              let s = Double(fields[2]), s.isFinite, s >= 0, s < 60 else { return nil }
        return Double(h) * 3600 + Double(m) * 60 + s
    }

    static func parse(_ source: String, duration: Double, session: UUID, origin: Double) throws -> Subtitles {
        let text = source.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}"))
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = text.components(separatedBy: "\n")
        var index = 0
        var rows = [Line]()
        var names = [SpeakerID: String]()
        var ids = [Track: [String: Int]]()
        func sourceTrack(_ name: String) -> Track {
            switch name {
            case "Mac": return .system
            case "マイク": return .mic
            case "ファイル": return .file
            default: return .app(id: "srt-" + name, name: name)
            }
        }

        while index < lines.count {
            let header = lines[index].trimmingCharacters(in: .whitespaces)
            if header.isEmpty { index += 1; continue }
            if Int(header) != nil { index += 1 }
            let invalid = Problem("字幕の \(index + 1) 行目付近で時間または本文を読み取れません。")
            guard index < lines.count else { throw invalid }
            let times = lines[index].components(separatedBy: "-->")
            guard times.count == 2, let start = seconds(times[0].trimmingCharacters(in: .whitespaces)),
                  let token = times[1].split(whereSeparator: \.isWhitespace).first,
                  let end = seconds(String(token)), end > start else { throw invalid }
            if start >= duration || end > duration + 0.5 {
                throw Problem("字幕が音声の長さを超えています。この録音に対応する字幕を選んでください。")
            }
            index += 1
            let from = index
            while index < lines.count && !lines[index].trimmingCharacters(in: .whitespaces).isEmpty { index += 1 }
            guard index > from else { throw invalid }
            var body = lines[from..<index].joined(separator: "\n")
            var track = Track.file
            var speakers: [Int]?
            if body.first == "【", let close = body.firstIndex(of: "】") {
                let label = String(body[body.index(after: body.startIndex)..<close])
                let fields = label.components(separatedBy: " · ")
                // Preserve ordinary subtitles such as 【笑い】 verbatim.
                if fields.count >= 2 || ["Mac", "マイク", "ファイル"].contains(label) {
                    track = sourceTrack(fields[0])
                    if fields.count >= 2 {
                        let raw = fields.dropFirst().joined(separator: " · ")
                        speakers = []
                        if raw != "話者不明" {
                            for name in raw.components(separatedBy: "＋") where !name.isEmpty {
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
        guard !rows.isEmpty else { throw Problem("字幕に発話が見つかりません。") }
        return Subtitles(rows: rows.sorted { $0.start < $1.start }, names: names)
    }
}
