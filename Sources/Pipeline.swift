import AVFoundation

struct SpeakerID: Hashable, Identifiable, Codable {
    let session: UUID
    let track: Track
    let number: Int
    var id: Self { self }
    var initialName: String { L("話者 %@", String(number)) }
}

struct SpeakerBook {
    private(set) var names = [SpeakerID: String]()
    private var colors = [SpeakerID: Int]()
    func name(_ id: SpeakerID) -> String { names[id] ?? id.initialName }
    func color(_ id: SpeakerID) -> Int { colors[id] ?? (id.number - 1) }
    mutating func register(_ line: Line) {
        for id in line.identities where colors[id] == nil { colors[id] = colors.count % 8 }
    }
    mutating func rename(_ id: SpeakerID, to text: String) {
        let trimmed = text.components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        names[id] = trimmed.isEmpty ? nil : String(trimmed.prefix(40))
    }
}

struct Line: Identifiable, Equatable, Codable {
    var id: UUID
    let track: Track
    let start: Double
    let end: Double
    var text: String
    var preview: Bool
    var speakers: [Int]? = nil
    var session = UUID()
    var wallTime: Date? = nil
    var incomplete = false
    var reference: String? = nil
    var identities: [SpeakerID] {
        (speakers ?? []).map { SpeakerID(session: session, track: track, number: $0) }
    }
    func label(_ book: SpeakerBook) -> String {
        guard let speakers else { return track.rawValue }
        let names = speakers.isEmpty ? L("話者不明") : identities.map(book.name).joined(separator: "＋")
        return "\(track.rawValue) · \(names)"
    }
    func time(absolute: Bool) -> String {
        if absolute, let wallTime {
            let parts = Calendar.current.dateComponents([.hour, .minute, .second], from: wallTime)
            return String(format: "%02d:%02d:%02d", parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
        }
        return Transcript.clock(start)
    }
}

// A provisional phrase may grow from one to many rows and later shrink.
// Match by phrase plus ordinal so simultaneous tracks never erase each other.
struct DraftRows {
    private var ids = [UUID: [UUID]]()
    private(set) var changedFrom = 0
    private(set) var removed = [UUID]()
    mutating func replace(_ incoming: [Line], in document: inout [Line]) -> [Line] {
        changedFrom = document.count
        removed.removeAll(keepingCapacity: true)
        guard let first = incoming.first else { return [] }
        let previous = ids.removeValue(forKey: first.id) ?? []
        for id in previous.reversed() {
            if let index = document.lastIndex(where: { $0.id == id && $0.preview }) {
                changedFrom = min(index, changedFrom)
                removed.append(id)
                document.remove(at: index)
            }
        }
        var rows = incoming
        for i in rows.indices {
            if i < previous.count { rows[i].id = previous[i] }
            let row = rows[i]
            guard !row.text.isEmpty || row.incomplete else { continue }
            let index = document.lastIndex { $0.start <= row.start }.map { $0 + 1 } ?? 0
            changedFrom = min(index, changedFrom)
            document.insert(row, at: index)
        }
        if first.preview { ids[first.id] = rows.map(\.id) }
        return rows
    }
}

// SwiftUI may coalesce several batches before a panel gets an update.
// Keep a bounded history so each panel can catch up independently.
struct TranscriptChanges {
    private(set) var revision = 0
    private var recent = [Int?]()  // nil = speaker names only

    mutating func record(from first: Int?) {
        if recent.count == 32 { recent.removeFirst() }
        recent.append(first)
        revision += 1
    }

    func since(_ previous: Int) -> (first: Int, labels: Bool) {
        guard previous >= revision - recent.count, previous <= revision else { return (0, true) }
        var first = Int.max
        var labels = false
        for change in recent.suffix(revision - previous) {
            if let change { first = min(first, change) }
            else { labels = true }
        }
        return (first, labels)
    }
}

// Committed rows are immutable while a session is running. Only the
// suffix affected by the interleaved draft streams can change markers.
struct TranscriptIndex {
    private(set) var markers = Set<UUID>()
    private(set) var characters = 0

