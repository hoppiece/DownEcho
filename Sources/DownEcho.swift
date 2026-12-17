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
                .accessibilityValue("入力レベル \(Int(level * 100))%")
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
                    Label(bytes(memory.footprint), systemImage: "memorychip")
                }
                if let rate = statistics.speed.total {
                    Text(String(format: "%.1f×", rate.factor))
                }
              }.monospacedDigit().fixedSize()
              Image(systemName: "memorychip")
            }
        }
        .buttonStyle(.plain).help("メモリと認識速度")
        .accessibilityLabel("メモリと認識速度")
        .accessibilityValue([statistics.memory.map { bytes($0.footprint) },
                             statistics.speed.total.map { String(format: "%.1f 倍", $0.factor) }]
            .compactMap { $0 }.joined(separator: "、"))
        .popover(isPresented: $expanded) {
            VStack(alignment: .leading, spacing: 9) {
                Text("処理状況").font(.headline)
                if let memory = statistics.memory {
                    LabeledContent("使用メモリ", value: bytes(memory.footprint))
                    LabeledContent("常駐メモリ", value: bytes(memory.resident))
                }
                if let rate = statistics.speed.total {
                    Divider()
                    LabeledContent("確定処理", value: String(format: "実時間の %.1f 倍", rate.factor))
                    if rate.draftDuration > 0 {
                        LabeledContent("途中認識込み", value: String(format: "実時間の %.1f 倍",
                                                        rate.audio / (rate.duration + rate.draftDuration)))
                    }
                    LabeledContent("文字数", value: String(format: "%.0f 文字/秒", rate.charactersPerSecond))
                    Text("直近5区間まで。音声の待ち時間を除く").font(.caption).foregroundStyle(.secondary)
                }
            }.monospacedDigit().frame(width: 244).padding(16)
        }
    }
}

private struct RecorderBar: View {
    @ObservedObject var studio: Studio
    @ObservedObject var statistics: SessionStatistics

    init(studio: Studio) { self.studio = studio; self.statistics = studio.statistics }

    private var action: String {
        switch studio.phase {
        case .idle: return studio.keepAudio ? "録音開始" : "開始"
        case .live: return "停止"
        case .armed: return "キャンセル"
        case .reading: return "中断"
        case .starting: return "準備中"
        case .finishing: return "処理中"
        }
    }

    private var shortcutHint: String {
        if studio.wantsInsertion { return "⌘ を2回で停止" }
        guard studio.shortcutReady, studio.phase == .idle || studio.phase == .live else { return action }
        return "\(action)（⌃⌥スペース）"
    }

