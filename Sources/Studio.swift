import AppKit
import AVFoundation
import ApplicationServices
import UniformTypeIdentifiers

enum Phase {
    case idle, armed, starting, live, reading, finishing
    var title: String {
        switch self {
        case .idle: return "待機中"
        case .armed: return "入力テスト"
        case .starting: return "準備中"
        case .live: return "文字起こし中"
        case .reading: return "読み込み中"
        case .finishing: return "処理中"
        }
    }
}

// Live levels change up to 16 times a second per input. Only meters
// and the empty-document indicator subscribe to these events.
final class InputLevels: ObservableObject {
    @Published var meters = [Track: Double]()
    @Published var speaking = Set<Track>()
    func update(_ track: Track, volume: Double, voice: Bool) {
        if meters[track] != volume { meters[track] = volume }
        if voice != speaking.contains(track) {
            if voice { speaking.insert(track) } else { speaking.remove(track) }
        }
    }
}

final class Studio: ObservableObject {
    @Published var source: Source = .mic
    @Published var microphone = UserDefaults.standard.string(forKey: "microphoneUID") ?? "" {
        didSet { UserDefaults.standard.set(microphone, forKey: "microphoneUID") }
    }
    @Published private(set) var microphones = [Microphone]()
    private var deviceMonitor: MicrophoneMonitor?
    func refreshMicrophones() {
        if let found = try? Microphone.discover(), found != microphones { microphones = found }
    }
    @Published var language = SpeechLanguage(rawValue: UserDefaults.standard.string(forKey: "speechLanguage") ?? "") ?? .auto {
        didSet { UserDefaults.standard.set(language.rawValue, forKey: "speechLanguage") }
    }
    @Published var clean = UserDefaults.standard.object(forKey: "clean") as? Bool ?? true {
        didSet { UserDefaults.standard.set(clean, forKey: "clean") }
    }
    @Published var insertion = Insertion(rawValue: UserDefaults.standard.string(forKey: "doubleCommandMode") ?? "") ?? .live {
        didSet {
            UserDefaults.standard.set(insertion.rawValue, forKey: "doubleCommandMode")
            refreshAccess()
        }
    }
    @Published private(set) var access = AXIsProcessTrusted()
    @Published private(set) var commandReady = false
    @Published var diarize = UserDefaults.standard.object(forKey: "diarize") as? Bool ?? true {
        didSet { UserDefaults.standard.set(diarize, forKey: "diarize") }
    }
    @Published var absolute = false
    @Published var keepAudio = false
    @Published private(set) var recordingFolder: URL?
    @Published private(set) var recording = false
    @Published private(set) var clips = [MediaClip]()
    let replay = Replay()
    private var mediaURL: URL?

    func chooseFolder() {
        guard !busy else { return }
        let panel = NSOpenPanel()
        panel.title = "録音の保存先"
        panel.prompt = "選択"
        panel.message = "停止するたびに新しい WAV ファイルを保存します。"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = recordingFolder ?? FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first
        if panel.runModal() == .OK, let folder = panel.url {
            recordingFolder = folder
            keepAudio = true
        }
    }

