import AppKit
import AVFoundation
import ApplicationServices
import UniformTypeIdentifiers

enum Phase {
    case idle, starting, live, reading, finishing
    var title: String {
        switch self {
        case .idle: return L("待機中")
        case .starting: return L("準備中")
        case .live: return L("文字起こし中")
        case .reading: return L("読み込み中")
        case .finishing: return L("処理中")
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

// Only the transport subscribes to clocks and statistics.
final class SessionStatistics: ObservableObject {
    @Published var elapsed = 0.0
    @Published var progress = 0.0
    @Published var translationMemory: UInt64 = 0
    @Published var speed = Performance()
    @Published private(set) var memory = Performance.memory()

    func sampleMemory() {
        guard let value = Performance.memory() else { return }
        if let prior = memory, prior.footprint >> 20 == value.footprint >> 20,
           prior.resident >> 20 == value.resident >> 20 { return }
        memory = value
    }
}

final class Studio: ObservableObject {
    @Published var interfaceLanguage = AppLanguage.preference {
        didSet {
            interfaceLanguage.apply()
            UserDefaults.standard.set(interfaceLanguage.rawValue, forKey: "interfaceLanguage")
            changes.record(from: nil)
        }
    }
    @Published private(set) var input = InputSelection(
        microphone: UserDefaults.standard.string(forKey: "microphoneUID") ?? "")
    var source: Source { input.source }
    var microphone: String { input.microphone }
    var outputs: [Track] { input.outputs }
    @Published var statusVisibility = StatusVisibility.preference {
        didSet { UserDefaults.standard.set(statusVisibility.rawValue, forKey: "statusVisibility") }
    }
    @Published private(set) var microphones = [Microphone]()
    private var deviceMonitor: MicrophoneMonitor?
    func refreshMicrophones() {
        if let found = try? Microphone.discover(), found != microphones { microphones = found }
    }
    @Published private(set) var asr = ASRModel(rawValue: UserDefaults.standard.string(forKey: "asrModel") ?? "") ?? .cohere
    @Published private(set) var loadingASR: ASRModel?
    var switchingASR: Bool { loadingASR != nil }
    @Published private(set) var modelError: String?
    var loadingMessage: String? {
        if haasSetup != nil { return L("設定で Haas の準備を完了してください") }
        return loadingASR.map { L("%@ を読み込み中…", $0.title) }
    }
    weak var settingsAnchor: NSView?
    @Published var haasSetup: HaasSetupRequest?
    var recognitionLanguage: SpeechLanguage { asr.language(language) }
    @Published var language = SpeechLanguage(rawValue: UserDefaults.standard.string(forKey: "speechLanguage") ?? "") ?? .auto {
        didSet {
            UserDefaults.standard.set(language.rawValue, forKey: "speechLanguage")
            updateRecognition()
        }
    }
    @Published var micOptions = MicrophoneOptions(
        echo: UserDefaults.standard.object(forKey: "micEcho") as? Bool ?? true,
        noise: UserDefaults.standard.bool(forKey: "micNoise")
    ) {
        didSet {
            UserDefaults.standard.set(micOptions.echo, forKey: "micEcho")
            UserDefaults.standard.set(micOptions.noise, forKey: "micNoise")
            pipeline?.updateMicrophone(micOptions)
        }
    }
    @Published var clean = UserDefaults.standard.bool(forKey: "clean") {
        didSet {
            UserDefaults.standard.set(clean, forKey: "clean")
            updateRecognition()
        }
    }
    @Published var insertion = Insertion(rawValue: UserDefaults.standard.string(forKey: "doubleCommandMode") ?? "") ?? .live {
        didSet {
            UserDefaults.standard.set(insertion.rawValue, forKey: "doubleCommandMode")
            refreshAccess()
        }
    }
    @Published private(set) var access = AXIsProcessTrusted()
    @Published private(set) var commandReady = false
    @Published var diarize = true {
        didSet { updateRecognition() }
    }
    @Published var sideBySide = UserDefaults.standard.bool(forKey: "sideBySideTranslation") {
        didSet { UserDefaults.standard.set(sideBySide, forKey: "sideBySideTranslation") }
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
        panel.title = L("録音の保存先")
        panel.prompt = L("選択")
        panel.message = L("録音を開始すると、新しい WAV ファイルに書き込みます。")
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

    func play(_ line: Line, repeating: Bool = false, through end: Double? = nil) {
        guard !busy, let clip = clips.first(where: { $0.id == line.session }) else { return }
        replay.from(line, in: clip, repeating: repeating, through: end)
    }
    private(set) var book = SpeakerBook()
    let statistics = SessionStatistics()
    @Published var applications = [PlaybackApp]()
    var tracks: [Track] { wantsInsertion ? [.mic] : input.tracks }
    var outputName: String {
        if outputs.isEmpty { return L("再生元を選択") }
        if outputs == [.system] { return L("すべてのアプリ") }
        return outputs.map(\.rawValue).joined(separator: L("、"))
    }
    private var discovery: UUID?
    func refreshApps() {
        let ticket = UUID()
        discovery = ticket
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try PlaybackApp.discover() }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.discovery == ticket, self.canChangeInput else { return }
                switch result {
                case let .success(apps): self.applications = apps
                case let .failure(error): self.error = L("再生元を取得できません。%@", error.localizedDescription)
                }
            }
        }
    }
    var whenIdle: (() -> Void)?
    @Published private(set) var phase = Phase.idle {
        didSet { resumeWhenIdle() }
    }

    private func resumeWhenIdle() {
        guard phase == .idle, !switchingASR, let action = whenIdle else { return }
        whenIdle = nil
        DispatchQueue.main.async { action() }
    }
    private(set) var lines = [Line]()  // published via changes after each batch
    lazy var translation = Translation(studio: self)
    private var index = TranscriptIndex()
    var sourceMarkers: Set<UUID> { index.markers }
    var characterCount: Int { index.characters }
    var hasContent: Bool { characterCount > 0 }
    let levels = InputLevels()
    @Published private(set) var backend = ""
    @Published private(set) var shortcutReady = false
    @Published var notice: String?
    @Published var error: String?
    struct Review: Identifiable {
        let row: Line
        let text: String
        var id: UUID { row.id }
    }
    @Published private(set) var reviews = [Review]()
    @Published var inspecting: Review?
    @Published var showReviews = false
    @Published private var document = TranscriptDocument()
    var documentID: UUID { document.id }
    var unsaved: Bool { !document.unsavedSessions.isEmpty }
    // Re-evaluated only on structural changes, not on every menu redraw.
    private(set) var singleClip = false
    let history = HistoryStore()
    var historyEntry: HistoryEntry? { document.entry }
    @Published private(set) var historyRevision = 0
    var canSaveHistory: Bool { !busy && (hasContent || !clips.isEmpty) }
    var canContinue: Bool { hasContent || !clips.isEmpty }
    var startLabel: String {
        if canContinue { return keepAudio ? L("続きから録音") : L("続きから開始") }
        return keepAudio ? L("録音開始") : L("開始")
    }
    @Published var noSystemSignal = false
    @Published private(set) var changes = TranscriptChanges()
    let models = ModelStore(resources: Bundle.main.resourceURL!, support: .applicationSupportDirectory)
    @Published var modelsReady = false
    private var directory: URL { models.directory }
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
    private var dictation = DictationBuffer()
    @Published private(set) var recentDictation = ""
    func forgetDictation() { recentDictation = "" }
    private let hud = DictationHUD()
    private let pasteQueue = PasteQueue()
    private var workspaceObservers = [NSObjectProtocol]()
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
    @Published private(set) var requestingMicrophone = false
    private var playbackBegan = 0.0
    var canChangeInput: Bool {
        phase == .idle || (phase == .live && !wantsInsertion && !requestingMicrophone)
    }

    func changeInput(_ edit: (inout InputSelection) -> Void) {
        guard canChangeInput else { return }
        var next = input
        edit(&next)
        guard next.valid, next != input else { return }
        if phase == .live && next.tracks.contains(.mic) && !tracks.contains(.mic) &&
            AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            let ticket = marker, selection = next
            requestingMicrophone = true
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self, self.marker == ticket, self.phase == .live else { return }
                    self.requestingMicrophone = false
                    if granted { self.applyInput(selection) }
                    else { self.error = L("システム設定の「プライバシーとセキュリティ」→「マイク」で DownEcho を許可してください。") }
                }
            }
        } else { applyInput(next) }
    }

    private func applyInput(_ next: InputSelection) {
        if phase == .live && !input.hasSameRoute(as: next) {
            guard let pipeline else { return }
            do { try connect(next.tracks, microphone: next.microphone, run: pipeline, initial: false) }
            catch {
                self.error = L("入力を切り替えられません。前の入力を継続します。%@", error.localizedDescription)
                return
            }
            if tracks.filter(\.isPlayback) != next.tracks.filter(\.isPlayback) {
                noSystemSignal = false
                receivedSignal = false
                playbackBegan = ProcessInfo.processInfo.systemUptime
            }
            for track in tracks where !next.tracks.contains(track) {
                levels.speaking.remove(track)
                levels.meters[track] = nil
            }
        }
        if next.microphone != input.microphone {
            UserDefaults.standard.set(next.microphone, forKey: "microphoneUID")
        }
        input = next
    }

    private func connect(_ tracks: [Track], microphone: String, run: Pipeline, initial: Bool) throws {
        try inputs.replace(tracks, microphone: microphone, sink: { [weak run] track, buffer, time in
            run?.receive(track, buffer: buffer, uptime: time)
        }, interrupted: { [weak self] in
            guard let self, self.phase == .live else { return }
            self.error = L("入力デバイスが変更されたため停止しました。もう一度開始してください。")
            self.hud.show(L("入力デバイスの変更で文字起こしを停止しました"), temporary: true)
            self.stop()
        }, prepare: { removed, added in
            if initial { return {} }
            return try run.prepareSwitch(removing: removed, adding: added)
        })
    }

    var canAdjustRecognition: Bool { phase == .idle || phase == .live || phase == .reading }
    var canAdjustSpeakers: Bool { phase == .idle || phase == .live }

    private func updateRecognition() {
        guard phase == .live || phase == .reading else { return }
        pipeline?.updateRecognition(RecognitionOptions(clean: clean, diarize: diarize, language: recognitionLanguage))
    }

    var readyForASR: Bool { modelsReady && !switchingASR && haasSetup == nil }
    var canToggle: Bool { readyForASR && (phase == .idle || phase == .live || phase == .reading) }
    var canReset: Bool { !busy && (!clips.isEmpty || !lines.isEmpty || statistics.elapsed > 0) }

    private func indexLines(from first: Int = 0) {
        index.rebuild(lines)
        singleClip = clips.count == 1 && lines.allSatisfy { $0.session == clips.first?.id }
        changes.record(from: first)
    }

    func launch() {
        guard shortcut == nil else { return }
        replay.issue = { [weak self] in self?.error = $0 }
        refreshMicrophones()
        deviceMonitor = MicrophoneMonitor { [weak self] in self?.refreshMicrophones() }
        let key = Shortcut { [weak self] in
            guard let self, self.phase == .idle || self.phase == .live else { return }
            self.toggle()
        }
        shortcutReady = key.register()
        shortcut = key
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers = [NSWorkspace.didActivateApplicationNotification,
                              NSWorkspace.sessionDidResignActiveNotification,
                              NSWorkspace.willSleepNotification,
                              NSWorkspace.screensDidSleepNotification].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self, self.wantsInsertion, let target = self.target else { return }
                if name == NSWorkspace.didActivateApplicationNotification {
                    let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                    if app?.processIdentifier == target.pid { return }
                }
                self.interruptDictation()
            }
        }
        refreshAccess()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.busy || NSApp.windows.contains(where: { $0.canBecomeMain && $0.isVisible && !$0.isMiniaturized }) {
                self.statistics.sampleMemory()
            }
            if self.access != AXIsProcessTrusted() || (self.access && self.insertion != .off && !self.commandReady) {
                self.refreshAccess()
            }
        }
        selectASR(asr, startup: true)
    }

    // Keep the previous choice until verification and the first Core ML load
    // succeed. Never start a capture using the previous model's language.
    func selectASR(_ choice: ASRModel, startup: Bool = false) {
        guard !busy, readyForASR, startup || asr != choice else { return }
        modelError = nil
        loadingASR = choice
        if !startup { error = nil }
        loader.async { [self] in
            do {
                let info = try load(choice).backend
                DispatchQueue.main.async {
                    self.asr = choice
                    UserDefaults.standard.set(choice.rawValue, forKey: "asrModel")
                    self.backend = info.hasPrefix("MTL") ? "Metal" : info
                    self.loadingASR = nil
                    self.resumeWhenIdle()
                }
            } catch {
                let missing = error as? HaasModels.Incomplete
                let message = error.localizedDescription
                DispatchQueue.main.async {
                    self.loadingASR = nil
                    if startup && choice == .haas {
                        self.selectASR(.cohere)
                        self.error = L("Haas を読み込めないため Cohere 2 に戻しました。%@", message)
                    } else if let missing, self.whenIdle == nil {
                        // Settings may have closed while the loader checked the files.
                        if let window = self.settingsAnchor?.window, window.isVisible, window.attachedSheet == nil {
                            self.haasSetup = HaasSetupRequest(files: missing.files)
                        }
                    } else {
                        self.error = message
                        if startup { self.backend = "—" }
                        else { self.modelError = message }
                    }
                    self.resumeWhenIdle()
                }
            }
        }
    }

    // Access confined to loader. A single engine is retained across sessions.
    private func load(_ model: ASRModel) throws -> Decoder {
        if let decoder, decoder.model == model { return decoder }
        let result = try Decoder(directory: directory, model: model)
        decoder?.close()
        decoder = result
        return result
    }

    // Called only after the quit and save prompts have accepted termination.
    func shutdown() {
        endTranscriptionActivity()
        translation.disable()
        marker = UUID()
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers.removeAll()
        pasteQueue.shutdown()
        dictation = DictationBuffer()
        forgetDictation()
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
        readyForASR && NSApp.modalWindow == nil && !NSApp.windows.contains { $0.attachedSheet != nil }
    }

    func toggle() {
        if let loadingMessage { hud.show(loadingMessage, temporary: true); return }
        guard canToggle else { return }
        if busy { stop(); return }
        guard canStart else { return }
        guard source == .mic || !outputs.isEmpty else { error = L("再生元を選択してください。"); return }
        begin(file: nil)
    }

    func refreshAccess() {
        let trusted = AXIsProcessTrusted()
        if access != trusted { access = trusted }
        if trusted && insertion != .off {
            let ready = command.listen { [weak self] in self?.doubleCommand() }
            if commandReady != ready { commandReady = ready }
        } else {
            command.cancel()
            if commandReady { commandReady = false }
            if wantsInsertion { interruptDictation() }
        }
    }

    // Dedicated dictation ignores the sidebar recording source. Other
    // sessions must never be stopped by pressing Command in an editor.
    private func doubleCommand() {
        guard insertion != .off else { return }
        if let loadingMessage { hud.show(loadingMessage, temporary: true); return }
        if wantsInsertion {
            if phase == .live || phase == .starting { stop() }
        } else if !busy && canStart {
            startDictation()
        } else if busy {
            hud.show(L("文字起こし中は音声入力できません"), temporary: true)
        }
    }

    private func startDictation() {
        do {
            let field = try DictationTarget()
            target = field
            wantsInsertion = true
            hud.show(L("%@　マイクを準備中", field.name))
            begin(file: nil)
        } catch {
            failedToStart(error.localizedDescription)
            hud.show(error.localizedDescription, temporary: true)
        }
    }

    // Invalidate the destination before stopping. Last words may still be
    // arriving from the inference queue, even after a deliberate stop.
    private func interruptDictation() {
        guard wantsInsertion, !insertionFailed else { return }
        insertionFailed = true
        pasteQueue.cancel()
        pendingPastes = 0
        target = nil
        error = L("入力先を確認できないため音声入力を停止しました。")
        hud.hide()
        if processed { finish() }
        else if phase == .starting {
            stop()
            if let error { hud.show(error, temporary: true) }
        } else if phase == .live { stop() }
    }

    private func deliver(_ text: String) {
        guard !text.isEmpty, let target, !insertionFailed else { return }
        pendingPastes += 1
        pasteQueue.enqueue(target, text) { [weak self] issue in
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
        guard readyForASR, !busy else { return }
        let panel = NSOpenPanel()
        panel.title = L("音声と字幕を開く")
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
            error = L("音声ファイルと字幕（.srt）はそれぞれ1つまで選べます。")
            return false
        }
        if let sub = subtitles.first {
            if let file = audio.first { return importMedia(audio: file, srt: sub) }
            let matches = ["wav","m4a","mp3","aiff","aif","caf","flac","aac"].map {
                sub.deletingPathExtension().appendingPathExtension($0)
            }.filter { FileManager.default.fileExists(atPath: $0.path) }
            if matches.count == 1 { return importMedia(audio: matches[0], srt: sub) }
            let choice = NSAlert()
            choice.messageText = L("「%@」に合わせる音声", sub.lastPathComponent)
            choice.addButton(withTitle: L("音声を選択…"))
            choice.addButton(withTitle: L("字幕のみ開く"))
            choice.addButton(withTitle: L("キャンセル")).keyEquivalent = "\u{1b}"
            switch choice.runModal() {
            case .alertFirstButtonReturn: break
            case .alertSecondButtonReturn: return importMedia(audio: nil, srt: sub)
            default: return false
            }
            let panel = NSOpenPanel()
            panel.title = L("「%@」に合わせる音声", sub.lastPathComponent)
            panel.directoryURL = sub.deletingLastPathComponent()
            panel.allowedContentTypes = [.audio]
            guard panel.runModal() == .OK, let file = panel.url else { return false }
            return importMedia(audio: file, srt: sub)
        }
        guard let file = audio.first else { return false }
        let sub = file.deletingPathExtension().appendingPathExtension("srt")
        if FileManager.default.fileExists(atPath: sub.path) {
            let alert = NSAlert()
            alert.messageText = L("保存した字幕を使いますか？")
            alert.informativeText = sub.lastPathComponent
            alert.addButton(withTitle: L("字幕を使う"))
            alert.addButton(withTitle: L("再認識"))
            alert.addButton(withTitle: L("キャンセル")).keyEquivalent = "\u{1b}"
            switch alert.runModal() {
            case .alertFirstButtonReturn: return importMedia(audio: file, srt: sub)
            case .alertSecondButtonReturn: break
            default: return false
            }
        }
        return importMedia(audio: file, srt: nil)
    }

    private func importMedia(audio: URL?, srt: URL?) -> Bool {
        var replacing = false
        if canContinue {
            let prompt = NSAlert()
            prompt.messageText = L("ファイルをどこに開きますか？")
            prompt.addButton(withTitle: L("新規書類で開く"))
            prompt.addButton(withTitle: L("現在の末尾に追加"))
            prompt.addButton(withTitle: L("キャンセル")).keyEquivalent = "\u{1b}"
            switch prompt.runModal() {
            case .alertFirstButtonReturn:
                guard mayLeaveDocument() else { return false }
                replacing = true
            case .alertSecondButtonReturn: break
            default: return false
            }
        }
        if let audio, srt == nil && !replacing {
            begin(file: audio)
            return true
        }
        return prepareImport(audio: audio, srt: srt, replacing: replacing)
    }

    private func prepareImport(audio: URL?, srt: URL?, replacing: Bool) -> Bool {
        replay.pause()
        phase = .starting
        wasFile = true
        let session = UUID()
        marker = session
        let origin = replacing ? 0 : continuationTime
        let originalBook = replacing ? SpeakerBook() : book
        loader.async { [weak self] in
            do {
                let duration = try audio.map(MediaClip.checkedDuration)
                guard let srt else {
                    guard let audio else { throw Problem(L("音声のあるファイルを開いてください。")) }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.marker == session else { return }
                        self.reset()
                        self.begin(file: audio)
                    }
                    return
                }
                let subtitles = try Subtitles.read(srt, duration: duration ?? 1e10,
                                                   session: session, origin: origin)
                let clip = audio.map { MediaClip(id: session, url: $0, origin: origin, rows: subtitles.rows) }
                var labels = originalBook
                for row in subtitles.rows { labels.register(row) }
                for (id, name) in subtitles.names { labels.rename(id, to: name) }
                let updatedBook = labels
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.marker == session else { return }
                    self.phase = .idle
                    // Commit only after both the subtitles and the player are ready.
                    if let clip, !self.replay.select(clip) { return }
                    if replacing { self.reset(keepingPlayback: clip != nil) }
                    self.error = nil
                    let appending = self.canContinue
                    if let clip { self.clips.append(clip) }
                    if appending { self.document.unsavedSessions.insert(session) }
                    self.book = updatedBook
                    self.lines.append(contentsOf: subtitles.rows)
                    self.translation.sync(from: self.lines.count - subtitles.rows.count, backfill: true)
                    self.statistics.elapsed = max(origin + (duration ?? 0), subtitles.rows.map(\.end).max() ?? origin)
                    self.statistics.speed = Performance()
                    self.indexLines(from: self.lines.count - subtitles.rows.count)
                    self.flash(L("字幕を読み込みました"))
                }
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.marker == session else { return }
                    self.phase = .idle
                    self.error = srt == nil ? L("音声ファイルを読み込めません。%@", message) : L("字幕を開けません。%@", message)
                }
            }
        }
        return true
    }

    // Retain trailing silence and the longest of any overlapping cues. Time
    // spent away from the document is not part of the media timeline.
    private var continuationTime: Double { HistoryDocument.timelineEnd(statistics.elapsed, lines) }

    func recordMore() {
        guard canContinue, !busy, canStart else { return }
        if recordingFolder == nil { chooseFolder() }
        guard recordingFolder != nil else { return }
        keepAudio = true
        toggle()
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
        showReviews = false
        statistics.progress = 0
        dictation = DictationBuffer()
        statistics.speed = Performance()
        wasFile = file != nil
        firstNew = lines.count
        offset = continuationTime
        marker = UUID()
        let ticket = marker
        if file == nil && tracks.contains(.mic) {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self, self.marker == ticket else { return }
                    if granted { self.prepare(file: nil) }
                    else { self.failedToStart(L("システム設定の「プライバシーとセキュリティ」→「マイク」で DownEcho を許可してください。")) }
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
        let tag = diarize, lang = recognitionLanguage, model = asr
        let ticket = marker, cleanMode = clean, microphoneOptions = micOptions
        let folder = recording ? recordingFolder : nil
        loader.async { [self] in
            do {
                let engine = try load(model)
                let run = try Pipeline(directory: directory, decoder: engine, clean: cleanMode, tracks: tracks,
                                       diarize: tag, language: lang, recordingFolder: folder, microphoneOptions: microphoneOptions) {
                    [weak self] event in
                    guard let self, self.marker == ticket else { return }
                    self.handle(event)
                }
                prepared = (ticket, run)
                DispatchQueue.main.async {
                    // A cancelled start can be followed immediately by a long
                    // Core ML load. Never wait for that load from the UI thread.
                    guard self.marker == ticket else {
                        self.loader.async {
                            if self.prepared?.ticket == ticket { self.prepared = nil }
                        }
                        return
                    }
                    let ready: Pipeline? = self.loader.sync {
                        guard self.prepared?.ticket == ticket else { return nil }
                        defer { self.prepared = nil }
                        return self.prepared?.run
                    }
                    if let ready { self.run(ready, file: file) }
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
                try connect(tracks, microphone: microphone, run: run, initial: true)
                playbackBegan = began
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
        // userInitiated prevents idle system sleep. Keep the display on as
        // well, including while the last audio buffers are being processed.
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleDisplaySleepDisabled], reason: L("音声の文字起こし"))
    }

    private func endTranscriptionActivity() {
        guard let activity else { return }
        self.activity = nil
        ProcessInfo.processInfo.endActivity(activity)
    }

    private func tick() {
        if let target, wantsInsertion, !requestedStop,
           NSWorkspace.shared.frontmostApplication?.processIdentifier != target.pid {
            interruptDictation()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        pipeline?.checkForPause(at: now)
        let duration = now - began
        let seconds = offset + duration
        if !wantsInsertion && (Int(seconds) != Int(statistics.elapsed) || requestedStop) { statistics.elapsed = seconds }
        let missing = now - playbackBegan > 9 && !receivedSignal && tracks.contains(where: \.isPlayback)
        if noSystemSignal != missing { noSystemSignal = missing }
    }

    func windowClosed() {
        replay.pause()
        if wantsInsertion { return }
        if phase == .starting && !wasFile {
            recording = false
            hud.hide()
            marker = UUID()
            target = nil
            wantsInsertion = false
            phase = .idle
        } else if phase == .live {
            hud.show(recording ? L("ウインドウを閉じたため録音を停止しました") : L("文字起こしを停止しました"), temporary: true)
            stop()
        }
    }

    func stop() {
        if phase == .starting {
            marker = UUID()
            recording = false
            mediaURL = nil
            target = nil
            wantsInsertion = false
            phase = .idle
            hud.hide()
            return
        }
        guard phase == .live || phase == .reading else { return }
        requestingMicrophone = false
        requestedStop = true
        if phase == .live { tick() }
        phase = .finishing
        if wantsInsertion && !insertionFailed { hud.show(L("処理中…")) }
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
            guard phase == .live, tracks.contains(track) else { return }
            levels.update(track, volume: volume, voice: voice)
            if track.isPlayback && volume > 0.01 {
                receivedSignal = true
                if noSystemSignal { noSystemSignal = false }
            }
        case let .performance(sample):
            statistics.speed.add(sample)
            statistics.sampleMemory()
        case let .lines(rows):
            if wantsInsertion {
                let payload = dictation.append(rows)
                if insertion == .live { deliver(payload) }
                if rows.first?.preview == true, let target, !insertionFailed, phase == .live {
                    hud.listening(in: target.name, preview: String(rows.map(\.text).joined().suffix(22)))
                }
                return
            }
            let update = rows.map { row in
                Line(id: row.id, track: row.track, start: row.start + offset, end: row.end + offset,
                     text: row.text, preview: row.preview, speakers: row.speakers,
                     session: marker, wallTime: startedAt.addingTimeInterval(row.start), incomplete: row.incomplete,
                     reference: row.reference)
            }
            let resolved = draftRows.replace(update, in: &lines)
            if let row = resolved.first, row.incomplete && !row.preview {
                reviews.append(Review(row: row, text: resolved.map(\.text).joined()))
                showReviews = true
            }
            if singleClip && !resolved.isEmpty { singleClip = false }
            for line in resolved {
                book.register(line)
                if !line.preview && !line.text.isEmpty && !document.unsavedSessions.contains(marker) {
                    document.unsavedSessions.insert(marker)
                }
            }
            index.update(lines, batch: resolved, change: draftRows)
            changes.record(from: draftRows.changedFrom)
            translation.sync(from: draftRows.changedFrom)
        case let .progress(fraction, seconds):
            statistics.progress = fraction
            statistics.elapsed = offset + seconds
        case let .failure(message):
            error = message
            if phase == .live && !wantsInsertion { hud.show(L("文字起こしを停止しました"), temporary: true) }
            stop()
        case let .recorded(url):
            mediaURL = url
        case let .recordingIssue(message):
            recording = false
            error = message
            hud.show(L("録音を保存できません。DownEcho を確認してください"), temporary: true)
        case let .incomplete(track, position):
            if wantsInsertion && diagnostic == nil {
                diagnostic = L("%@ %@ の一部が抜けている可能性があります。", track.rawValue, Transcript.clock(position))
            }
        case let .warning(message):
            diagnostic = message
            if !wantsInsertion && error == nil { error = message }
        case .done:
            if wantsInsertion && !insertionFailed && insertion == .stop && error == nil {
                deliver(dictation.text)
            }
            processed = true
            if pendingPastes == 0 { finish() }
        }
    }

    private func finish() {
        endTranscriptionActivity()
        pipeline = nil
        draftRows = DraftRows()
        if !wantsInsertion, let first = lines.firstIndex(where: \.preview) {
            lines.removeAll { $0.preview }
            translation.sync(from: first)
        }
        if let url = mediaURL, !wasFile || (statistics.progress > 0 && !requestedStop) {
            let clip = MediaClip(id: marker, url: url, origin: offset, rows: lines)
            clips.append(clip)
            if replay.select(clip) && recording {
                statistics.elapsed = max(statistics.elapsed, offset + replay.duration)
            }
            if recording || historyEntry != nil { document.unsavedSessions.insert(marker) }
        }
        if !wantsInsertion {
            // A padded recognition frame can end slightly after the WAV.
            // Display the same boundary we will save and resume from.
            statistics.elapsed = continuationTime
            indexLines(from: firstNew)
        }
        recording = false
        mediaURL = nil
        let hasNewText = wantsInsertion ? !dictation.text.isEmpty : lines.dropFirst(firstNew).contains { !$0.text.isEmpty }
        if error == nil { error = diagnostic }
        if error == nil {
            if wasFile && requestedStop { flash(L("読み込みを中断")) }
            else if !hasNewText && !showReviews {
                if noSystemSignal { error = L("Mac の音声を検出できません。再生状態とシステムオーディオ録音の許可を確認してください。") }
                else { flash(L("発話なし")) }
            }
        }
        if wantsInsertion {
            if hasNewText { recentDictation = dictation.text }
            if let error {
                let recovery = hasNewText ? L("\nメニューから「直前の音声入力をコピー」を選べます。") : ""
                hud.show(error + recovery, temporary: true)
            }
            else if !hasNewText { hud.show(L("発話なし"), temporary: true) }
            else { hud.hide() }
        }
        target = nil
        dictation = DictationBuffer()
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

    // Edit the original subtitle cues in place, including their individual
    // timing and review IDs. A display paragraph never becomes a saved cue.
    func replace(_ drafts: [Line]) {
        guard !busy, let first = drafts.first,
              let start = lines.firstIndex(where: { $0.id == first.id }),
              start + drafts.count <= lines.count else { return }
        let texts = drafts.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !texts.contains(""), drafts.indices.allSatisfy({ lines[start + $0].id == drafts[$0].id }) else { return }
        for i in drafts.indices {
            let index = start + i
            if drafts[i].text != lines[index].text { lines[index].text = texts[i] }
            if lines[index].incomplete {
                lines[index].incomplete = false
                lines[index].reference = nil
                reviews.removeAll { $0.id == drafts[i].id }
            }
        }
        indexLines(from: start)
        translation.sync(from: start)
        document.unsavedSessions.insert(first.session)
    }

    func rename(_ id: SpeakerID, to text: String) {
        guard book.name(id) != text else { return }
        book.rename(id, to: text)
        changes.record(from: nil)
        document.unsavedSessions.insert(id.session)
    }

    func copy(_ text: String? = nil) {
        let body = text ?? Transcript.render(lines, book: book)
        guard !body.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(body, forType: .string)
        flash(L("コピーしました"))
    }

    func save(subtitle: Bool = false, clip: MediaClip? = nil) {
        let panel = NSSavePanel()
        let suffix = subtitle ? "srt" : "txt"
        if let type = UTType(filenameExtension: suffix) { panel.allowedContentTypes = [type] }
        panel.isExtensionHidden = false
        let only = singleClip
        let paired = clip ?? (subtitle && only ? clips.first : nil)
        if let paired { panel.directoryURL = paired.url.deletingLastPathComponent() }
        panel.nameFieldStringValue = paired?.url.deletingPathExtension().lastPathComponent ?? "DownEcho-\(Date().formatted(.iso8601.year().month().day()))"
        if panel.runModal() == .OK, let chosen = panel.url {
            let url = Transcript.destination(chosen, suffix: suffix)
            // The panel only approved replacement of its own exact URL.
            if url != chosen && FileManager.default.fileExists(atPath: url.path) {
                let alert = NSAlert()
                alert.messageText = L("「%@」はすでにあります。置き換えますか？", url.lastPathComponent)
                alert.informativeText = url.deletingLastPathComponent().path
                alert.addButton(withTitle: L("キャンセル"))
                alert.addButton(withTitle: L("置き換える"))
                guard alert.runModal() == .alertSecondButtonReturn else { return }
            }
            do {
                let rows = clip.map { media in
                    lines.filter { $0.session == media.id }
                } ?? lines
                let contents = Transcript.render(rows, subtitle: subtitle, annotated: !subtitle, book: book,
                                                 absolute: absolute, origin: paired?.origin ?? 0)
                if subtitle { try Subtitles.validateExport(contents, rows: rows) }
                try PrivateOutput.save(contents, to: url)
                if !busy { document.exported(clip: clip?.id) }
                flash(L("保存しました"))
            } catch { self.error = error.localizedDescription }
        }
    }

    func newDocument() {
        guard !busy, mayLeaveDocument() else { return }
        reset()
    }

    private func reset(keepingPlayback: Bool = false) {
        marker = UUID()
        pendingNotice?.cancel()
        document = TranscriptDocument()
        statistics.progress = 0
        if !keepingPlayback { replay.clear() }
        dictation = DictationBuffer()
        clips = []
        inspecting = nil
        reviews.removeAll()
        showReviews = false
        lines = []
        translation.reset()
        indexLines()
        book = SpeakerBook()
        statistics.speed = Performance()
        statistics.elapsed = 0
        error = nil
        notice = nil
    }

    func openAccessibilitySettings() {
        refreshAccess()
        guard !access else { return }
        let settings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        if settings.map({ NSWorkspace.shared.open($0) }) != true {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }
    }
}

// Only the explicit Save command writes transcript content to the library.
// Opening, recording, dictating and exporting a file do not create entries.
extension Studio {
    private func askTitle(_ title: String, renaming: Bool) -> String? {
        let prompt = NSAlert()
        prompt.messageText = renaming ? L("名前を変更") : L("履歴に保存")
        if !renaming {
            prompt.informativeText = L("この Mac に文字起こしと音声の保存場所を記録します。")
        }
        let field = NSTextField(string: title)
        field.frame.size = NSSize(width: 302, height: 24)
        field.setAccessibilityLabel(L("タイトル"))
        prompt.accessoryView = field
        prompt.addButton(withTitle: renaming ? L("変更") : L("保存"))
        prompt.addButton(withTitle: L("キャンセル")).keyEquivalent = "\u{1b}"
        prompt.window.initialFirstResponder = field
        guard prompt.runModal() == .alertFirstButtonReturn else { return nil }
        let value = HistoryEntry.title(field.stringValue)
        return value.isEmpty ? nil : value
    }

    @discardableResult
    func saveToHistory() -> Bool {
        guard canSaveHistory else { return false }
        let suggestion = lines.first?.text.prefix(32).description ?? clips.first?.url.deletingPathExtension().lastPathComponent
        guard let title = historyEntry?.title ?? askTitle(suggestion ?? L("文字起こし"), renaming: false) else { return false }
        let document = HistoryDocument(id: historyEntry?.id ?? UUID(), title: title, elapsed: statistics.elapsed,
                                       lines: lines, clips: clips, book: book)
        do {
            try history.save(document)
            self.document.saved(document.entry)
            historyRevision += 1
            flash(L("履歴に保存しました"))
            return true
        } catch {
            self.error = L("履歴を保存できません。%@", error.localizedDescription)
            return false
        }
    }

    func mayLeaveDocument() -> Bool {
        guard unsaved else { return true }
        let prompt = NSAlert()
        prompt.messageText = L("変更を履歴に保存しますか？")
        prompt.informativeText = L("保存しない変更は失われます。音声ファイルは残ります。")
        prompt.addButton(withTitle: L("履歴に保存"))
        prompt.addButton(withTitle: L("キャンセル")).keyEquivalent = "\u{1b}"
        prompt.addButton(withTitle: L("保存しない"))
        switch prompt.runModal() {
        case .alertFirstButtonReturn: return saveToHistory()
        case .alertThirdButtonReturn: return true
        default: return false
        }
    }

    func openHistory(_ entry: HistoryEntry) {
        guard !busy, historyEntry?.id != entry.id, canStart else { return }
        do {
            // Read and validate before offering to discard any unsaved changes.
            let document = try history.load(entry.id)
            guard mayLeaveDocument() else { return }
            reset()
            self.document.saved(document.entry)
            lines = document.contents.lines
            book = document.book
            clips = document.clips
            statistics.elapsed = document.entry.elapsed
            reviews = lines.filter(\.incomplete).map { Review(row: $0, text: $0.text) }
            showReviews = !reviews.isEmpty
            indexLines()
            translation.sync(from: 0, backfill: true)
            let available = clips.filter { FileManager.default.isReadableFile(atPath: $0.url.path) }
            if let clip = available.last { replay.select(clip) }
            if available.count < clips.count {
                error = L("見つからない音声があります。再生メニューから選び直せます。")
            }
        } catch { self.error = L("履歴を開けません。%@", error.localizedDescription) }
    }

    func renameHistory(_ entry: HistoryEntry) {
        guard !busy, let title = askTitle(entry.title, renaming: true), title != entry.title else { return }
        do {
            let saved = try history.rename(entry.id, to: title)
            if historyEntry?.id == entry.id { document.entry = saved }
            historyRevision += 1
        } catch { self.error = L("履歴を保存できません。%@", error.localizedDescription) }
    }

    func removeHistory(_ entry: HistoryEntry) {
        guard !busy else { return }
        let prompt = NSAlert()
        prompt.messageText = L("「%@」を履歴から削除しますか？", entry.title)
        prompt.informativeText = L("元の音声と書き出したファイルは残ります。")
        prompt.addButton(withTitle: L("キャンセル")).keyEquivalent = "\u{1b}"
        let remove = prompt.addButton(withTitle: L("履歴から削除"))
        remove.hasDestructiveAction = true
        guard prompt.runModal() == .alertSecondButtonReturn else { return }
        do {
            try history.remove(entry.id)
            if historyEntry?.id == entry.id {
                if unsaved { document.detach(lines: lines, clips: clips) } else { reset() }
            }
            historyRevision += 1
        } catch { self.error = L("履歴を削除できません。%@", error.localizedDescription) }
    }

    func relink(_ clip: MediaClip) {
        guard !busy, let index = clips.firstIndex(where: { $0.id == clip.id }) else { return }
        let panel = NSOpenPanel()
        panel.title = L("「%@」に合わせる音声", clip.url.lastPathComponent)
        panel.allowedContentTypes = [.audio]
        guard panel.runModal() == .OK, let url = panel.url, url.isFileURL else { return }
        let new = MediaClip(id: clip.id, url: url, origin: clip.origin, rows: lines)
        guard let file = try? AVAudioFile(forReading: url),
              Double(file.length) / file.processingFormat.sampleRate + 0.5 >= (clip.cues.map(\.end).max() ?? 0)
        else { error = L("字幕が音声の長さを超えています。この録音に対応する字幕を選んでください。"); return }
        guard replay.select(new) else { return }
        clips[index] = new
        document.unsavedSessions.insert(clip.id)
        error = nil
    }
}