    mutating func rebuild(_ rows: [Line]) {
        markers.removeAll(keepingCapacity: true)
        characters = 0
        for i in rows.indices {
            if !rows[i].preview { characters += rows[i].text.count }
            updateMarker(rows, i)
        }
    }

    mutating func update(_ rows: [Line], batch: [Line], change: DraftRows) {
        for line in batch where !line.preview { characters += line.text.count }
        markers.subtract(change.removed)
        for i in change.changedFrom..<rows.count { updateMarker(rows, i) }
    }

    private mutating func updateMarker(_ rows: [Line], _ i: Int) {
        if i == 0 || rows[i].track != rows[i-1].track || rows[i].session != rows[i-1].session {
            markers.insert(rows[i].id)
        } else { markers.remove(rows[i].id) }
    }
}

struct Throughput {
    let audio: Double
    let duration: Double
    let characters: Int
    var draftDuration: Double = 0
    var start: Double? = nil
    var inferenceTime: Double { duration + draftDuration }
    var factor: Double { audio / inferenceTime }
    var charactersPerSecond: Double { Double(characters) / inferenceTime }
}

struct Performance {
    private var recent = [Throughput]()
    mutating func add(_ sample: Throughput) {
        guard sample.duration > 0, sample.audio > 0 else { return }
        recent.append(sample)
        if recent.count > 5 { recent.removeFirst() }
    }
    var total: Throughput? {
        guard !recent.isEmpty else { return nil }
        // The decoder serializes work from all sources. Simultaneous
        // microphone and playback speech occupy just one media interval.
        var end = -Double.infinity
        var seconds = 0.0
        for sample in recent.sorted(by: { ($0.start ?? .infinity) < ($1.start ?? .infinity) }) {
            guard let start = sample.start else { seconds += sample.audio; continue }
            seconds += max(0, start + sample.audio - max(start, end))
            end = max(end, start + sample.audio)
        }
        return Throughput(audio: seconds,
                          duration: recent.reduce(0) { $0 + $1.duration },
                          characters: recent.reduce(0) { $0 + $1.characters },
                          draftDuration: recent.reduce(0) { $0 + $1.draftDuration })
    }
    static func memory() -> (footprint: UInt64, resident: UInt64)? {
        var info = task_vm_info_data_t()
        var size = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let capacity = Int(size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &size)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return (info.phys_footprint, info.resident_size)
    }
}

enum Event {
    case level(Track, Double, Bool)
    case lines([Line])
    case performance(Throughput)
    case progress(Double, Double)
    case failure(String)
    case warning(String)
    case recorded(URL)
    case recordingIssue(String)
    case incomplete(Track, Double)
    case done
}

final class StopToken {
    private let lock = NSLock()
    private var stopped = false
    var requested: Bool { lock.withLock { stopped } }
    func request() { lock.withLock { stopped = true } }
}

// A sub-second interjection alone carries little language evidence. Only
// completed, longer microphone phrases can establish or renew this hint.
// Scope it to one live pipeline so it cannot leak across recordings.
struct MicrophoneLanguageContext {
    private var japaneseCount = 0
    private var lastEnd: Double?

    private func recent(_ start: Double) -> Bool {
        guard let lastEnd else { return false }
        // Consecutive phrases can share padding retained by the segmenter.
        let padding = Double(Segmenter.Endpoint.nextPreRoll * 512) / 16000
        return (-padding...30).contains(start - lastEnd)
    }

    func prepare(_ phrase: Phrase, model: ASRModel, requested: SpeechLanguage,
                 review: inout PhraseReview) -> SpeechLanguage {
        guard model == .cohere, requested == .auto, phrase.track == .mic, !phrase.preview,
              phrase.samples.count <= 24_000, japaneseCount >= 2, recent(phrase.start) else { return requested }
        // A longer auto-detected preview in another language is not evidence
        // of dropped words in a Japanese final for the same audio.
        review = PhraseReview()
        return .ja
    }

