import SwiftUI

private struct Meters: View {
    let studio: Studio
    @ObservedObject var levels: InputLevels
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(studio.tracks.reversed().prefix(3), id: \.self) { track in
                let level = levels.meters[track] ?? 0
                HStack(spacing: 6) {
                    Image(systemName: track.symbol).font(.caption).foregroundStyle(.secondary).frame(width: 13)
                    ProgressView(value: level).progressViewStyle(.linear).frame(width: 48)
                        .tint(levels.speaking.contains(track) ? Color.accentColor : Color.secondary)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(track.rawValue)
                .accessibilityValue(L("入力レベル %@%%", String(Int(level * 100))))
                .help(track.rawValue)
            }
        }
    }
}

private struct PerformanceView: View {
    @ObservedObject var statistics: SessionStatistics
    @State private var expanded = false
    private func bytes(_ n: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .memory)
    }

    var body: some View {
        Button { expanded.toggle() } label: {
            ViewThatFits(in: .horizontal) {
              HStack(spacing: 10) {
                if let memory = statistics.memory {
                    Label(bytes(memory.resident + statistics.translationMemory), systemImage: "memorychip")
                }
                if let rate = statistics.speed.total {
                    Text(String(format: "%.1f×", rate.factor))
                }
              }.monospacedDigit().fixedSize()
              if let memory = statistics.memory {
                  Text(bytes(memory.resident + statistics.translationMemory)).monospacedDigit().fixedSize()
              }
              Image(systemName: "memorychip")
            }
        }
        .buttonStyle(.plain).help(L("メモリと認識速度"))
        .accessibilityLabel(L("メモリと認識速度"))
        .accessibilityValue([statistics.memory.map { bytes($0.resident + statistics.translationMemory) },
                             statistics.speed.total.map { String(format: L("%.1f 倍"), $0.factor) }]
            .compactMap { $0 }.joined(separator: L("、")))
        .popover(isPresented: $expanded) {
            VStack(alignment: .leading, spacing: 9) {
                Text(L("処理状況")).font(.headline)
                if let memory = statistics.memory {
                    LabeledContent(L("常駐メモリ"), value: bytes(memory.resident + statistics.translationMemory))
                    if statistics.translationMemory > 0 {
                        LabeledContent(L("うち翻訳プロセス（直近）"), value: bytes(statistics.translationMemory))
                    }
                    LabeledContent(L("メモリフットプリント（本体）"), value: bytes(memory.footprint))
                }
                if let rate = statistics.speed.total {
                    Divider()
                    LabeledContent(L("認識速度"), value: String(format: L("実時間の %.1f 倍"), rate.factor))
                    LabeledContent(L("文字数"), value: String(format: L("%.0f 文字/秒"), rate.charactersPerSecond))
                }
            }.monospacedDigit().frame(width: 278).padding(16)
        }
    }
}

private struct RecordingLight: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        Circle().fill(.red).frame(width: 8, height: 8)
            .opacity(pulse && !reduceMotion ? 0.3 : 1)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.75).repeatForever(), value: pulse)
            .onAppear { pulse = true }
            .accessibilityHidden(true)
    }
}

private struct RecorderBar: View {
    @ObservedObject var studio: Studio
    @ObservedObject var statistics: SessionStatistics

    init(studio: Studio) { self.studio = studio; self.statistics = studio.statistics }

    private var action: String {
        switch studio.phase {
        case .idle: return studio.keepAudio ? L("録音開始") : L("開始")
        case .live: return L("停止")
        case .reading: return L("中断")
        case .starting: return L("準備中")
        case .finishing: return L("処理中")
        }
    }

    private var shortcutHint: String {
        if studio.wantsInsertion { return L("⌘ を2回で停止") }
        guard studio.shortcutReady, studio.phase == .idle || studio.phase == .live else { return action }
        return L("%@（⌃⌥スペース）", action)
    }

