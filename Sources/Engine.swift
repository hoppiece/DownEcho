import Foundation
import CTranscribe

enum SpeechLanguage: String, CaseIterable {
    case auto, ja, en
    var title: String {
        switch self {
        case .auto: return L("自動")
        case .ja: return L("日本語")
        case .en: return L("英語")
        }
    }
}

enum Track: Hashable, Codable {
    case mic, system, file, app(id: String, name: String)
    var rawValue: String {
        switch self {
        case .mic: return L("マイク")
        case .system: return "Mac"
        case .file: return L("ファイル")
        case .app(_, let name): return name
        }
    }
    var isPlayback: Bool { self != .mic && self != .file }
    var symbol: String {
        switch self {
        case .mic: return "mic.fill"
        case .system: return "speaker.wave.2.fill"
        case .file: return "waveform"
        case .app: return "macwindow"
        }
    }
}

struct Phrase {
    var id = UUID()
    let track: Track
    let start: Double
    let samples: [Float]
    var end: Double { start + Double(samples.count) / 16000 }
    var preview = false
    // Centers of VAD-positive frames relative to the committed audio.
    // Used for recovery, including files where there are no previews.
    var voiceCenters: [Int] = []
}

func check(_ status: transcribe_status, _ context: String) throws {
    guard status == TRANSCRIBE_OK else {
        let detail = String(cString: transcribe_status_string(Int32(status.rawValue)))
        throw Problem(L("%@（%@）", context, detail))
    }
}

// Initialize the global registry once, before creating either kind of session.
let backendStatus = transcribe_init_backends_default()

// Kept on the inference queue for one phrase only. Drafts are evidence
// for a second listen, never text to splice into a commit or a paste.
struct PhraseReview {
    enum Plan: Equatable {
        case halves, thirds, quarters
        case around([Int])
        var parts: Int {
            switch self {
            case .halves: return 2
            case .thirds: return 3
            case .quarters: return 4
            case let .around(cuts): return cuts.count + 1
            }
        }
    }
    private typealias Hint = (samples: Int, key: [Character], text: String)
    private var hints: [Hint] = []

    private static func key(_ text: String) -> [Character] {
        text.lowercased().filter { $0.isLetter || $0.isNumber }.map { $0 }
    }

    private static func matched(_ a: [Character], _ b: [Character]) -> Int {
        // Number of characters in common in the same order.
        (a.count + b.count - a.difference(from: b).count) / 2
    }

    // Short loops can be below the decoder's repetition threshold. They
    // should neither lock the display nor win a retry just by being long.
    private static func loop(_ chars: [Character]) -> Bool {
        guard chars.count >= 10 else { return false }
        for period in 1...min(24, chars.count / 4) {
            var run = 0
            for i in period..<chars.count {
                run = chars[i] == chars[i-period] ? run + 1 : 0
                if run >= 3 * period && run + period >= max(10, (chars.count + 1) / 2) { return true }
            }
        }
        return false
    }

    private static func shrank(_ old: [Character], to new: [Character]) -> Bool {
        let lost = old.count - new.count
        return new.isEmpty ? lost >= 3 : lost >= 5 && (new.count * 4 <= old.count * 3 || lost >= 12)
    }

    mutating func display(_ draft: Recognition, samples: Int) -> Bool {
        guard !draft.incomplete, !draft.text.isEmpty else { return false }
        let key = Self.key(draft.text)
        guard !key.isEmpty, !Self.loop(key) else { return false }
        if let last = hints.last, Self.shrank(last.key, to: key), last.key.starts(with: key) {
            return false
        }
        hints.append((samples, key, draft.text))
        return true
    }

    // The final can be LONGER while omitting a sentence in the middle.
    // Look for words that survived two different audio lengths but are
    // missing from the commit. Keep the earliest corroborated endpoint.
    private func displaced(_ base: [Character], samples: Int) -> Hint? {
        for (a, b) in zip(hints, hints.dropFirst()) where b.samples <= samples {
            guard a.key.count >= 8, b.key.starts(with: a.key), !base.starts(with: a.key) else { continue }
            let lost = a.key.count - Self.matched(a.key, base)
            if lost >= 7 && (lost * 2 >= a.key.count || lost >= 12) { return a }
        }
        return nil
    }

    // Retain a single comparison in memory only when a second pass
    // could not verify a large change. This is never part of the transcript.
    func reference(for final: Recognition, samples: Int) -> String? {
        guard final.incomplete else { return nil }
        let base = Self.key(final.text)
        return hints.last { $0.samples <= samples && Self.shrank($0.key, to: base) }?.text
            ?? displaced(base, samples: samples)?.text
    }

