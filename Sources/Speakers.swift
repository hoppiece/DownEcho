import CTranscribe
import Foundation

struct TimedWord {
    let text: String
    let start: Int
    let end: Int
    var characterOffset: Int? = nil

    // Many well-timed English words can conceal a Japanese sentence
    // packed into one timestamp. Check the individual spans as well.
    static func needsRefinement(_ words: [Self], text: String) -> Bool {
        func containsKana(_ value: String) -> Bool {
            value.unicodeScalars.contains {
                (0x3041...0x3096).contains($0.value) || (0x30a1...0x30fa).contains($0.value)
            }
        }
        guard text.count >= 6 else { return false }
        if words.count < 5 { return containsKana(text) }
        return words.contains { $0.end - $0.start >= 1000 && $0.text.count >= 6 && containsKana($0.text) }
    }

    // An auto-language pass can yield one timestamp for a whole Japanese
    // conversation. Keep its exact transcript. Borrow only timing anchors
    // backed by matching characters in the second pass, in order. Using
    // offsets avoids "finding" a repeated word in the wrong sentence.
    static func refine(_ coarse: [Self], text: String, detail: Recognition) -> [Self] {
        guard !detail.incomplete, detail.words.count > coarse.count else { return coarse }
        if detail.text == text { return detail.words }
        let source = Array(text)
        let offsets = source.indices.filter { source[$0].isLetter || source[$0].isNumber }
        let target = offsets.map { source[$0] }
        let tokens = detail.words.enumerated().flatMap { i, word in
            word.text.filter { $0.isLetter || $0.isNumber }.map { (character: $0, index: i) }
        }
        let timed = tokens.map(\.character)
        guard min(target.count, timed.count) >= 6 else { return coarse }
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in target.difference(from: timed) {
            switch change {
            case let .remove(i, _, _): removed.insert(i)
            case let .insert(i, _, _): inserted.insert(i)
            }
        }
        let matched = timed.count - removed.count
        guard matched * 5 >= max(target.count, timed.count) * 4 else { return coarse }
        var anchors = [Self]()
        var lastToken = -1
        for (i, j) in zip(timed.indices.filter { !removed.contains($0) },
                          target.indices.filter { !inserted.contains($0) }) {
            let k = tokens[i].index
            guard k != lastToken, timed[i] == target[j] else { continue }
            lastToken = k
            let w = detail.words[k]
            guard w.start >= (anchors.last?.start ?? 0), w.end > w.start else { continue }
            anchors.append(Self(text: String(target[j]), start: w.start, end: w.end, characterOffset: offsets[j]))
        }
        return anchors.count > coarse.count ? anchors : coarse
    }
}

struct Recognition {
    let text: String
    let words: [TimedWord]
    var incomplete = false
    var splits = 0

    static func repeating(_ text: String) -> Bool {
        let chars = Array(text)
        guard chars.count >= 48 else { return false }
        for size in 2...min(32, chars.count / 6) {
            var run = 0
            for i in size..<chars.count {
                run = chars[i] == chars[i - size] ? run + 1 : 0
                if run >= max(40, size * 5) { return true }
            }
        }
        return false
    }

    func joined(with next: Recognition, offsetMS: Int) -> Recognition {
        let joined = Transcript.join(text, next.text)
        let prefix = joined.count - next.text.count
        let shifted = next.words.map { TimedWord(text: $0.text, start: $0.start + offsetMS, end: $0.end + offsetMS,
                                                  characterOffset: $0.characterOffset.map { $0 + prefix }) }
        return Recognition(text: joined, words: words + shifted,
                           incomplete: incomplete || next.incomplete, splits: 1 + splits + next.splits)
    }
}

struct Turn: Equatable {
    let speaker: Int
    let start: Int
    let end: Int
}

// The shared weights and all their sessions live on the serial inference queue.
final class Nemotron {
    private static let lookahead = [Float](repeating: 0, count: 19_200)
    private var model: OpaquePointer?
    private var streams: [Track: OpaquePointer] = [:]
    private var positions: [Track: Int64] = [:]