    mutating func observe(_ phrase: Phrase, text: String, requested: SpeechLanguage) {
        guard phrase.track == .mic, !phrase.preview else { return }
        if requested != .auto || !recent(phrase.start) { japaneseCount = 0 }
        guard requested == .auto, phrase.samples.count > 24_000,
              text.filter({ $0.isLetter }).count >= 4 else { return }
        let kana = text.unicodeScalars.filter { (0x3041...0x3096).contains($0.value) || (0x30a1...0x30fa).contains($0.value) }
        // Sparse kana and all-Han phrases are inconclusive. Neither can
        // renew the timeout or count as another Japanese utterance.
        if kana.count >= 3 {
            japaneseCount = min(2, japaneseCount + 1)
            lastEnd = phrase.end
        } else if kana.isEmpty && !text.unicodeScalars.contains(where: { (0x3400...0x9fff).contains($0.value) }) {
            japaneseCount = 0
            lastEnd = nil
        }
    }
}

struct RecognitionOptions: Equatable {
    var clean: Bool
    var diarize: Bool
    var language: SpeechLanguage
}

// The UI can update settings while the file reader owns the signal queue.
// Only the serial decoder calls resolve. A preview and its final result
// must use the same settings, including Nemotron's incremental prefix.
final class RecognitionPolicy {
    private let lock = NSLock()
    private var next: RecognitionOptions
    private var resetLanguage = false
    // Only the serial decoder touches the context and pending phrases.
    var microphoneLanguage = MicrophoneLanguageContext()
    private var pending = [Track: (UUID, RecognitionOptions)]()

    init(_ initial: RecognitionOptions) { next = initial }
    func update(_ value: RecognitionOptions) {
        lock.withLock {
            if next.language != value.language { resetLanguage = true }
            next = value
        }
    }
    var current: RecognitionOptions { lock.withLock { next } }

    func resolve(_ phrase: Phrase) -> RecognitionOptions {
        let prior = pending[phrase.track]
        let value: RecognitionOptions
        if let prior, prior.0 == phrase.id {
            value = prior.1
        } else {
            value = lock.withLock {
                // Honor the snapshot of an in-flight phrase. Even an Auto →
                // English → Auto round trip in silence starts a fresh context.
                if phrase.track == .mic && resetLanguage {
                    microphoneLanguage = MicrophoneLanguageContext()
                    resetLanguage = false
                }
                return next
            }
        }
        pending[phrase.track] = phrase.preview ? (phrase.id, value) : nil
        return value
    }
}

// The signal queue owns all converter/VAD state. Inference is serialized on
// another queue so that a slow decode cannot block an input callback.
final class Pipeline {
    private let signal = DispatchQueue(label: "local.downecho.vad", qos: .userInitiated)
    private let inference = DispatchQueue(label: "local.downecho.decode", qos: .userInitiated)
    private let capacity: DispatchSemaphore
    private let backlog = NSLock()
    private var pendingFinals = 0
    // Coalesce work by source. A simultaneous mic and system update can
    // both appear, without enqueuing increasingly stale copies of either.
    private var drafts = [Track: Phrase]()
    private var draftCost = [Track: Double]() // inference queue
    private var reviews = [UUID: PhraseReview]() // inference queue, one entry per active phrase
    private var micOptions: MicrophoneOptions
    private var microphone: MicrophoneProcessing?
    private var segments: [Track: Segmenter] = [:]
    private var converters: [Track: Resampler] = [:]
    private var lastMeter: [Track: Double] = [:]
    private var lastEnd: [Track: Double] = [:]
    private var lastBuffer: [Track: Double] = [:]
    private var closed = false
    private var recording: Recording?
    private let token = StopToken()
    private let decoder: Decoder
    private let directory: URL
    private let policy: RecognitionPolicy
    private var diarizationFailed = false
    private var diarizer: Nemotron?
    private let offline: Bool
    // Inference queue only. Keep phrases only until their audio is covered
    // by the offline model's processed_ms, including the final partial chunk.
    private var filePhrases = [Phrase]()
    private var coveredMS: Int64 = 0
    private var fileDiarizationTime = 0.0
    private let callback: (Event) -> Void
    private var zero: Double = 0