    var body: some View {
        HStack(spacing: 14) {
            Text(Transcript.clock(statistics.elapsed)).monospacedDigit().font(.title3).fixedSize()
                .accessibilityLabel(L("経過時間 %@", Transcript.clock(statistics.elapsed)))
            if studio.phase == .reading {
                ProgressView(value: statistics.progress).frame(width: 76).accessibilityLabel(L("読み込み"))
            } else if studio.phase == .live {
                Meters(studio: studio, levels: studio.levels)
            } else if let message = studio.loadingMessage {
                ProgressView(message).controlSize(.small)
            } else if !studio.canToggle {
                ProgressView().controlSize(.small)
            }
            if studio.recording && studio.phase == .live {
                HStack(spacing: 6) {
                    Text(L("録音中")).foregroundStyle(.secondary)
                    RecordingLight()
                }.fixedSize()
            }
            if let notice = studio.notice {
                Text(notice).foregroundStyle(.secondary).lineLimit(1).layoutPriority(1)
            } else if (studio.phase == .live && !studio.recording) || studio.phase == .reading {
                Text(studio.wantsInsertion ? L("音声入力中") : studio.phase.title).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if !studio.lines.isEmpty && studio.notice == nil {
                Text(L("%@ 文字", String(studio.characterCount))).font(.callout).monospacedDigit()
                    .foregroundStyle(.secondary).lineLimit(1)
            }
            PerformanceView(statistics: statistics).id(studio.interfaceLanguage).font(.callout).foregroundStyle(.secondary).layoutPriority(-1)
            Button { studio.toggle() } label: {
                if studio.canToggle {
                    Label(action, systemImage: studio.busy ? "stop.fill" : (studio.keepAudio ? "record.circle" : "waveform"))
                } else {
                    Text(action)
                }
            }
            .controlSize(.large).buttonStyle(.borderedProminent).fixedSize()
            .tint(studio.phase == .live ? .red : .accentColor)
            .disabled(!studio.canToggle)
            .help(shortcutHint)
        }
        .lineLimit(1).padding(.horizontal, 18).frame(height: 56).background(.bar)
    }
}

private struct EmptyDocument: View {
    @ObservedObject var studio: Studio
    @ObservedObject var levels: InputLevels
    let targeted: Bool