    func play(_ line: Line, repeating: Bool = false) {
        guard !busy, let clip = clips.first(where: { $0.id == line.session }) else { return }
        replay.from(line, in: clip, repeating: repeating)
    }
    private(set) var book = SpeakerBook()
    @Published private(set) var speed = Performance()
    @Published private(set) var memory = Performance.memory()
    @Published var outputs: [Track] = [.system]
    @Published var applications = [PlaybackApp]()
    @Published var countdown = 0
    @Published private(set) var timedTest = false
    var tracks: [Track] { wantsInsertion || source == .mic ? [.mic] : outputs + (source == .meeting ? [.mic] : []) }
    var outputName: String {
        if outputs.isEmpty { return "再生元を選択" }
        if outputs == [.system] { return "すべてのアプリ" }
        return outputs.map(\.rawValue).joined(separator: "、")
    }
    func refreshApps() {
        do { applications = try PlaybackApp.discover() }
        catch { self.error = "再生元を取得できません。\(error.localizedDescription)" }
    }
    @Published private(set) var phase = Phase.idle
    private(set) var lines = [Line]()  // published via revision after each batch
    private(set) var sourceMarkers = Set<UUID>()
    private(set) var characterCount = 0
    private(set) var hasContent = false
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var progress: Double = 0
    let levels = InputLevels()
    @Published private(set) var backend = ""
    @Published private(set) var shortcutReady = false
    @Published var notice: String?
    @Published var error: String?
    @Published var unsaved = false
    @Published var showReset = false
    @Published var noSystemSignal = false
    @Published var revision = 0
    private let directory = Bundle.main.resourceURL!.appendingPathComponent("Models")
    private let inputs = Inputs()
    private let loader = DispatchQueue(label: "local.downecho.load", qos: .userInitiated)
    private var decoder: Decoder?
    // Loader owns a prepared pipeline until the main thread accepts it.
    // A cancelled start must not leave a GPU model in a queued UI closure.
    private var prepared: (ticket: UUID, run: Pipeline)?
    private var pipeline: Pipeline?
    private var timer: Timer?
    private var shortcut: Shortcut?
    private var target: DictationTarget?
    @Published private(set) var wantsInsertion = false
    private var startedAt = Date()
    private let command = CommandMonitor()
    private var statsTimer: Timer?
    private var lastInput = ""
    private let hud = DictationHUD()
    private let pasteQueue = PasteQueue()
    private var pendingPastes = 0
    private var processed = false
    private var insertionFailed = false
    private var diagnostic: String?
    private var activity: NSObjectProtocol?
    private var draftRows = DraftRows()
    private var marker = UUID()
    private var offset = 0.0
    private var firstNew = 0
    private var receivedSignal = false
    private var pendingNotice: DispatchWorkItem?
    private var requestedStop = false
    private var began: Double = 0
    private var wasFile = false

    var busy: Bool { phase != .idle }
    var canToggle: Bool { phase == .idle || phase == .armed || phase == .live || phase == .reading }
    var canReset: Bool { !busy && (!lines.isEmpty || elapsed > 0) }

    // Recompute source changes on text events, never on every meter tick.
    private func indexLines() {
        var last: Track?
        var run: UUID?
        sourceMarkers.removeAll(keepingCapacity: true)
        characterCount = 0
        for row in lines {
            if row.track != last || row.session != run { sourceMarkers.insert(row.id) }
            if !row.preview { characterCount += row.text.count }
            last = row.track
            run = row.session
        }
        hasContent = characterCount > 0
    }