    init(directory: URL, decoder: Decoder, clean: Bool, tracks: [Track], diarize: Bool = true, language: SpeechLanguage = .auto,
         recordingFolder: URL? = nil, microphoneOptions: MicrophoneOptions = .init(),
         callback: @escaping (Event) -> Void) throws {
        // File blocks are about a second. Double the former live headroom
        // for temporary decode retries, while keeping both queues bounded.
        capacity = DispatchSemaphore(value: tracks == [.file] ? 16 : max(12, tracks.count * 3))
        micOptions = microphoneOptions
        microphone = MicrophoneProcessing.make(microphoneOptions, tracks: Set(tracks))
        self.directory = directory
        policy = RecognitionPolicy(RecognitionOptions(clean: clean, diarize: diarize, language: language))
        offline = diarize && tracks == [.file]
        if diarize { diarizer = try Nemotron(directory: directory) }
        self.callback = callback
        self.decoder = decoder
        if let recordingFolder, !tracks.contains(.file) {
            do { recording = try Recording(folder: recordingFolder) }
            catch { throw Problem(L("録音先を確認してください。%@", error.localizedDescription)) }
        }
        for track in tracks {
            converters[track] = Resampler()
            segments[track] = try makeSegmenter(track)
        }
    }

    private func makeSegmenter(_ track: Track) throws -> Segmenter {
        try Segmenter(directory: directory, track: track, previews: track != .file,
                      joinShort: policy.current.language == .auto && track != .mic) {
            [weak self] phrase in self?.recognize(phrase)
        }
    }

    // Stage the fallible work before touching any live source. Inputs queues
    // the returned commit between the last old and the first new callback.
    // The WAV, clock, retained tracks and speaker sessions stay in place.
    func prepareSwitch(removing: Set<Track>, adding: Set<Track>) throws -> () -> Void {
        let staged = try adding.map { ($0, try makeSegmenter($0)) }
        return { [self] in
            signal.async { [self] in
                guard !closed else { return }
                for track in removing {
                    finishTrack(track)
                    segments[track] = nil
                    converters[track] = nil
                    lastMeter[track] = nil
                    lastBuffer[track] = nil
                    lastEnd[track] = nil
                    notify(.level(track, 0, false))
                }
                for (track, segmenter) in staged {
                    converters[track] = Resampler()
                    segments[track] = segmenter
                }
                resetMicrophone()
            }
        }
    }

    // Drain held mic samples on the original clock before any route or
    // settings change. Never carry a room estimate across playback sources.
    private func resetMicrophone() {
        if let segment = segments[.mic] {
            do { try microphone?.drain { try segment.feed($0, at: $1) } }
            catch { notify(.failure(error.localizedDescription)) }
        }
        microphone = MicrophoneProcessing.make(micOptions, tracks: Set(segments.keys))
    }

    func updateMicrophone(_ options: MicrophoneOptions) {
        signal.async { [self] in
            guard !closed, micOptions != options else { return }
            micOptions = options
            resetMicrophone()
        }
    }

    func updateRecognition(_ options: RecognitionOptions) {
        policy.update(options)
    }

    private func notify(_ event: Event) {
        DispatchQueue.main.async { [callback] in callback(event) }
    }

    private func recognize(_ phrase: Phrase) {
        if phrase.preview {
            let schedule = backlog.withLock {
                drafts.updateValue(phrase, forKey: phrase.track) == nil
            }
            if schedule {
                let track = phrase.track
                inference.async { [self] in
                    let next: Phrase? = backlog.withLock {
                        let latest = drafts.removeValue(forKey: track)
                        return pendingFinals == 0 ? latest : nil
                    }
                    if let next { process(next) }
                }
            }
            return
        }
        if phrase.track == .file {
            capacity.wait()
        } else if capacity.wait(timeout: .now()) != .success {
            notify(.failure(L("認識処理が追いつきませんでした。一部の発話が抜けたため停止しました。入力元を減らしてお試しください。")))
            return
        }
        backlog.withLock { pendingFinals += 1 }
        inference.async { [self] in
            defer {
                backlog.withLock { pendingFinals -= 1 }
                capacity.signal()
            }
            if offline {
                filePhrases.append(phrase)
                drainFile()
            } else {
                process(phrase)
            }
        }
    }