    var body: some View {
        VStack(spacing: 12) {
            if !studio.busy && studio.readyForASR {
                Button { studio.openFile() } label: {
                    VStack(spacing: 10) {
                        Image(systemName: "tray.and.arrow.down")
                            .font(.system(size: 29, weight: .light))
                        Text(L("音声ファイルまたは字幕をドロップ"))
                    }
                    .foregroundStyle(targeted ? Color.accentColor : Color.secondary)
                    .padding(16).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("音声と字幕を開く"))
                .help(L("音声と字幕を開く（⌘O）"))
            } else if studio.phase == .live && levels.speaking.isEmpty {
                Image(systemName: "waveform").font(.title).foregroundStyle(.secondary).accessibilityLabel(L("発話待ち"))
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct MainView: View {
    @ObservedObject var studio: Studio
    @Environment(\.openWindow) private var openWindow
    var registerWindow: (@escaping () -> Void) -> Void
    @State private var targeted = false

    private var warning: String? {
        if let message = studio.error { return message }
        if studio.noSystemSignal { return L("再生音が届いていません。再生元と録音の許可を確認してください。") }
        return nil
    }

    var body: some View {
        if studio.modelsReady {
            document
        } else {
            ModelSetup(studio: studio)
                .onAppear { registerWindow { [openWindow] in openWindow(id: "main") } }
        }
    }

    private var document: some View {
        NavigationSplitView {
            Sidebar(studio: studio)
        } detail: {
            VStack(spacing: 0) {
                Group {
                    if studio.lines.isEmpty { EmptyDocument(studio: studio, levels: studio.levels, targeted: targeted) }
                    else { TranscriptView(studio: studio, cursor: studio.replay.cursor) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .textBackgroundColor))
                .overlay {
                    if targeted && !studio.busy && studio.readyForASR {
                        Rectangle().strokeBorder(.tint, lineWidth: 2).allowsHitTesting(false)
                    }
                }
                .dropDestination(for: URL.self) { urls, _ in
                    studio.openFiles(urls)
                } isTargeted: { targeted = $0 }
                if let warning {
                    Divider()
                    HStack(spacing: 9) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text(warning).font(.callout).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        if studio.error != nil {
                            Button(L("閉じる"), systemImage: "xmark") { studio.error = nil }
                                .buttonStyle(.borderless).labelStyle(.iconOnly)
                        }
                    }.padding(.horizontal, 16).padding(.vertical, 10)
                } else if !studio.busy, studio.showReviews, let first = studio.reviews.first {
                    Divider()
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text(studio.reviews.count == 1 ? L("抜けの可能性がある区間が1件あります")
                             : L("抜けの可能性がある区間　%@件", String(studio.reviews.count))).font(.callout)
                        Spacer()
                        Button(L("確認")) { studio.inspecting = first }
                        Button(L("閉じる"), systemImage: "xmark") { studio.showReviews = false }
                            .buttonStyle(.borderless).labelStyle(.iconOnly)
                    }.padding(.horizontal, 16).padding(.vertical, 9)
                }
                if !studio.busy && !studio.clips.isEmpty {
                    Divider()
                    ReplayBar(studio: studio, replay: studio.replay).id(studio.interfaceLanguage)
                }
                Divider()
                RecorderBar(studio: studio)
            }
            .frame(minWidth: 518, minHeight: 410)
            .navigationTitle("DownEcho")
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button(L("新規"), systemImage: "square.and.pencil") { studio.showReset = true }
                        .help(L("新規作成（⌘N）")).disabled(!studio.canReset)
                    Button(L("開く"), systemImage: "folder") { studio.openFile() }
                        .help(L("音声と字幕を開く（⌘O）")).disabled(!studio.readyForASR || studio.busy)
                    Button(L("全文をコピー"), systemImage: "doc.on.doc") { studio.copy() }
                        .disabled(!studio.hasContent).help(L("全文をコピー"))
                    Menu {
                        Button(L("テキスト（.txt）…")) { studio.save() }
                        Button(L("字幕（.srt）…")) { studio.save(subtitle: true) }
                    } label: { Label(L("保存"), systemImage: "square.and.arrow.down") }
                        .accessibilityLabel(L("保存"))
                        .disabled(!studio.hasContent).help(L("保存"))
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onAppear {
            registerWindow { [openWindow] in openWindow(id: "main") }
            studio.launch()
        }
        .onDisappear { studio.windowClosed() }
        .sheet(item: $studio.haasSetup) { HaasSetup(studio: studio, request: $0) }
        .sheet(item: $studio.inspecting) { review in
            RecognitionReview(studio: studio, item: review)
        }
        .alert(L("新しい文字起こしを始めますか？"), isPresented: $studio.showReset) {
            Button(L("キャンセル"), role: .cancel) { }
            Button(L("消去して新規作成"), role: .destructive) { studio.reset() }
        } message: {
            Text(studio.keepAudio ? L("現在の文字起こしを消去します。次回も録音を保存します。") : L("現在の文字起こしを消去します。"))
        }
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    let studio = Studio()
    lazy var menu = StatusMenu(studio: studio)

    func applicationDidFinishLaunching(_ notification: Notification) {
        menu.install()
    }

    func applicationWillTerminate(_ notification: Notification) {
        studio.shutdown()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if studio.switchingASR {
            // Re-enter the normal save flow once the loader (including any
            // fallback) finishes. Keep the main run loop responsive meanwhile.
            studio.whenIdle = { NSApp.terminate(nil) }
            return .terminateCancel
        }
        if studio.busy {
            let alert = NSAlert()
            let stoppable = studio.canToggle || studio.phase == .starting
            alert.messageText = stoppable ? L("処理を止めて終了しますか？") : L("処理が終わったら終了しますか？")
            alert.addButton(withTitle: L("キャンセル")).keyEquivalent = "\u{1b}"
            alert.addButton(withTitle: stoppable ? L("停止して終了") : L("処理後に終了"))
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
            if studio.busy {
                studio.whenIdle = { NSApp.terminate(nil) }
                if stoppable { studio.stop() }
                return .terminateCancel
            }
        }
        if studio.unsaved {
            let alert = NSAlert()
            alert.messageText = L("文字起こしを保存しますか？")
            alert.informativeText = L("保存せずに終了すると、今回の文章は消去されます。")
            alert.addButton(withTitle: studio.singleClip ? L("字幕を保存") : L("テキストを保存"))
            alert.addButton(withTitle: L("キャンセル")).keyEquivalent = "\u{1b}"
            alert.addButton(withTitle: L("保存せず終了"))
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                studio.saveDocument()
                return studio.unsaved ? .terminateCancel : .terminateNow
            case .alertThirdButtonReturn: return .terminateNow
            default: return .terminateCancel
            }
        }
        return .terminateNow
    }
}

private struct DocumentCommands: Commands {
    @ObservedObject var studio: Studio
    @Environment(\.openWindow) private var openWindow
    var body: some Commands {
        CommandGroup(replacing: .systemServices) {}
        CommandGroup(replacing: .appVisibility) {
            Button(L("DownEchoを非表示")) { NSApp.hide(nil) }.keyboardShortcut("h")
        }
        CommandGroup(replacing: .newItem) {
            Button(L("新規作成")) {
                openWindow(id: "main")
                studio.showReset = true
            }
                .keyboardShortcut("n").disabled(!studio.canReset)
            Button(L("音声と字幕を開く…")) { studio.openFile() }
                .keyboardShortcut("o").disabled(!studio.readyForASR || studio.busy)
            Button(studio.singleClip ? L("この音声の字幕を保存…") : L("テキストを保存…")) { studio.saveDocument() }
                .keyboardShortcut("s").disabled(!studio.hasContent)
            if studio.singleClip {
                Button(L("テキストを保存…")) { studio.save() }.disabled(!studio.hasContent)
            }
            Button(L("字幕を保存…")) { studio.save(subtitle: true) }
                .keyboardShortcut("s", modifiers: [.command, .shift]).disabled(!studio.hasContent)
        }
        CommandGroup(after: .toolbar) {
            Toggle(L("発話を時刻で表示"), isOn: $studio.absolute)
        }
        CommandMenu(L("音声")) {
            Button(studio.phase == .live ? L("文字起こしを停止") : L("文字起こしを開始")) { studio.toggle() }
                .disabled(!studio.readyForASR || (studio.busy && studio.phase != .live))
            if !studio.recentDictation.isEmpty {
                Button(L("直前の音声入力をコピー")) { studio.copy(studio.recentDictation) }
                Button(L("直前の音声入力を消去")) { studio.forgetDictation() }
            }
            Divider()
            Group {
                Button(L("再生／一時停止")) { studio.replay.toggle() }
                    .keyboardShortcut("p", modifiers: [.command, .option])
                Button(L("5秒戻る")) { studio.replay.seek(studio.replay.time - 5) }
                    .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                Button(L("5秒進む")) { studio.replay.seek(studio.replay.time + 5) }
                    .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            }.disabled(studio.busy || studio.clips.isEmpty)
        }
    }
}

@main
struct DownEcho: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        Window("DownEcho", id: "main") {
            MainView(studio: delegate.studio) { delegate.menu.openMain = $0 }
        }
            .windowToolbarStyle(.unified).defaultSize(width: 898, height: 580)
            .windowResizability(.contentMinSize)
            .commands {
                DocumentCommands(studio: delegate.studio)
            }
        Settings { Preferences(studio: delegate.studio) }
    }
}