    init(directory: URL) throws {
        try check(backendStatus, L("推論エンジンの準備に失敗しました"))
        var params = transcribe_model_load_params()
        transcribe_model_load_params_init(&params)
        params.backend = TRANSCRIBE_BACKEND_AUTO
        let path = directory.appendingPathComponent(ModelFile.speakers).path
        try check(transcribe_model_load_file(path, &params, &model), L("Nemotron 3 を読み込めません"))
    }
    deinit {
        for session in streams.values { transcribe_diarize_session_free(session) }
        transcribe_model_free(model)
    }

    private func stream(for source: Track, offline: Bool = false) throws -> OpaquePointer {
        if let session = streams[source] { return session }
        var settings = transcribe_diarize_session_params()
        transcribe_diarize_session_params_init(&settings)
        settings.n_threads = 4
        var session: OpaquePointer?
        try check(transcribe_diarize_session_init(model, &settings, &session), L("話者分離の準備に失敗しました"))
        guard let session else { throw Problem(L("話者分離の準備に失敗しました")) }
        var options = transcribe_diarize_params()
        transcribe_diarize_params_init(&options)
        var config = transcribe_nemotron3_diar_diarize_ext()
        transcribe_nemotron3_diar_diarize_ext_init(&config)
        config.preset = offline ? TRANSCRIBE_NEMOTRON3_DIAR_PRESET_VERY_HIGH_LATENCY
                                : TRANSCRIBE_NEMOTRON3_DIAR_PRESET_LOW_LATENCY
        let status = withUnsafePointer(to: &config) { ptr in
            options.family = UnsafeRawPointer(ptr).assumingMemoryBound(to: transcribe_ext.self)
            return transcribe_diarize_stream_begin(session, &options)
        }
        if status != TRANSCRIBE_OK { transcribe_diarize_session_free(session) }
        try check(status, L("話者分離を開始できません"))
        streams[source] = session
        return session
    }

    // Never feed overlapping previews twice. Keep one advancing stream per
    // source. Padding belongs only to the final pass. The resulting sample
    // stream is identical to feeding the finalized phrases one at a time.
    private struct Prefix {
        let id: UUID
        let zero: Int64
        var count: Int
    }
    private var prefixes = [Track: Prefix]()

    func identify(_ pcm: [Float], track: Track) throws -> [Turn] {
        try identify(Phrase(track: track, start: 0, samples: pcm))
    }

    func hasPreview(for phrase: Phrase) -> Bool { prefixes[phrase.track]?.id == phrase.id }

    func identify(_ phrase: Phrase) throws -> [Turn] {
        let track = phrase.track, pcm = phrase.samples
        let session = try stream(for: track)
        var prefix = prefixes[track] ?? Prefix(id: phrase.id, zero: positions[track, default: 0], count: 0)
        let zero = prefix.zero
        let limit = phrase.preview ? min(Segmenter.safePrefix, pcm.count) : pcm.count
        guard prefix.id == phrase.id, limit >= prefix.count else {
            throw Problem(L("話者判定の音声区間が一致しません。"))
        }
        if prefix.count < limit {
            let status = pcm.withUnsafeBufferPointer { buffer in
                transcribe_diarize_stream_feed(session, buffer.baseAddress! + prefix.count, Int32(limit - prefix.count))
            }
            try check(status, L("話者分離に失敗しました"))
        }
        if phrase.preview {
            prefix.count = limit
            prefixes[track] = prefix
        } else {
            // Supply the lookahead once, even if playback has already stopped.
            let pad = Self.lookahead
            try check(pad.withUnsafeBufferPointer {
                transcribe_diarize_stream_feed(session, $0.baseAddress, Int32($0.count))
            }, L("話者分離に失敗しました"))
            positions[track] = zero + Int64(pcm.count + pad.count)
            prefixes[track] = nil
        }
        return try turns(session, start: Int(zero / 16), samples: pcm.count)
    }