    private func submitFileAudio(_ samples: [Float]) {
        guard offline, !samples.isEmpty, !token.requested else { return }
        // Backpressure applies to audio too, even during long silences.
        capacity.wait()
        inference.async { [self] in
            defer { capacity.signal() }
            guard !token.requested, let model = diarizer else { return }
            let began = ProcessInfo.processInfo.systemUptime
            do { coveredMS = try model.appendFile(samples) }
            catch {
                diarizer = nil
                notify(.warning(L("話者分離のみ停止しました。%@", error.localizedDescription)))
            }
            fileDiarizationTime += ProcessInfo.processInfo.systemUptime - began
            drainFile()
        }
    }

    private func drainFile(finished: Bool = false) {
        while let phrase = filePhrases.first {
            if token.requested { filePhrases.removeAll(); return }
            guard finished || diarizer == nil || Int64(ceil(phrase.end * 1000)) <= coveredMS else { return }
            filePhrases.removeFirst()
            process(phrase)
        }
    }

    private func process(_ phrase: Phrase) {
        if token.requested && (phrase.preview || phrase.track == .file) { return }
        do {
            let began = ProcessInfo.processInfo.systemUptime
            defer {
                if phrase.preview { draftCost[phrase.track, default: 0] += ProcessInfo.processInfo.systemUptime - began }
            }
            let options = policy.resolve(phrase)
            var turns: [Turn]?
            // File diarization has a continuous media clock. Live streams
            // can pause between phrases and keep the same speaker cache.
            if (phrase.track == .file ? offline : options.diarize) && !diarizationFailed {
                do {
                    if diarizer == nil && !offline { diarizer = try Nemotron(directory: directory) }
                    turns = offline ? try diarizer?.fileTurns(for: phrase) : try diarizer?.identify(phrase)
                } catch {
                    diarizationFailed = true
                    diarizer = nil
                    notify(.warning(L("話者分離のみ停止しました。%@", error.localizedDescription)))
                }
            }
            // Diarization may have taken long enough for a newer draft or a
            // final to arrive. Keep the committed audio prefix, skip stale ASR.
            if phrase.preview && (token.requested || backlog.withLock({
                pendingFinals > 0 || drafts[phrase.track] != nil
            })) { return }
            let multiple = Set((turns ?? []).map(\.speaker)).count > 1
            var review = reviews.removeValue(forKey: phrase.id) ?? PhraseReview()
            defer { if phrase.preview { reviews[phrase.id] = review } }
            let language = policy.microphoneLanguage.prepare(phrase, model: decoder.model,
                                                             requested: options.language, review: &review)
            guard let result = try decoder.recognize(phrase, clean: options.clean, language: language,
                                                     timing: multiple, review: &review) else { return }
            if decoder.model == .cohere && !result.incomplete {
                policy.microphoneLanguage.observe(phrase, text: result.text, requested: options.language)
            }
            if result.incomplete {
                if phrase.preview { return }
                notify(.incomplete(phrase.track, phrase.start))
            }
            if phrase.preview && (result.text.isEmpty || token.requested) { return }
            var rows: [Line]
            if let turns, !phrase.preview || !turns.isEmpty {
                rows = SpeakerAlignment.split(phrase: phrase, text: result.text, words: result.words, turns: turns)
                SpeakerAlignment.previewLabels(&rows, turns: turns, phrase: phrase)
            } else {
                rows = [Line(id: phrase.id, track: phrase.track, start: phrase.start, end: phrase.end,
                             text: result.text, preview: phrase.preview)]
            }
            let reference = review.reference(for: result, samples: phrase.samples.count)
            for i in rows.indices {
                rows[i].preview = phrase.preview
                // The comparison spans the entire phrase, not each speaker.
                rows[i].incomplete = result.incomplete && i == rows.startIndex
                rows[i].reference = i == rows.startIndex ? reference : nil
            }
            notify(.lines(rows))
            if !phrase.preview {
                notify(.performance(Throughput(audio: phrase.end - phrase.start,
                         duration: ProcessInfo.processInfo.systemUptime - began + fileDiarizationTime, characters: result.text.count,
                         draftDuration: draftCost.removeValue(forKey: phrase.track) ?? 0, start: phrase.start)))
                fileDiarizationTime = 0
            }
        } catch {
            if !phrase.preview { notify(.failure(error.localizedDescription)) }
        }
    }