    func resolve(_ original: Recognition, phrase: Phrase,
                 retry: (Plan) throws -> Recognition) -> Recognition {
        guard !original.incomplete else { return original }
        let n = phrase.samples.count
        let base = Self.key(original.text)
        // A long VAD phrase can end before the last preview. Its tail
        // belongs to the NEXT phrase and cannot justify restoring words here.
        let larger = hints.filter { $0.samples <= n && Self.shrank($0.key, to: base) }
        let missing = displaced(base, samples: n)
        let speech = Double(phrase.voiceCenters.count) * 0.032
        let sparse = n >= 80_000 && speech >= 3 && Double(base.count) < speech * 1.6
        let suspect = !larger.isEmpty || missing != nil
        guard suspect || (sparse && original.splits == 0) else { return original }
        var fallback = original
        if suspect { fallback.incomplete = true }
        guard n >= 38_400 else { return fallback }
        let plan: Plan
        if let missing, missing.samples >= 19_200, n - missing.samples >= 19_200,
           larger.isEmpty || original.splits > 0 {
            // A quiet midpoint can bisect the lost sentence. Use the last
            // still-matching prefix and the end of the recovered draft as
            // alternate boundaries. Re-read all parts from actual PCM.
            var cuts = [missing.samples]
            if let left = hints.last(where: { $0.samples >= 19_200 && $0.samples <= missing.samples - 19_200 &&
                    $0.key.count >= 4 && base.starts(with: $0.key) }) {
                cuts.insert(left.samples, at: 0)
            }
            plan = .around(cuts)
        } else {
            guard original.splits == 0 else { return fallback }
            plan = sparse && n >= 192_000 && speech >= 8 ? .quarters : .halves
        }
        // Repeating a greedy decode on identical samples seldom helps.
        // Move the boundaries once more only for unresolved draft loss.
        // Include previous cap recovery in the seven-window budget.
        var plans = [plan]
        if suspect && n >= 76_800 && speech >= 2 {
            plans.append(plan == .halves ? .thirds : .halves)
        }
        let evidence = larger + [missing].compactMap { $0 }
        var remaining = 6 - 2 * original.splits
        for (attempt, strategy) in plans.enumerated() {
            guard strategy.parts <= remaining else { break }
            remaining -= strategy.parts
            guard let candidate = try? retry(strategy) else { break }
            guard !candidate.incomplete else { continue }
            let revised = Self.key(candidate.text)
            let gain = revised.count - base.count
            guard gain >= (suspect ? 3 : 5), !Self.loop(revised),
                  Self.matched(base, revised) * 4 >= base.count * 3 else { continue }
            // Extra fragments can introduce false words. Require stronger
            // agreement on the last pass, including most of a lost draft.
            let supported = evidence.contains { hint in
                let shared = Self.matched(hint.key, revised)
                return shared - Self.matched(hint.key, base) >= 3 &&
                    (attempt == 0 || shared * 4 >= 3 * hint.key.count)
            }
            if supported || (sparse && !suspect && revised.count >= 6) { return candidate }
        }
        return fallback
    }
}

final class Decoder {
    let model: ASRModel
    private var haas: HaasEngine?
    private var session: OpaquePointer?
    var backend: String {
        if haas != nil { return "Core ML" }
        guard let session else { return "—" }
        return String(cString: transcribe_model_backend(transcribe_get_model(session)))
    }

    init(directory: URL, contextLimit: Int32 = 0, model: ASRModel = .cohere,
         haasDirectory: URL = HaasModels.directory) throws {
        self.model = model
        if model == .haas {
            haas = try HaasEngine(directory: haasDirectory)
            return
        }
        try check(backendStatus, L("推論エンジンを初期化できません"))
        var params = transcribe_model_load_params()
        transcribe_model_load_params_init(&params)
        params.backend = TRANSCRIBE_BACKEND_AUTO
        let path = directory.appendingPathComponent(ModelFile.asr).path
        var settings = transcribe_session_params()
        transcribe_session_params_init(&settings)
        settings.n_ctx = contextLimit  // default maximum in production, lower for regression tests
        try check(transcribe_open(path, &params, &settings, &session), L("Cohere Transcribe 2 を読み込めません"))
    }

    // A SwiftUI delegate can outlive C++ static destructors on NSApp exit.
    // Release session-owned Metal buffers while the device is still alive.
    func close() {
        haas = nil
        guard let active = session else { return }
        session = nil
        transcribe_close(active)
    }
    deinit { close() }