    // File input already has future audio. Feed it exactly once, including
    // natural pauses, on the media clock. Do not insert live lookahead pads.
    func appendFile(_ pcm: [Float]) throws -> Int64 {
        let session = try stream(for: .file, offline: true)
        try check(pcm.withUnsafeBufferPointer {
            transcribe_diarize_stream_feed(session, $0.baseAddress, Int32($0.count))
        }, L("ファイルの話者分離に失敗しました"))
        var progress = transcribe_diarize_result()
        transcribe_diarize_result_init(&progress)
        try check(transcribe_diarize_get_result(session, &progress), L("話者判定の進捗を取得できません"))
        return progress.processed_ms
    }

    func fileTurns(for phrase: Phrase) throws -> [Turn] {
        guard let session = streams[.file] else { return [] }
        return try turns(session, start: Int((phrase.start * 1000).rounded()), samples: phrase.samples.count)
    }

    private func turns(_ session: OpaquePointer, start: Int, samples: Int) throws -> [Turn] {
        let end = start + samples / 16
        let count = Int(transcribe_diarize_n_segments(session))
        func read(_ i: Int) throws -> transcribe_speaker_segment {
            var row = transcribe_speaker_segment()
            transcribe_speaker_segment_init(&row)
            try check(transcribe_diarize_get_segment(session, Int32(i), &row), L("話者区間を取得できません"))
            return row
        }
        // Results include the entire meeting, sorted by speaker then time.
        // Seek to this utterance in each speaker's non-overlapping timeline.
        var result = [Turn]()
        for id in 1...8 {
            var lo = 0, hi = count
            while lo < hi {
                let mid = (lo + hi) / 2
                let row = try read(mid)
                if row.speaker_id < id || (row.speaker_id == id && row.t1_ms <= start) {
                    lo = mid + 1
                } else { hi = mid }
            }
            while lo < count {
                let row = try read(lo)
                if row.speaker_id != id || row.t0_ms >= end { break }
                result.append(Turn(speaker: id, start: max(start, Int(row.t0_ms)) - start,
                                   end: min(end, Int(row.t1_ms)) - start))
                lo += 1
            }
        }
        return result.sorted { $0.start < $1.start }
    }

    func finish() throws {
        for session in streams.values {
            try check(transcribe_diarize_stream_flush(session), L("話者分離を終了できません"))
        }
    }
}

// Preserve Cohere's exact punctuation, spaces and characters. The alignment
// head can omit punctuation and even rare characters, so only use word
// matches to place boundaries, never as the source of the transcript.
enum SpeakerAlignment {
    // Japanese timestamps are subword anchors. Keep adjacent katakana
    // (including long vowels), small kana and common counters together.
    private static func insideWord(_ previous: Character, _ next: Character) -> Bool {
        if next.isASCII && next.isLetter &&
            ((previous.isASCII && previous.isLetter) || previous == "'" || previous == "’") { return true }
        func katakana(_ c: Character) -> Bool {
            c == "ー" || c.unicodeScalars.contains { (0x30a1...0x30fa).contains($0.value) }
        }
        if katakana(previous) && katakana(next) { return true }
        if previous.isNumber && (next.isNumber || "人個枚時分秒回本歳件円年月日".contains(next)) { return true }
        return previous.isLetter && "ぁぃぅぇぉゃゅょゎァィゥェォャュョヮー".contains(next)
    }