    func startClock() { zero = ProcessInfo.processInfo.systemUptime }

    func receive(_ track: Track, buffer: AVAudioPCMBuffer, uptime: Double) {
        signal.async { [self] in
            guard !closed, segments[track] != nil else { return }
            let duration = Double(buffer.frameLength) / buffer.format.sampleRate
            let position = max(0, uptime - zero - duration)
            lastBuffer[track] = uptime
            do { try feed(track, buffer: buffer, at: position) }
            catch { notify(.failure(error.localizedDescription)) }
        }
    }

    // Some audio devices suspend the callback entirely when playback pauses.
    // No zero frames will then arrive to close the current VAD segment.
    func checkForPause(at uptime: Double) {
        signal.async { [self] in
            guard !closed else { return }
            for (track, last) in lastBuffer where uptime - last > 0.95 {
                lastBuffer[track] = nil
                finishTrack(track)
                notify(.level(track, 0, false))
            }
        }
    }

    private func feed(_ track: Track, buffer: AVAudioPCMBuffer, at position: Double) throws {
        guard let converter = converters[track], let segmenter = segments[track] else { return }
        let samples = try converter.convert(buffer)
        // Keep contiguous samples on the exact same clock as the VAD.
        // Reset at discontinuities rather than accumulating callback jitter.
        let previous = lastEnd[track] ?? position
        let start = position - previous > 0.45 ? position : previous
        if !samples.isEmpty {
            lastEnd[track] = start + Double(samples.count) / 16000
            record(samples, at: start)
            if track.isPlayback { microphone?.playback(samples, at: start) }
        }
        if track == .file { submitFileAudio(samples) }
        if !segmenter.speaking { segmenter.joinShort = track != .mic && policy.current.language == .auto }
        if track == .mic, let microphone {
            try microphone.receive(samples, at: start) { try segmenter.feed($0, at: $1) }
        } else {
            try segmenter.feed(samples, at: position)
        }
        if track != .file, position - (lastMeter[track] ?? -1) >= 0.06, !samples.isEmpty {
            let rms = sqrt(samples.reduce(0.0) { $0 + Double($1 * $1) } / Double(samples.count))
            let volume = min(1, max(0, (20 * log10(max(0.00001, rms)) + 65) / 60))
            notify(.level(track, volume, segmenter.speaking))
            lastMeter[track] = position
        }
    }

    private func record(_ samples: [Float], at position: Double) {
        guard let recording else { return }
        do { try recording.append(samples, at: position) }
        catch {
            self.recording = nil
            notify(.recordingIssue(recording.failure(error)))
        }
    }

    func read(_ url: URL) {
        signal.async { [self] in
            defer { flush() }
            do {
                let file = try AVAudioFile(forReading: url)
                let format = file.processingFormat
                let frames = AVAudioFrameCount(min(65536, max(8192, format.sampleRate)))
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames), file.length > 0
                else { throw Problem(L("音声のあるファイルを開いてください。")) }
                var reported = -1.0
                while !token.requested && file.framePosition < file.length {
                    let more = try autoreleasepool { () throws -> Bool in
                        let position = Double(file.framePosition) / format.sampleRate
                        try file.read(into: buffer)
                        guard buffer.frameLength > 0 else { return false }
                        try feed(.file, buffer: buffer, at: position)
                        return true
                    }
                    guard more else { break }
                    let fraction = Double(file.framePosition) / Double(file.length)
                    if fraction - reported >= 0.005 || fraction >= 1 {
                        notify(.progress(fraction, Double(file.framePosition) / format.sampleRate))
                        reported = fraction
                    }
                }
            } catch { notify(.failure(L("音声ファイルを読み込めません。%@", error.localizedDescription))) }
        }
    }