    func recognize(_ phrase: Phrase, clean: Bool, language: SpeechLanguage, timing: Bool,
                   review: inout PhraseReview) throws -> Recognition? {
        let pcm = phrase.samples
        let result = try decode(pcm, clean: clean, language: language, timing: timing,
                                splitsLeft: phrase.preview ? 0 : 2, refineTiming: !phrase.preview)
        if phrase.preview {
            return review.display(result, samples: pcm.count) ? result : nil
        }
        return review.resolve(result, phrase: phrase) { plan in
            var boundaries: [Int]
            switch plan {
            case let .around(cuts):
                boundaries = [0] + cuts + [pcm.count]
            case .halves:
                boundaries = [0, quietCut(pcm, from: 0, to: pcm.count), pcm.count]
            case .thirds:
                let third = pcm.count / 3
                boundaries = [0, quietCut(pcm, from: 0, to: third * 2, radius: 4_800),
                              quietCut(pcm, from: third, to: pcm.count, radius: 4_800), pcm.count]
            case .quarters:
                let mid = quietCut(pcm, from: 0, to: pcm.count)
                boundaries = [0, mid, pcm.count]
                boundaries.insert(quietCut(pcm, from: 0, to: mid, radius: 3200), at: 1)
                boundaries.insert(quietCut(pcm, from: mid, to: pcm.count, radius: 3200), at: 3)
            }
            var combined: Recognition?
            for (from, to) in zip(boundaries, boundaries.dropFirst()) {
                // Don't ask ASR to invent a sentence from a silent fragment.
                guard phrase.voiceCenters.lazy.filter({ (from..<to).contains($0) }).prefix(4).count >= 4 else { continue }
                let part = try decode(Array(pcm[from..<to]), clean: clean, language: language,
                                      timing: timing, splitsLeft: 0)
                guard !part.incomplete else { return part }
                if combined == nil && from == 0 { combined = part }
                else { combined = (combined ?? Recognition(text: "", words: [])).joined(with: part, offsetMS: from / 16) }
            }
            return combined ?? result
        }
    }

    private func quietCut(_ pcm: [Float], from: Int, to: Int, radius: Int = 12_800) -> Int {
        let middle = (from + to) / 2
        let span = min(radius, (to - from) / 6)
        var energy = Float.greatestFiniteMagnitude, cut = middle
        for i in stride(from: middle - span, to: middle + span, by: 320) {
            let power = pcm[i..<(i+320)].reduce(Float(0)) { $0 + $1 * $1 }
            if power < energy { energy = power; cut = i + 160 }
        }
        return cut
    }

    // Called only on the serial recognition queue. No sockets or audio files.
    func decode(_ pcm: [Float], clean: Bool, language: SpeechLanguage, timing: Bool,
                splitsLeft: Int = 2, refineTiming: Bool = true) throws -> Recognition {
        guard pcm.count >= 320 else { return Recognition(text: "", words: []) }
        let result: Recognition
        if let haas {
            result = try haas.decode(pcm, clean: clean, timing: timing)
        } else {
            result = try cohere(pcm, clean: clean, language: language, timing: timing)
        }
        let text = result.text
        let repeating = Recognition.repeating(text)
        let incomplete = result.incomplete || repeating
        // At most two levels (7 calls), each with new audio boundaries.
        // A preview never competes with a final result for recovery work.
        if incomplete, splitsLeft > 0, pcm.count >= 38_400 {
            let cut = quietCut(pcm, from: 0, to: pcm.count)
            let left = try decode(Array(pcm[..<cut]), clean: clean, language: language, timing: timing,
                                  splitsLeft: splitsLeft - 1, refineTiming: refineTiming)
            let right = try decode(Array(pcm[cut...]), clean: clean, language: language, timing: timing,
                                   splitsLeft: splitsLeft - 1, refineTiming: refineTiming)
            return left.joined(with: right, offsetMS: cut / 16)
        }
        if repeating {
            return Recognition(text: "", words: [], incomplete: true)
        }
        var alignment = result.words
        // Auto may group an entire Japanese sentence into one word. Recover
        // token boundaries for speaker turns, keeping the original text.
        if model == .cohere && refineTiming && !incomplete && timing && language == .auto &&
            TimedWord.needsRefinement(alignment, text: text),
            let detail = try? decode(pcm, clean: clean, language: .ja, timing: true, splitsLeft: 0) {
            alignment = TimedWord.refine(alignment, text: text, detail: detail)
        }
        return Recognition(text: text, words: alignment, incomplete: incomplete)
    }