    func launch() {
        guard shortcut == nil else { return }
        replay.issue = { [weak self] in self?.error = $0 }
        refreshMicrophones()
        deviceMonitor = MicrophoneMonitor { [weak self] in self?.refreshMicrophones() }
        let key = Shortcut { [weak self] in self?.toggle() }
        shortcutReady = key.register()
        shortcut = key
        refreshAccess()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.memory = Performance.memory()
            if self.access != AXIsProcessTrusted() { self.refreshAccess() }
        }
        warmUp()
    }

    private func warmUp() {
        guard !busy else { return }
        backend = ""
        loader.async { [self] in
            do {
                let engine = try load()
                let info = engine.backend
                DispatchQueue.main.async {
                    self.backend = info.hasPrefix("MTL") ? "Metal" : info
                }
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async {
                    self.backend = "—"; self.error = message
                }
            }
        }
    }

    // Access confined to loader. A single engine is retained across sessions.
    private func load() throws -> Decoder {
        if let decoder { return decoder }
        let result = try Decoder(directory: directory)
        decoder = result
        return result
    }

    // Called only after the quit and save prompts have accepted termination.
    func shutdown() {
        marker = UUID()
        statsTimer?.invalidate()
        timer?.invalidate()
        command.cancel()
        shortcut = nil
        inputs.stop()
        pipeline?.discard()
        pipeline = nil
        // A quick ⌘Q may coincide with startup or a cancelled preparation.
        // The loader never waits synchronously for the main queue.
        loader.sync {
            prepared = nil
            decoder?.close()
            decoder = nil
        }
    }

    private var canStart: Bool {
        !showReset && NSApp.modalWindow == nil && !NSApp.windows.contains { $0.attachedSheet != nil }
    }

    func toggle() {
        guard canToggle else { return }
        if busy { stop(); return }
        guard canStart else { return }
        guard source == .mic || !outputs.isEmpty else { error = "再生元を選択してください。"; return }
        begin(file: nil)
    }

    func refreshAccess() {
        access = AXIsProcessTrusted()
        if access && insertion != .off {
            commandReady = command.listen { [weak self] in self?.doubleCommand() }
        } else {
            command.cancel()
            commandReady = false
            if wantsInsertion && (phase == .live || phase == .starting) { stop() }
        }
    }

    // Dedicated dictation ignores the sidebar recording source. Other
    // sessions must never be stopped by pressing Command in an editor.
    private func doubleCommand() {
        guard insertion != .off else { return }
        if phase == .armed {
            timer?.invalidate()
            timer = nil
            testPaste()
        } else if wantsInsertion {
            if phase == .live || phase == .starting { stop() }
        } else if !busy && canStart {
            startDictation()
        } else if busy {
            hud.show("文字起こし中は音声入力できません", temporary: true)
        }
    }

    func armTest(timed: Bool) {
        guard phase == .idle, insertion != .off else { return }
        refreshAccess()
        guard commandReady else { enableInsertion(); return }
        timedTest = timed
        countdown = timed ? 5 : 30
        phase = .armed
        error = nil
        hud.show(timed ? "空の入力欄を選択　5秒後にテスト文を貼り付け"
                       : "入力テスト　空欄で ⌘ を2回（30秒以内）")
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.countdown -= 1
            if self.countdown <= 0 {
                if timed {
                    self.timer?.invalidate()
                    self.timer = nil
                    self.testPaste()
                } else { self.stop() }
            } else if timed {
                self.hud.show("空の入力欄を選択　あと \(self.countdown) 秒")
            }
        }
    }

    private func testPaste() {
        guard phase == .armed else { return }
        do {
            let field = try DictationTarget()
            phase = .finishing
            pasteQueue.enqueue(field, "音声入力テスト") { [weak self] issue in
                guard let self else { return }
                self.phase = .idle
                self.error = issue
                self.hud.show(issue ?? "\(field.name) の入力欄を確認してください", temporary: true)
            }
        } catch {
            failedToStart(error.localizedDescription)
            hud.show(error.localizedDescription, temporary: true)
        }
    }

    private func startDictation() {
        do {
            let field = try DictationTarget()
            target = field
            wantsInsertion = true
            hud.show("\(field.name)　マイクを準備中")
            begin(file: nil)
        } catch {
            failedToStart(error.localizedDescription)
            hud.show(error.localizedDescription, temporary: true)
        }
    }

    private func deliver(_ text: String) {
        guard !text.isEmpty, let target, !insertionFailed else { return }
        let payload = String(Transcript.join(lastInput, text).dropFirst(lastInput.count))
        lastInput = text
        pendingPastes += 1
        pasteQueue.enqueue(target, payload) { [weak self] issue in
            guard let self else { return }
            if let issue {
                self.pendingPastes = 0
                self.insertionFailed = true
                self.error = issue
                self.hud.show(issue, temporary: true)
                if self.phase == .live { self.stop() }
            } else {
                self.pendingPastes -= 1
            }
            if self.processed && self.pendingPastes == 0 { self.finish() }
        }
    }

    func openFile() {
        guard !busy else { return }
        let panel = NSOpenPanel()
        panel.title = "音声と字幕を開く"
        panel.allowedContentTypes = [.wav, .aiff, .mp3, .mpeg4Audio, .audio, UTType(filenameExtension: "srt") ?? .plainText]
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { _ = openFiles(panel.urls) }
    }

    // Audio alone, a matching pair, or an SRT with a user-selected audio file.
    @discardableResult
    func openFiles(_ urls: [URL]) -> Bool {
        guard !busy, canStart, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
        let subtitles = urls.filter { $0.pathExtension.lowercased() == "srt" }
        let audio = urls.filter { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .audio) == true }
        guard audio.count <= 1, subtitles.count <= 1, subtitles.count + audio.count == urls.count else {
            error = "音声ファイルと字幕（.srt）はそれぞれ1つまで選べます。"
            return false
        }
        if let sub = subtitles.first {
            if let file = audio.first { return restore(audio: file, srt: sub) }
            let matches = ["wav","m4a","mp3","aiff","aif","caf","flac","aac"].map {
                sub.deletingPathExtension().appendingPathExtension($0)
            }.filter { FileManager.default.fileExists(atPath: $0.path) }
            if matches.count == 1 { return restore(audio: matches[0], srt: sub) }
            let panel = NSOpenPanel()
            panel.title = "「\(sub.lastPathComponent)」に合わせる音声"
            panel.directoryURL = sub.deletingLastPathComponent()
            panel.allowedContentTypes = [.audio]
            guard panel.runModal() == .OK, let file = panel.url else { return false }
            return restore(audio: file, srt: sub)
        }
        guard let file = audio.first else { return false }
        let sub = file.deletingPathExtension().appendingPathExtension("srt")
        if FileManager.default.fileExists(atPath: sub.path) {
            let alert = NSAlert()
            alert.messageText = "保存した字幕を使いますか？"
            alert.informativeText = sub.lastPathComponent
            alert.addButton(withTitle: "字幕を使う")
            alert.addButton(withTitle: "再認識")
            alert.addButton(withTitle: "キャンセル").keyEquivalent = "\u{1b}"
            switch alert.runModal() {
            case .alertFirstButtonReturn: return restore(audio: file, srt: sub)
            case .alertSecondButtonReturn: break
            default: return false
            }
        }
        begin(file: file)
        return true
    }

    private func restore(audio: URL, srt: URL) -> Bool {
        do {
            let file = try AVAudioFile(forReading: audio)
            let duration = Double(file.length) / file.processingFormat.sampleRate
            let origin = max(elapsed, lines.last?.end ?? 0)
            let session = UUID()
            let subtitles = try Subtitles.read(srt, duration: duration, session: session, origin: origin)
            let clip = MediaClip(id: session, url: audio, origin: origin, rows: subtitles.rows)
            // All validation precedes any document mutation. Keep earlier
            // unsaved work and append this media with its own relative cues.
            error = nil
            replay.select(clip)
            if replay.duration <= 0 { return false }
            var labels = book
            for row in subtitles.rows { labels.register(row) }
            for (id, name) in subtitles.names { labels.rename(id, to: name) }
            book = labels
            clips.append(clip)
            lines.append(contentsOf: subtitles.rows)
            elapsed = origin + duration
            speed = Performance()
            indexLines()
            revision += 1
            flash("字幕を読み込みました")
            return true
        } catch {
            self.error = "字幕を開けません。\(error.localizedDescription)"
            return false
        }
    }

    private func begin(file: URL?) {
        replay.pause()
        mediaURL = file
        recording = file == nil && !wantsInsertion && keepAudio && recordingFolder != nil
        phase = .starting
        error = nil
        notice = nil
        receivedSignal = false
        noSystemSignal = false
        requestedStop = false
        pendingPastes = 0
        processed = false
        insertionFailed = false
        diagnostic = nil
        progress = 0
        lastInput = ""
        speed = Performance()
        wasFile = file != nil
        firstNew = lines.count
        offset = max(elapsed, lines.map(\.end).max() ?? 0)
        marker = UUID()
        let ticket = marker
        if file == nil && tracks.contains(.mic) {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self, self.marker == ticket else { return }
                    if granted { self.prepare(file: nil) }
                    else { self.failedToStart("システム設定の「プライバシーとセキュリティ」→「マイク」で DownEcho を許可してください。") }
                }
            }
        } else { prepare(file: file) }
    }

    private func failedToStart(_ message: String) {
        if wantsInsertion { hud.show(message, temporary: true) }
        marker = UUID()
        recording = false
        mediaURL = nil
        target = nil
        pipeline?.discard()
        pipeline = nil
        wantsInsertion = false
        phase = .idle
        error = message
    }

    private func prepare(file: URL?) {
        let tracks: [Track] = file == nil ? self.tracks : [.file]
        let tag = diarize, lang = language
        let ticket = marker, cleanMode = clean
        let folder = recording ? recordingFolder : nil
        loader.async { [self] in
            do {
                let engine = try load()
                let run = try Pipeline(directory: directory, decoder: engine, clean: cleanMode, tracks: tracks,
                                       diarize: tag, language: lang, recordingFolder: folder) {
                    [weak self] event in
                    guard let self, self.marker == ticket else { return }
                    self.handle(event)
                }
                prepared = (ticket, run)
                DispatchQueue.main.async {
                    let ready: Pipeline? = self.loader.sync {
                        guard self.prepared?.ticket == ticket else { return nil }
                        defer { self.prepared = nil }
                        return self.prepared?.run
                    }
                    if self.marker == ticket, let ready { self.run(ready, file: file) }
                }
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async {
                    if self.marker == ticket { self.failedToStart(message) }
                }
            }
        }
    }

    private func run(_ run: Pipeline, file: URL?) {
        pipeline = run
        startedAt = Date()
        if let file {
            phase = .reading
            run.read(file)
        } else {
            began = ProcessInfo.processInfo.systemUptime
            if let target {
                do { try target.validate() }
                catch { failedToStart(error.localizedDescription); return }
            }
            run.startClock()
            do {
                try inputs.start(tracks, microphone: microphone, sink: { [weak run] track, buffer, time in
                    run?.receive(track, buffer: buffer, uptime: time)
                }, interrupted: { [weak self] in
                    guard let self, self.phase == .live else { return }
                    self.error = "入力デバイスが変更されたため停止しました。もう一度開始してください。"
                    self.stop()
                })
            } catch {
                failedToStart(error.localizedDescription)
                return
            }
            phase = .live
            if let target { hud.listening(in: target.name) }
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                self?.tick()
            }
        }
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated], reason: "音声の文字起こし")
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        pipeline?.checkForPause(at: now)
        let duration = now - began
        let seconds = offset + duration
        if Int(seconds) != Int(elapsed) || requestedStop { elapsed = seconds }
        let missing = duration > 9 && !receivedSignal && tracks.contains(where: \.isPlayback)
        if noSystemSignal != missing { noSystemSignal = missing }
    }

    func windowClosed() {
        replay.pause()
        if wantsInsertion || phase == .armed { return }
        if phase == .starting && !wasFile {
            recording = false
            hud.hide()
            marker = UUID()
            target = nil
            wantsInsertion = false
            phase = .idle
        } else if phase == .live {
            wantsInsertion = false
            hud.hide()
            stop()
        }
    }

    func stop() {
        if phase == .starting && wantsInsertion {
            marker = UUID()
            target = nil
            wantsInsertion = false
            phase = .idle
            hud.hide()
            return
        }
        if phase == .armed {
            timer?.invalidate()
            timer = nil
            phase = .idle
            hud.hide()
            return
        }
        guard phase == .live || phase == .reading else { return }
        requestedStop = true
        if phase == .live { tick() }
        phase = .finishing
        if wantsInsertion && !insertionFailed { hud.show("処理中…") }
        timer?.invalidate()
        timer = nil
        inputs.stop()
        pipeline?.stop()
        levels.speaking.removeAll()
        levels.meters.removeAll()
    }

    private func handle(_ event: Event) {
        switch event {
        case let .level(track, volume, voice):
            guard phase == .live else { return }
            levels.update(track, volume: volume, voice: voice)
            if track.isPlayback && volume > 0.01 {
                receivedSignal = true
                if noSystemSignal { noSystemSignal = false }
            }
        case let .performance(sample):
            speed.add(sample)
            memory = Performance.memory()
        case let .lines(rows):
            let update = rows.map { row in
                Line(id: row.id, track: row.track, start: row.start + offset, end: row.end + offset,
                     text: row.text, preview: row.preview, speakers: row.speakers,
                     session: marker, wallTime: startedAt.addingTimeInterval(row.start), incomplete: row.incomplete,
                     reference: row.reference)
            }
            let resolved = draftRows.replace(update, in: &lines)
            for line in resolved {
                book.register(line)
                if !line.preview && !line.text.isEmpty {
                    if !unsaved { unsaved = true }
                    if wantsInsertion && insertion == .live { deliver(line.text) }
                }
            }
            if resolved.first?.preview == true, let target, wantsInsertion, phase == .live {
                hud.listening(in: target.name, preview: String(resolved.map(\.text).joined().suffix(22)))
            }
            indexLines()
            revision += 1
        case let .progress(fraction, seconds):
            progress = fraction
            elapsed = offset + seconds
        case let .failure(message):
            error = message
            stop()
        case let .recorded(url):
            mediaURL = url
        case let .recordingIssue(message):
            recording = false
            error = message
        case let .incomplete(track, position):
            let time = Transcript.clock(offset + position)
            let message = "\(track.rawValue) \(time) の一部を認識できませんでした。"
            if diagnostic == nil { diagnostic = message }
            flash(message)
        case let .warning(message):
            diagnostic = message
        case .done:
            if wantsInsertion && insertion == .stop && error == nil {
                deliver(lines.dropFirst(firstNew).filter { !$0.preview }.map(\.text).reduce("", Transcript.join))
            }
            processed = true
            if pendingPastes == 0 { finish() }
        }
    }

    private func finish() {
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        pipeline = nil
        draftRows = DraftRows()
        lines.removeAll { $0.preview }
        revision += 1
        indexLines()
        if let url = mediaURL, !wasFile || (progress > 0 && !requestedStop) {
            let clip = MediaClip(id: marker, url: url, origin: offset, rows: lines)
            clips.append(clip)
            replay.select(clip)
            if recording { elapsed = max(elapsed, offset + replay.duration) }
        }
        recording = false
        mediaURL = nil
        let latest = lines.dropFirst(firstNew).map(\.text).joined()
        if error == nil { error = diagnostic }
        if error == nil {
            if wasFile && requestedStop { flash("読み込みを中断") }
            else if latest.isEmpty {
                if noSystemSignal { error = "Mac の音声を検出できません。再生状態とシステムオーディオ録音の許可を確認してください。" }
                else { flash("発話なし") }
            }
        }
        if wantsInsertion {
            if let error { hud.show(error, temporary: true) }
            else if latest.isEmpty { hud.show("発話なし", temporary: true) }
            else { hud.hide() }
        }
        target = nil
        wantsInsertion = false
        noSystemSignal = false
        phase = .idle
    }

    func flash(_ text: String) {
        notice = text
        pendingNotice?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.notice = nil }
        pendingNotice = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: item)
    }

    func replace(_ row: Line, with text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, let index = lines.firstIndex(where: { $0.id == row.id }), !trimmed.isEmpty else { return }
        lines[index].text = trimmed
        lines[index].incomplete = false
        lines[index].reference = nil
        indexLines()
        revision += 1
        unsaved = true
    }

    func rename(_ id: SpeakerID, to text: String) {
        guard book.name(id) != text else { return }
        book.rename(id, to: text)
        revision += 1
        unsaved = true
    }

    func copy(_ text: String? = nil) {
        let body = text ?? Transcript.render(lines, book: book)
        guard !body.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(body, forType: .string)
        flash("コピーしました")
    }

    func save(subtitle: Bool = false, clip: MediaClip? = nil) {
        let panel = NSSavePanel()
        let suffix = subtitle ? "srt" : "txt"
        if let type = UTType(filenameExtension: suffix) { panel.allowedContentTypes = [type] }
        panel.isExtensionHidden = false
        let only = clips.count == 1 && lines.allSatisfy { $0.session == clips.first?.id }
        let paired = clip ?? (subtitle && only ? clips.first : nil)
        if let paired { panel.directoryURL = paired.url.deletingLastPathComponent() }
        panel.nameFieldStringValue = paired?.url.deletingPathExtension().lastPathComponent ?? "DownEcho-\(Date().formatted(.iso8601.year().month().day()))"
        if panel.runModal() == .OK, let chosen = panel.url {
            let url = Transcript.destination(chosen, suffix: suffix)
            // The panel only approved replacement of its own exact URL.
            if url != chosen && FileManager.default.fileExists(atPath: url.path) {
                let alert = NSAlert()
                alert.messageText = "「\(url.lastPathComponent)」はすでにあります。置き換えますか？"
                alert.informativeText = url.deletingLastPathComponent().path
                alert.addButton(withTitle: "キャンセル")
                alert.addButton(withTitle: "置き換える")
                guard alert.runModal() == .alertSecondButtonReturn else { return }
            }
            do {
                let rows = clip.map { media in
                    lines.filter { $0.session == media.id }
                } ?? lines
                try Transcript.render(rows, subtitle: subtitle, annotated: !subtitle, book: book, absolute: absolute,
                                      origin: clip?.origin ?? 0)
                    .write(to: url, atomically: true, encoding: .utf8)
                if !busy && (clip == nil || only) { unsaved = false }
                flash("保存しました")
            } catch { self.error = error.localizedDescription }
        }
    }

    func reset() {
        guard !busy else { return }
        replay.clear()
        clips = []
        keepAudio = false
        lines = []
        indexLines()
        book = SpeakerBook()
        speed = Performance()
        elapsed = 0
        error = nil
        notice = nil
        unsaved = false
    }

    func enableInsertion() {
        refreshAccess()
        if !AXIsProcessTrusted() {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }
    }
}