    static func split(phrase: Phrase, text: String, words: [TimedWord], turns: [Turn]) -> [Line] {
        let duration = Int(phrase.samples.count / 16)
        func active(_ start: Int, _ end: Int) -> [Int] {
            var scores = [Int: Int]()
            var windows = [Int: [Range<Int>]]()
            for turn in turns {
                let a = max(start, turn.start), b = min(end, turn.end)
                if a < b {
                    scores[turn.speaker, default: 0] += b - a
                    windows[turn.speaker, default: []].append(a..<b)
                }
            }
            let ranked = scores.keys.sorted {
                scores[$0] == scores[$1] ? $0 < $1 : scores[$0]! > scores[$1]!
            }
            guard let first = ranked.first else { return [] }
            // A word can straddle a handoff without concurrent speech.
            // Conversely many Japanese tokens last just 80 ms. Require
            // actual simultaneity and scale support to that token's length.
            let support = min(120, max(10, (end - start) / 2))
            return ranked.filter { id in
                if id == first { return true }
                guard let other = scores[id], let best = scores[first],
                      100 * other >= 65 * best else { return false }
                var together = 0
                for a in windows[first, default: []] {
                    for b in windows[id, default: []] {
                        together += max(0, min(a.upperBound, b.upperBound) - max(a.lowerBound, b.lowerBound))
                    }
                }
                return together >= support && together * 2 >= other
            }.sorted()
        }
        struct Mark {
            var pos: String.Index
            var time: Int
            var ids: [Int]
            let pause: Int
        }
        var marks: [Mark] = []
        let indices = words.contains { $0.characterOffset != nil } ? Array(text.indices) : []
        var cursor = text.startIndex
        var previousEnd = 0
        for word in words {
            defer { previousEnd = max(previousEnd, word.end) }
            let key = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, word.start < duration else { continue }
            let range: Range<String.Index>
            if let offset = word.characterOffset {
                guard indices.indices.contains(offset), indices[offset] >= cursor,
                      String(text[indices[offset]]) == key else { continue }
                range = indices[offset]..<text.index(after: indices[offset])
            } else if let exact = text.range(of: key, range: cursor..<text.endIndex) {
                range = exact
            } else { continue }
            cursor = range.upperBound
            // The alignment head can return subword tokens even for English.
            if !marks.isEmpty && range.lowerBound > text.startIndex {
                let prev = text[text.index(before: range.lowerBound)]
                let head = text[range.lowerBound]
                if insideWord(prev, head) { continue }
                if "。、.,!?！？:;".contains(head) { continue }
            }
            let ids = active(word.start, max(word.start + 10, word.end))
            guard !ids.isEmpty, ids != marks.last?.ids else { continue }
            let first = marks.isEmpty
            let time = first ? 0 : max(0, word.start)
            if let last = marks.last, time <= last.time { continue }
            marks.append(Mark(pos: first ? text.startIndex : range.lowerBound, time: time, ids: ids, pause: max(0, word.start - previousEnd)))
        }
        if marks.isEmpty { marks.append(Mark(pos: text.startIndex, time: 0, ids: active(0, duration), pause: 0)) }
        let raw = marks.indices.map { i in
            let next = i + 1 < marks.count ? marks[i+1] : nil
            return Line(id: i == 0 ? phrase.id : UUID(), track: phrase.track,
                        start: phrase.start + Double(marks[i].time) / 1000,
                        end: next.map { phrase.start + Double($0.time) / 1000 } ?? phrase.end,
                        text: String(text[marks[i].pos..<(next?.pos ?? text.endIndex)]),
                        preview: false, speakers: marks[i].ids)
        }
        // A label may span a long gap between two ASR tokens. Count actual
        // concurrent audio, not the gap, when promoting a joint turn.
        let sharedMS = marks.indices.map { i -> Int in
            let ids = marks[i].ids
            guard ids.count > 1 else { return 0 }
            let end = i + 1 < marks.count ? marks[i+1].time : duration
            var spans = [marks[i].time..<end]
            for id in ids {
                let segments = turns.filter { $0.speaker == id }
                spans = spans.flatMap { window in
                    segments.map { ($0.start..<$0.end).clamped(to: window) }.filter { !$0.isEmpty }
                }
            }
            return spans.reduce(0) { $0 + $1.count }
        }
        return stabilize(raw, pauses: marks.map(\.pause), sharedMS: sharedMS)
    }

    // Diarization can detect a second voice before ASR produces word
    // boundaries. Keep that evidence visible, without inventing a text
    // split, duplicating words or changing the committed transcript.
    static func previewLabels(_ rows: inout [Line], turns: [Turn], phrase: Phrase) {
        guard phrase.preview, !rows.isEmpty, let last = turns.map(\.end).max() else { return }
        let known = Set(rows.flatMap { $0.speakers ?? [] })
        var recent = [Int: Int]()
        for turn in turns where !known.contains(turn.speaker) {
            let duration = turn.end - max(turn.start, last - 1800)
            if duration > 0 { recent[turn.speaker, default: 0] += duration }
        }
        let candidates = recent.keys.filter { recent[$0, default: 0] >= 160 }.sorted {
            recent[$0] == recent[$1] ? $0 < $1 : recent[$0]! > recent[$1]!
        }
        guard !candidates.isEmpty else { return }
        let i = rows.count - 1
        rows[i].speakers = ((rows[i].speakers ?? []) + candidates.prefix(2)).sorted()
    }