    private func cohere(_ pcm: [Float], clean: Bool, language: SpeechLanguage, timing: Bool) throws -> Recognition {
        guard let session else { throw Problem(L("音声認識エンジンは終了しました。")) }
        var params = transcribe_run_params()
        transcribe_run_params_init(&params)
        params.timestamps = timing ? TRANSCRIBE_TIMESTAMPS_WORD : TRANSCRIBE_TIMESTAMPS_NONE
        params.transcript_style = clean ? TRANSCRIBE_TRANSCRIPT_STYLE_CLEAN : TRANSCRIBE_TRANSCRIPT_STYLE_VERBATIM
        let status = language.rawValue.withCString { code in
            params.language = language == .auto ? nil : code
            return pcm.withUnsafeBufferPointer {
                transcribe_run(session, $0.baseAddress, Int32($0.count), &params)
            }
        }
        // Both statuses carry a partial result. Handle them before the general
        // error check, while this session still owns this utterance's data.
        let partial = status == TRANSCRIBE_ERR_OUTPUT_TRUNCATED || status == TRANSCRIBE_ERR_OUTPUT_REPETITION
        if !partial { try check(status, L("音声認識に失敗しました")) }
        let text = transcribe_full_text(session).map { String(cString: $0) }?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return Recognition(text: text, words: timing ? words() : [],
                           incomplete: partial || transcribe_was_truncated(session))
    }

    // Read before the next transcribe_run replaces the session-owned text.
    private func words() -> [TimedWord] {
        (0..<transcribe_n_words(session)).compactMap { index in
            var word = transcribe_word()
            transcribe_word_init(&word)
            guard transcribe_get_word(session, index, &word) == TRANSCRIBE_OK,
                  let text = word.text else { return nil }
            return TimedWord(text: String(cString: text), start: Int(word.t0_ms), end: Int(word.t1_ms))
        }
    }
}

// One independent recurrent state per input. One probability covers 512 samples.
final class Silero {
    private var model: OpaquePointer?
    private var state: OpaquePointer?
    init(directory: URL) throws {
        try check(backendStatus, L("発話検出を初期化できません"))
        var params = transcribe_model_load_params()
        transcribe_model_load_params_init(&params)
        params.backend = TRANSCRIBE_BACKEND_CPU
        let path = directory.appendingPathComponent(ModelFile.vad).path
        try check(transcribe_model_load_file(path, &params, &model), L("Silero VAD を読み込めません"))
        var settings = transcribe_vad_session_params()
        transcribe_vad_session_params_init(&settings)
        settings.n_threads = 1
        try check(transcribe_vad_session_init(model, &settings, &state), L("発話検出を開始できません"))
    }

    deinit {
        transcribe_vad_session_free(state)
        transcribe_model_free(model)
    }

    func probability(_ frame: ArraySlice<Float>) throws -> Float {
        precondition(frame.count == 512)
        let status = frame.withUnsafeBufferPointer { transcribe_vad_stream_feed(state, $0.baseAddress, 512) }
        try check(status, L("発話を検出できません"))
        guard let p = transcribe_vad_probs(state) else { throw Problem(L("発話確率を取得できません")) }
        return p.pointee
    }

    func reset() { transcribe_vad_stream_reset(state) }
}

// Hold a short pre-roll so that low-energy consonants survive the VAD onset.
// End on a pause. For uninterrupted speech choose a quiet 32 ms frame near
// the maximum duration, and carry the entire unconsumed tail forward.
final class Segmenter {
    // DownEcho's endpoint policy on top of raw Silero probabilities.
    // All counts are 512-sample frames (32 ms at 16 kHz).
    enum Endpoint {
        static let onset: Float = 0.47
        static let continuation: Float = 0.31
        static let minimumVoiced = 4
        static let minimumAtStop = 3
        static let preRoll = 9
        static let trailing = 6
        static let nextPreRoll = 8

        static func pauseFrames(track: Track, joinShort: Bool, buffered: Int, quiet: Int) -> Int {
            // A brief hesitation can isolate a word from the question it
            // completes. Give only very short auto-language playback a
            // wider window. Previews and microphone latency stay unchanged.
            if joinShort && track.isPlayback && buffered - quiet <= 64 { return 58 }
            if joinShort && buffered - quiet < 125 { return 38 }
            if buffered >= 260 { return 9 }
            return track == .mic ? 19 : 24
        }
    }