    func stop() {
        token.request()
        let duration = zero > 0 ? ProcessInfo.processInfo.systemUptime - zero : 0
        signal.async { [self] in flush(duration: duration) }
    }

    // Only for an aborted start or app termination, after stopping inputs.
    // Wait in signal → inference order, without requiring a main-queue reply.
    func discard() {
        token.request()
        signal.sync { closed = true }
        inference.sync { diarizer = nil }
    }

    private func finishTrack(_ track: Track) {
        guard let segment = segments[track] else { return }
        do {
            let tail = try converters[track]?.drain() ?? []
            let position = lastEnd.removeValue(forKey: track) ?? 0
            record(tail, at: position)
            if track.isPlayback { microphone?.playback(tail, at: position) }
            if track == .file { submitFileAudio(tail) }
            if track == .mic, let microphone {
                try microphone.receive(tail, at: position, end: true) { try segment.feed($0, at: $1) }
            } else {
                try segment.feed(tail, at: position)
            }
            try segment.finish()
        } catch { notify(.failure(error.localizedDescription)) }
    }

    private func flush(duration: Double = 0) {
        guard !closed else { return }
        closed = true
        for track in segments.keys { finishTrack(track) }
        if let recording {
            defer { self.recording = nil }
            do {
                if let url = try recording.finish(duration: duration) { notify(.recorded(url)) }
                else { notify(.recordingIssue(L("音声が届かなかったため録音は保存されませんでした。"))) }
            } catch { notify(.recordingIssue(recording.failure(error))) }
        }
        // Results reach the main queue before .done, including the last word.
        inference.async { [self] in
            if !offline || !token.requested {
                let began = ProcessInfo.processInfo.systemUptime
                do { try diarizer?.finish() }
                catch { diarizer = nil; notify(.warning(error.localizedDescription)) }
                if offline { fileDiarizationTime += ProcessInfo.processInfo.systemUptime - began }
            }
            if offline { drainFile(finished: true) }
            diarizer = nil
            notify(.done)
        }
    }
}

enum Transcript {
    static func clock(_ seconds: Double) -> String {
        let n = max(0, Int(seconds))
        return String(format: "%02d:%02d:%02d", n / 3600, (n / 60) % 60, n % 60)
    }

    static func timestamp(_ seconds: Double) -> String {
        let ms = Int((seconds * 1000).rounded())
        return clock(Double(ms / 1000)) + String(format: ",%03d", ms % 1000)
    }

    static func needsSpace(_ a: Character, _ b: Character) -> Bool {
        a.isASCII && b.isASCII && (a.isLetter || a.isNumber || ".!?,:;".contains(a)) &&
            (b.isLetter || b.isNumber)
    }
    static func join(_ left: String, _ right: String) -> String {
        guard let a = left.last, let b = right.first, needsSpace(a, b) else { return left + right }
        return left + " " + right
    }

    static func destination(_ chosen: URL, suffix: String) -> URL {
        var base = chosen
        while base.pathExtension.lowercased() == suffix { base.deletePathExtension() }
        return base.appendingPathExtension(suffix)
    }

    static func render(_ lines: [Line], subtitle: Bool = false, annotated: Bool = false,
                       book: SpeakerBook = SpeakerBook(), absolute: Bool = false, origin: Double = 0) -> String {
        let rows = lines.filter { !$0.preview && !$0.text.isEmpty }
        let multiple = Set(rows.map(\.track)).count > 1
        return rows.enumerated().map { index, line in
            let speaker = multiple || line.speakers != nil || line.track.isPlayback ? "【\(line.label(book))】" : ""
            if subtitle {
                return "\(index + 1)\n\(timestamp(max(0, line.start - origin))) --> \(timestamp(max(0, line.end - origin)))\n\(speaker)\(line.text)\n"
            }
            let label = annotated ? "[\(line.time(absolute: absolute))] \(line.label(book))  " : speaker
            return label + line.text
        }.joined(separator: "\n")
    }
}