    // Viterbi over one VAD region. Costs are in seconds of disagreement
    // with the raw labels. A change after a pause or punctuation costs less.
    static func stabilize(_ rows: [Line], pauses: [Int] = [], sharedMS: [Int] = []) -> [Line] {
        guard rows.count > 1 else { return rows }
        var states = [[Int]]()
        let evidence = rows.map { ($0.speakers ?? []).sorted() }
        let sustained = rows.indices.map { i -> Bool in
            let row = rows[i], duration = Int(((row.end - row.start) * 1000).rounded())
            guard evidence[i].count > 1, duration >= 1200 else { return false }
            let shared = sharedMS.indices.contains(i) ? sharedMS[i] : duration
            return shared >= 900 && shared * 5 >= duration * 3 &&
                row.text.lazy.filter { $0.isLetter || $0.isNumber }.prefix(2).count == 2
        }
        for (i, ids) in evidence.enumerated() {
            for id in ids where !states.contains([id]) { states.append([id]) }
            if sustained[i] && !states.contains(ids) {
                states.append(ids)
            }
        }
        guard !states.isEmpty else { return rows }
        func penalty(at i: Int) -> Double {
            guard i > 0 else { return 0 }
            let left = rows[i-1].text.trimmingCharacters(in: .whitespacesAndNewlines)
            let right = rows[i].text.trimmingCharacters(in: .whitespacesAndNewlines)
            let pause = pauses.indices.contains(i) ? pauses[i] : 0
            if let c = left.last, "。！？.!?…」".contains(c) { return 0.12 }
            if pause >= 230 { return 0.16 }
            if let c = left.last, "、，,;:".contains(c) { return 0.24 }
            if sustained[i-1] || sustained[i] { return 0.42 }
            if pause >= 130 { return 0.42 }
            let japanese = [left.last, right.first].compactMap { $0 }.contains { char in
                char.unicodeScalars.contains { (0x3040...0x30ff).contains($0.value) || (0x3400...0x9fff).contains($0.value) }
            }
            return japanese ? 1.05 : 0.55
        }
        var cost = Array(repeating: 0.0, count: states.count)
        var parents = [[Int]]()
        for i in rows.indices {
            let ids = evidence[i]
            let entry = penalty(at: i) + (ids.count > 1 ? 0.18 : 0)
            let duration = max(0, rows[i].end - rows[i].start)
            var choices = Array(states.indices)
            var updated = cost
            let best = cost.indices.min { cost[$0] < cost[$1] }!
            for j in states.indices {
                if cost[best] + entry < cost[j] {
                    choices[j] = best
                    updated[j] = cost[best] + entry
                }
                if ids != states[j] && !ids.isEmpty {
                    // A short overlap is evidence for either continuing voice.
                    let compatible = states[j].count == 1 && ids.contains(states[j][0])
                    let singleCost = sustained[i] ? 0.60 : 0.24
                    updated[j] += duration * (compatible ? singleCost : 1)
                }
            }
            parents.append(choices)
            cost = updated
        }
        var label = cost.indices.min { cost[$0] < cost[$1] }!
        var path = Array(repeating: 0, count: rows.count)
        for i in rows.indices.reversed() {
            path[i] = label
            label = parents[i][label]
        }
        var result = [Line]()
        var begin = 0
        for i in rows.indices where i + 1 == rows.count || path[i] != path[i+1] {
            let first = rows[begin]
            result.append(Line(id: first.id, track: first.track, start: first.start, end: rows[i].end,
                               text: rows[begin...i].map(\.text).joined(), preview: false,
                               speakers: states[path[i]], session: first.session, wallTime: first.wallTime))
            begin = i + 1
        }
        return result
    }
}