    private let track: Track
    private let vad: Silero
    private let previews: Bool
    var joinShort: Bool
    private var residual = [Float]()
    private var audio = [Float]()
    private var origin: Double = 0
    private var framesSeen = 0
    private var voiced = 0
    private var voiceCenters = [Int]() // in the stream's sample clock
    private var quiet = 0
    private var phraseID = UUID()
    // Count from the start of the buffered pre-roll, including the first preview.
    // A long utterance can be cut anywhere in the last 86 frames.
    // Streaming diarization may consume only the irreversible prefix.
    static let limitFrames = 456
    static let trimFrames = 86
    static let safePrefix = (limitFrames - trimFrames) * 512
    private static let firstDraft = 40
    private var nextPreview = Segmenter.firstDraft
    private let emit: (Phrase) -> Void
    private(set) var speaking = false

    init(directory: URL, track: Track, previews: Bool, joinShort: Bool = false, emit: @escaping (Phrase) -> Void) throws {
        self.track = track
        self.previews = previews
        self.joinShort = joinShort
        self.emit = emit
        vad = try Silero(directory: directory)
    }

    func feed(_ samples: [Float], at time: Double) throws {
        guard !samples.isEmpty else { return }
        let expected = origin + Double(framesSeen * 512 + residual.count) / 16000
        if framesSeen == 0 && residual.isEmpty {
            origin = time
        } else if time - expected > 0.45 { // device suspended between callbacks
            try finish()
            origin = time
        }
        residual += samples
        var offset = 0
        while offset + 512 <= residual.count {
            try step(residual[offset..<(offset + 512)])
            offset += 512
        }
        residual.removeFirst(offset)
    }

    private func step(_ frame: ArraySlice<Float>) throws {
        framesSeen += 1
        let p = try vad.probability(frame)
        audio += frame
        if p >= (speaking ? Endpoint.continuation : Endpoint.onset) {
            voiced += 1
            voiceCenters.append(framesSeen * 512 - 256)
            quiet = 0
            speaking = true
        } else if speaking {
            quiet += 1
        } else if audio.count > Endpoint.preRoll * 512 {
            audio.removeFirst(512)
        }
        guard speaking else { return }
        let n = audio.count / 512
        // Auto detection is less reliable below four seconds. Let nearby
        // short playback utterances share context, without delaying dictation.
        let pause = Endpoint.pauseFrames(track: track, joinShort: joinShort, buffered: n, quiet: quiet)
        if quiet >= pause {
            if voiced >= Endpoint.minimumVoiced { send(audio.count - max(0, quiet - Endpoint.trailing) * 512) }
            resetPhrase(retain: min(audio.count, Endpoint.nextPreRoll * 512))
        } else if n >= Self.limitFrames {
            var best = Float.greatestFiniteMagnitude
            var cut = n - 1
            for index in (n - Self.trimFrames)..<n {
                let energy = audio[(index * 512)..<((index + 1) * 512)].reduce(Float(0)) { $0 + $1 * $1 }
                if energy < best { best = energy; cut = index }
            }
            let count = cut * 512 + 256
            send(count)
            let boundary = framesSeen * 512 - audio.count + count
            voiceCenters.removeAll { $0 < boundary }
            audio.removeFirst(count)
            phraseID = UUID()
            nextPreview = Self.firstDraft
            voiced = Endpoint.minimumVoiced
        } else if previews && n >= nextPreview && voiced >= Endpoint.minimumVoiced && quiet < Endpoint.trailing {
            send(audio.count, preview: true)
            nextPreview = n + Self.firstDraft
        }
    }

    private func send(_ count: Int, preview: Bool = false) {
        let originSample = framesSeen * 512 - audio.count
        let start = origin + Double(originSample) / 16000
        let centers = preview ? [] : voiceCenters.compactMap { sample -> Int? in
            let offset = sample - originSample
            return (0..<count).contains(offset) ? offset : nil
        }
        emit(Phrase(id: phraseID, track: track, start: max(0, start),
                    samples: Array(audio.prefix(count)), preview: preview, voiceCenters: centers))
    }

    private func resetPhrase(retain count: Int) {
        voiceCenters.removeAll(keepingCapacity: true)
        audio = Array(audio.suffix(count))
        quiet = 0
        voiced = 0
        speaking = false
        nextPreview = Self.firstDraft
        phraseID = UUID()
    }

    func finish() throws {
        if !residual.isEmpty {
            residual += [Float](repeating: 0, count: 512 - residual.count)
            try step(residual[...])
            residual.removeAll()
        }
        // Stopping immediately after a short word must still commit it.
        if voiced >= Endpoint.minimumAtStop { send(audio.count) }
        resetPhrase(retain: 0)
        framesSeen = 0
        vad.reset()
    }
}