    var body: some View {
        HStack(spacing: 14) {
            Text(Transcript.clock(statistics.elapsed)).monospacedDigit().font(.title3).fixedSize()
                .accessibilityLabel("経過時間 \(Transcript.clock(statistics.elapsed))")
            if studio.phase == .reading {
                ProgressView(value: statistics.progress).frame(width: 76).accessibilityLabel("読み込み")
            } else if studio.phase == .live {
                Meters(studio: studio, levels: studio.levels)
            } else if !studio.canToggle {
                ProgressView().controlSize(.small)
            }
            if studio.phase == .armed {
                Text("テスト　残り \(studio.countdown) 秒").monospacedDigit()
            } else if let notice = studio.notice {
                Text(notice).foregroundStyle(.secondary).lineLimit(1).layoutPriority(1)
            } else if studio.phase == .live || studio.phase == .reading {
                Text(studio.wantsInsertion ? "音声入力中" : (studio.recording ? "録音中" : studio.phase.title)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if !studio.lines.isEmpty && studio.notice == nil {
                Text("\(studio.characterCount) 文字").font(.callout).monospacedDigit()
                    .foregroundStyle(.secondary).lineLimit(1)
            }
            PerformanceView(statistics: statistics).font(.callout).foregroundStyle(.secondary).layoutPriority(-1)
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
            if !studio.busy {
                Button { studio.openFile() } label: {
                    VStack(spacing: 10) {
                        Image(systemName: "tray.and.arrow.down")
                            .font(.system(size: 29, weight: .light))
                        Text("音声ファイルまたは字幕をドロップ")
                    }
                    .foregroundStyle(targeted ? Color.accentColor : Color.secondary)
                    .padding(16).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("音声と字幕を開く")
                .help("音声と字幕を開く（⌘O）")
            } else if studio.phase == .armed {
                Text(studio.timedTest ? "空の入力欄を選択" : "空の入力欄で ⌘ を2回")
                    .foregroundStyle(.secondary)
            } else if studio.phase == .live && levels.speaking.isEmpty {
                Image(systemName: "waveform").font(.title).foregroundStyle(.secondary).accessibilityLabel("発話待ち")
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct MainView: View {
    @ObservedObject var studio: Studio
    @State private var targeted = false

    private var warning: String? {
        if let message = studio.error { return message }
        if studio.noSystemSignal { return "再生音が届いていません。再生元と録音の許可を確認してください。" }
        return nil
    }

    var body: some View {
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
                    if targeted && !studio.busy {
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
                            Button("閉じる", systemImage: "xmark") { studio.error = nil }
                                .buttonStyle(.borderless).labelStyle(.iconOnly)
                        }
                    }.padding(.horizontal, 16).padding(.vertical, 10)
                }
                if !studio.busy && !studio.clips.isEmpty {
                    Divider()
                    ReplayBar(studio: studio, replay: studio.replay)
                }
                Divider()
                RecorderBar(studio: studio)
            }
            .frame(minWidth: 518, minHeight: 410)
            .navigationTitle("DownEcho")
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("新規", systemImage: "square.and.pencil") { studio.showReset = true }
                        .help("新規作成（⌘N）").disabled(!studio.canReset)
                    Button("開く", systemImage: "folder") { studio.openFile() }
                        .help("音声と字幕を開く（⌘O）").disabled(studio.busy)
                    Button("全文をコピー", systemImage: "doc.on.doc") { studio.copy() }
                        .disabled(!studio.hasContent).help("全文をコピー")
                    Menu {
                        Button("テキスト（.txt）…") { studio.save() }
                        Button("字幕（.srt）…") { studio.save(subtitle: true) }
                    } label: { Label("保存", systemImage: "square.and.arrow.down") }
                        .accessibilityLabel("保存")
                        .disabled(!studio.hasContent).help("保存")
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onAppear { studio.launch() }
        .onDisappear { studio.windowClosed() }
        .alert("新しい文字起こしを始めますか？", isPresented: $studio.showReset) {
            Button("キャンセル", role: .cancel) { }
            Button("消去して新規作成", role: .destructive) { studio.reset() }
        } message: {
            Text(studio.keepAudio ? "現在の文字起こしを消去します。次回も録音を保存します。" : "現在の文字起こしを消去します。")
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let studio = Studio()

    func applicationWillTerminate(_ notification: Notification) {
        studio.shutdown()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if studio.busy {
            let alert = NSAlert()
            let stoppable = studio.canToggle || studio.phase == .starting
            alert.messageText = stoppable ? "処理を止めて終了しますか？" : "処理が終わったら終了しますか？"
            alert.addButton(withTitle: "キャンセル").keyEquivalent = "\u{1b}"
            alert.addButton(withTitle: stoppable ? "停止して終了" : "処理後に終了")
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
            if studio.busy {
                studio.whenIdle = { NSApp.terminate(nil) }
                if stoppable { studio.stop() }
                return .terminateCancel
            }
        }
        if studio.unsaved {
            let alert = NSAlert()
            alert.messageText = "文字起こしを保存しますか？"
            alert.informativeText = "保存せずに終了すると、今回の文章は消去されます。"
            alert.addButton(withTitle: studio.singleClip ? "字幕を保存" : "テキストを保存")
            alert.addButton(withTitle: "キャンセル").keyEquivalent = "\u{1b}"
            alert.addButton(withTitle: "保存せず終了")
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

private struct StatusMenu: View {
    @ObservedObject var studio: Studio
    @Environment(\.openWindow) var openWindow
    var body: some View {
        Text("\(studio.wantsInsertion ? "マイク入力" : studio.source.title)  ·  \(studio.recording && studio.phase == .live ? "録音中" : studio.phase.title)")
        Button(studio.busy ? "停止" : "文字起こしを開始") { studio.toggle() }.disabled(!studio.canToggle)
        Button("DownEcho を表示") { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
        Button("全文をコピー") { studio.copy() }.disabled(!studio.hasContent)
        if !studio.recentDictation.isEmpty {
            Button("直前の音声入力をコピー") { studio.copy(studio.recentDictation) }
            Button("直前の音声入力を消去") { studio.forgetDictation() }
        }
        Divider()
        Button("DownEcho を終了") { NSApp.terminate(nil) }
    }
}

private struct MenuIcon: View {
    @ObservedObject var studio: Studio
    var body: some View {
        if studio.recording && studio.phase == .live { Label("DownEcho 録音中", systemImage: "record.circle.fill") }
        else if studio.error != nil { Label("DownEcho を確認", systemImage: "exclamationmark.triangle.fill") }
        else if studio.busy { Label("DownEcho 処理中", systemImage: "record.circle.fill") }
        else { Label("DownEcho", systemImage: "waveform") }
    }
}

private struct DocumentCommands: Commands {
    @ObservedObject var studio: Studio
    @Environment(\.openWindow) private var openWindow
    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("新規作成") {
                openWindow(id: "main")
                studio.showReset = true
            }
                .keyboardShortcut("n").disabled(!studio.canReset)
            Button("音声と字幕を開く…") { studio.openFile() }
                .keyboardShortcut("o").disabled(studio.busy)
            Button(studio.singleClip ? "この音声の字幕を保存…" : "テキストを保存…") { studio.saveDocument() }
                .keyboardShortcut("s").disabled(!studio.hasContent)
            if studio.singleClip {
                Button("テキストを保存…") { studio.save() }.disabled(!studio.hasContent)
            }
            Button("字幕を保存…") { studio.save(subtitle: true) }
                .keyboardShortcut("s", modifiers: [.command, .shift]).disabled(!studio.hasContent)
        }
        CommandGroup(after: .toolbar) {
            Toggle("発話を時刻で表示", isOn: $studio.absolute)
        }
        CommandMenu("音声") {
            Button(studio.phase == .live ? "文字起こしを停止" : "文字起こしを開始") { studio.toggle() }
                .disabled(studio.busy && studio.phase != .live)
            if !studio.recentDictation.isEmpty {
                Button("直前の音声入力をコピー") { studio.copy(studio.recentDictation) }
                Button("直前の音声入力を消去") { studio.forgetDictation() }
            }
            Divider()
            Group {
                Button("再生／一時停止") { studio.replay.toggle() }
                    .keyboardShortcut("p", modifiers: [.command, .option])
                Button("5秒戻る") { studio.replay.seek(studio.replay.time - 5) }
                    .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                Button("5秒進む") { studio.replay.seek(studio.replay.time + 5) }
                    .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            }.disabled(studio.busy || studio.clips.isEmpty)
        }
    }
}

@main
struct DownEcho: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        Window("DownEcho", id: "main") { MainView(studio: delegate.studio) }
            .windowToolbarStyle(.unified).defaultSize(width: 898, height: 580)
            .windowResizability(.contentMinSize)
            .commands {
                DocumentCommands(studio: delegate.studio)
            }
        Settings { Preferences(studio: delegate.studio) }
        MenuBarExtra { StatusMenu(studio: delegate.studio) } label: { MenuIcon(studio: delegate.studio) }
    }
}
