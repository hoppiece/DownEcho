import SwiftUI
import ApplicationServices

struct ApplicationPicker: View {
    @ObservedObject var studio: Studio
    @Environment(\.dismiss) private var dismiss
    @State private var filter = ""

    @State private var choices: [Track]

    init(studio: Studio) {
        self.studio = studio
        _choices = State(initialValue: studio.outputs)
    }

    private var results: [PlaybackApp] {
        studio.applications.filter { filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L("再生元")).font(.headline)
                Spacer()
                Button(L("更新"), systemImage: "arrow.clockwise") { studio.refreshApps() }
                    .labelStyle(.iconOnly).help(L("アプリを再検索"))
            }
            TextField(L("アプリを検索"), text: $filter)
            Toggle(L("すべてのアプリ"), isOn: Binding(
                get: { choices == [.system] },
                set: { choices = $0 ? [.system] : [] }
            )).toggleStyle(.checkbox)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 9) {
                    ForEach(choices.filter { track in
                        track != .system && !studio.applications.contains { $0.track == track }
                    }, id: \.self) { track in
                        Button(L("%@（未検出）を外す", track.rawValue)) { choices.removeAll { $0 == track } }
                    }
                    ForEach(results) { app in
                        Toggle(isOn: Binding(get: { choices.contains(app.track) }, set: { flag in
                            choices.removeAll { $0 == .system || $0 == app.track }
                            if flag { choices.append(app.track) }
                        })) {
                            HStack {
                                Text(app.name).lineLimit(1)
                                Spacer()
                                if app.playing {
                                    Image(systemName: "speaker.wave.2").foregroundStyle(.secondary)
                                        .accessibilityLabel(L("再生中")).help(L("再生中"))
                                }
                            }
                        }.toggleStyle(.checkbox).help(app.id)
                    }
                    if results.isEmpty {
                        Text(filter.isEmpty ? L("再生を始めてから更新してください") : L("該当するアプリはありません"))
                            .foregroundStyle(.secondary)
                    }
                }.padding(3)
            }.frame(height: 230)
            HStack {
                if choices != [.system] {
                    Text(L("%@ 個を選択", String(choices.count))).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button(L("完了")) {
                    studio.changeInput { $0.outputs = choices }
                    dismiss()
                }.disabled(choices.isEmpty || !studio.canChangeInput).keyboardShortcut(.defaultAction)
            }
        }.padding(16).frame(width: 324)
    }
}

struct Sidebar: View {
    @ObservedObject var studio: Studio
    @State private var pickApps = false

    private var source: Binding<Source?> {
        Binding(get: { studio.wantsInsertion ? .mic : studio.source },
                set: { if let value = $0 { studio.changeInput { $0.source = value } } })
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker(L("サイドバー"), selection: $studio.showingHistory) {
                Text(L("入力")).tag(false)
                Text(L("履歴")).tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().padding(.horizontal, 12).padding(.vertical, 10)
            if studio.showingHistory {
                HistorySidebar(studio: studio)
            } else {
                inputs
            }
            Divider()
            HStack {
                SettingsLink {
                    Label(L("設定"), systemImage: "gearshape")
                }.buttonStyle(.plain).help(L("設定（⌘,）"))
                Spacer()
                if studio.insertion != .off {
                    if studio.commandReady {
                        SettingsLink { Text(L("音声入力　⌘ 2回")) }.buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .help(L("ほかのアプリでマイク入力を開始・停止"))
                            .accessibilityLabel(L("音声入力、Commandを2回。設定を開く"))
                    } else if !studio.access {
                        AccessibilityAccess(studio: studio, title: L("音声入力を許可…"))
                            .help(L("アクセシビリティの許可が必要です"))
                    } else {
                        Button(L("再登録")) { studio.refreshAccess() }.help(L("音声入力のショートカットを再登録"))
                    }
                }
            }.font(.callout).lineLimit(1).padding(.horizontal, 12).padding(.vertical, 14)
        }
        .navigationSplitViewColumnWidth(min: 192, ideal: 228, max: 280)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            studio.refreshAccess()
            studio.refreshMicrophones()
        }
    }

    private var inputs: some View {
        List(selection: source) {
            Section {
                ForEach(Source.allCases) { input in
                    Label(input.title, systemImage: input.icon).tag(input)
                }
                if studio.source != .playback || studio.wantsInsertion {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L("入力デバイス")).font(.callout).foregroundStyle(.secondary)
                        Picker(L("入力デバイス"), selection: Binding(
                            get: { studio.microphone },
                            set: { uid in studio.changeInput { $0.microphone = uid } }
                        )) {
                            Text(L("システムのデフォルト")).tag("")
                            if !studio.microphone.isEmpty && !studio.microphones.contains(where: { $0.id == studio.microphone }) {
                                Text(L("未接続のマイク")).tag(studio.microphone)
                            }
                            ForEach(studio.microphones) { mic in Text(mic.name).tag(mic.id) }
                        }.labelsHidden().pickerStyle(.menu).frame(maxWidth: .infinity)
                            .accessibilityLabel(L("入力デバイス"))
                            .help(studio.microphones.first { $0.id == studio.microphone }?.name ?? L("入力デバイスを選択"))
                    }.padding(.vertical, 5).selectionDisabled()
                }
                if studio.source != .mic && !studio.wantsInsertion {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(L("再生元")).font(.callout).foregroundStyle(.secondary)
                        Button {
                            studio.refreshApps()
                            pickApps = true
                        } label: {
                            HStack {
                                Text(studio.outputName).lineLimit(1).truncationMode(.tail)
                                Spacer(minLength: 2)
                                Image(systemName: "chevron.up.chevron.down").imageScale(.small)
                            }.frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .help(studio.outputName)
                        .accessibilityLabel(L("再生元、%@", studio.outputName))
                        .popover(isPresented: $pickApps) { ApplicationPicker(studio: studio) }
                        if studio.source == .meeting {
                            Text(L("通話のミュート中もマイクは有効です。"))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(nil)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }.padding(.vertical, 6).selectionDisabled()
                }
            }
            .disabled(!studio.canChangeInput)
            Section(L("文字起こし")) {
                VStack(spacing: 12) {
                    Picker(L("モデル"), selection: Binding(
                        get: { studio.loadingASR ?? studio.asr }, set: { studio.selectASR($0) }
                    )) {
                        ForEach(ASRModel.allCases, id: \.self) { model in
                            Text(model.title).tag(model)
                        }
                    }
                    .pickerStyle(.menu)
                    .disabled(studio.busy || !studio.readyForASR)
                    .help(L("Haas は日本語専用の試験版です。英語が混じる場合は Cohere 2 をお使いください。"))
                    .accessibilityLabel(L("音声認識モデル"))
                    Picker(L("音声言語"), selection: Binding(
                        get: { (studio.loadingASR ?? studio.asr).language(studio.language) },
                        set: { studio.language = $0 }
                    )) {
                        ForEach(SpeechLanguage.allCases, id: \.self) { lang in
                            Text(lang.title).tag(lang)
                        }
                    }.pickerStyle(.menu).accessibilityLabel(L("音声言語"))
                        .disabled(studio.asr == .haas || studio.switchingASR || !studio.canAdjustRecognition)
                        .help(studio.asr == .haas ? L("Haas は日本語専用の試験版です。英語が混じる場合は Cohere 2 をお使いください。") :
                                (studio.busy ? L("次の発話から反映") : L("音声言語")))
                    Toggle(L("話者分離"), isOn: $studio.diarize)
                        .toggleStyle(.switch).controlSize(.small)
                        .disabled(!studio.canAdjustSpeakers)
                        .accessibilityLabel(L("話者分離"))
                        .help(studio.phase == .live ? L("次の発話から反映") : L("入力元ごとに最大8人を識別"))
                    TranslationSwitch(translation: studio.translation).disabled(studio.wantsInsertion)
                    Toggle(L("録音を保存"), isOn: Binding(
                        get: { studio.busy ? studio.recording : studio.keepAudio },
                        set: { enabled in
                            if enabled && studio.recordingFolder == nil { studio.chooseFolder() }
                            else { studio.keepAudio = enabled }
                        }
                    )).toggleStyle(.switch).controlSize(.small)
                        .disabled(studio.busy)
                        .accessibilityLabel(L("録音を保存")).help(L("開始時から WAV に保存。⌘ を2回の音声入力は対象外"))
                    if studio.keepAudio && (!studio.busy || studio.recording), let folder = studio.recordingFolder {
                        Button { studio.chooseFolder() } label: {
                            HStack {
                                Image(systemName: "folder")
                                Text(folder.lastPathComponent).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right").imageScale(.small)
                            }
                        }.font(.callout).buttonStyle(.plain).foregroundStyle(.secondary)
                            .disabled(studio.busy)
                            .accessibilityLabel(L("録音の保存先、%@", folder.lastPathComponent))
                            .help(L("保存先を変更　%@", folder.path))
                    }
                }
                .accessibilityElement(children: .contain)
                .padding(.vertical, 5).selectionDisabled()
            }
        }
        .listStyle(.sidebar)
        .onChange(of: studio.phase) { _, _ in pickApps = false }
    }
}

private struct AccessibilityAccess: View {
    @ObservedObject var studio: Studio
    let title: String
    @State private var showing = false
    @State private var checked = false

    var body: some View {
        Button(title) {
            studio.refreshAccess()
            checked = false
            showing = !studio.access
        }
        .sheet(isPresented: $showing) {
            VStack(alignment: .leading, spacing: 14) {
                Text(L("音声入力の許可")).font(.headline)
                Text(L("⌘ を2回押す操作の検出と、入力欄への貼り付けにアクセシビリティを使います。"))
                Button(L("システム設定を開く")) { studio.openAccessibilitySettings() }
                    .keyboardShortcut(.defaultAction)
                Divider()
                Text(L("すでにオンの場合")).fontWeight(.medium)
                Text(L("一覧から DownEcho を「−」で削除し、下のボタンで表示したアプリを「＋」で追加してください。"))
                Button(L("この DownEcho を Finder に表示")) {
                    NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                }
                if checked && !studio.access {
                    Text(L("このバージョンへの許可をまだ確認できません。")).foregroundStyle(.secondary)
                }
                HStack {
                    Spacer()
                    Button(L("閉じる")) { showing = false }.keyboardShortcut(.cancelAction)
                    Button(L("許可を再確認")) { studio.refreshAccess(); checked = true }
                }
            }.frame(width: 368, alignment: .leading).padding(20)
                .buttonStyle(.bordered)
                .onChange(of: studio.access) { _, trusted in if trusted { showing = false } }
        }
    }
}

struct Preferences: View {
    @ObservedObject var studio: Studio
    @State private var models = false
    private var supportsEcho: Bool {
        studio.phase != .reading && MicrophoneOptions.supportsEcho(Set(studio.tracks))
    }

    var body: some View {
        Form {
            Picker(L("アプリの言語"), selection: $studio.interfaceLanguage) {
                ForEach(AppLanguage.allCases, id: \.self) { language in
                    Text(language.title).tag(language)
                }
            }
            Picker(L("メニューバーのアイコン"), selection: $studio.statusVisibility) {
                ForEach(StatusVisibility.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
            }
            Section {
                Picker(L("ほかのアプリに挿入"), selection: $studio.insertion) {
                    ForEach(Insertion.allCases, id: \.self) { mode in Text(L(mode.rawValue)).tag(mode) }
                }.disabled(studio.wantsInsertion)
                if studio.insertion != .off {
                    LabeledContent(L("開始・停止"), value: L("⌘ を2回"))
                    if !studio.access {
                        AccessibilityAccess(studio: studio, title: L("アクセシビリティを許可…"))
                    } else if !studio.commandReady {
                        Button(L("ショートカットを再登録")) { studio.refreshAccess() }
                    }
                }
            } header: { Text(L("音声入力")) }
            Section(L("マイク")) {
                Toggle(isOn: $studio.micOptions.echo) {
                    Text(L("スピーカー音の回り込みを抑える"))
                    if !supportsEcho { Text(L("マイクと再生元 1 つを選ぶと有効になります。")) }
                }
                    .disabled(!supportsEcho)
                    .help(L("マイクと再生元を1つずつ使うときに、認識用のマイク音声から再生音を引きます。"))
                Toggle(L("マイクの雑音を抑える"), isOn: $studio.micOptions.noise)
                    .help(L("一定の雑音や持続する高い音を抑えます。録音ファイルは変わりません。"))
            }.disabled(!studio.canAdjustRecognition || studio.phase == .reading)
            Section(L("文字起こし")) {
                Toggle(L("言いよどみを減らす"), isOn: $studio.clean).disabled(!studio.canAdjustRecognition)
                    .help(studio.busy ? L("次の発話から反映") : L("言いよどみを減らす"))
                LabeledContent(L("開始・停止"), value: studio.shortcutReady ? L("⌃⌥スペース") : L("ショートカットを使用できません"))
            }
            Section {
                Picker(L("原文と訳文"), selection: $studio.sideBySide) {
                    Text(L("上下")).tag(false)
                    Text(L("左右")).tag(true)
                }.pickerStyle(.segmented).fixedSize()
                    .help(L("サイドバーで翻訳をオンにすると反映されます。"))
                Button(L("モデルとライセンス…")) { models = true }
            }
        }
        .formStyle(.grouped).frame(width: 470, height: supportsEcho ? 645 : 665)
        .sheet(isPresented: $models) { ModelDetails(studio: studio, translation: studio.translation) }
    }
}

private struct ModelDetails: View {
    @ObservedObject var studio: Studio
    @ObservedObject var translation: Translation
    @Environment(\.dismiss) private var dismiss
    @State private var document: String?
    @State private var content = ""

    private func license(_ title: String, _ file: String) -> some View {
        Button(title) {
            guard let root = Bundle.main.resourceURL else { return }
            content = (try? String(contentsOf: root.appendingPathComponent(file), encoding: .utf8))
                ?? L("ライセンスを読み込めません。")
            document = title
        }.buttonStyle(.link)
    }

    var body: some View {
        VStack(spacing: 0) {
            if translation.settingsSetup {
                TranslationSetup(translation: translation, fromSettings: true)
            } else {
                modelList
            }
        }
        .onDisappear {
            if translation.settingsSetup { translation.cancelSetup() }
        }
    }

    private var modelList: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let document {
                Button(L("戻る"), systemImage: "chevron.left") { self.document = nil }
                    .buttonStyle(.link)
                Text(document).font(.headline)
                ScrollView {
                    Text(verbatim: content).font(.callout).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.id(document)
            } else {
                Text(L("モデルとライセンス")).font(.headline)
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 14) {
                    GridRow {
                        Text(L("音声認識"))
                        Text("Cohere Transcribe 2 (2B)")
                        license("Apache 2.0", "Licenses/LICENSE-Apache-2.txt")
                    }
                    GridRow {
                        Text(L("音声認識"))
                        Text("Haas-ja-v1.5")
                        license("Apache 2.0", "Licenses/LICENSE-haas.txt")
                    }
                    GridRow {
                        Text(L("発話検出"))
                        Text("Silero VAD 6.2")
                        license("MIT", "Licenses/LICENSE-silero.txt")
                    }
                    GridRow {
                        Text(L("話者の識別"))
                        Text("Nemotron 3 Diarization")
                        license("OpenMDW 1.1", "Licenses/LICENSE-nemotron.txt")
                    }
                    GridRow {
                        Text(L("翻訳モデル"))
                        Text("PLaMo 3 Translate")
                        Button(translation.consented ? L("詳細とライセンス…") : L("利用条件と入手…")) {
                            translation.prepare(enable: false)
                        }
                        .buttonStyle(.link)
                        .disabled(!translation.canPresentSetup)
                        .accessibilityHint(L("翻訳モデルと利用条件を確認します。"))
                    }
                    GridRow {
                        Text(L("実行環境"))
                        Text(studio.backend.isEmpty ? L("読み込み中") : studio.backend)
                    }
                }
                Divider()
                HStack(spacing: 16) {
                    license("DownEcho", "LICENSE")
                    license("transcribe.cpp", "Licenses/LICENSE-transcribe.txt")
                    license("llama.cpp", "Licenses/LICENSE-llama.txt")
                    license("ggml", "Licenses/LICENSE-ggml.txt")
                    license(L("モデルの出典"), "Licenses/Models.txt")
                }
                HStack(spacing: 16) {
                    license("SpeexDSP", "Licenses/LICENSE-speexdsp.txt")
                    license("DownEcho NOTICE", "NOTICE")
                    license("Silero NOTICE", "Licenses/NOTICE-silero.txt")
                    license("Nemotron NOTICE", "Licenses/NOTICE-nemotron.txt")
                }.font(.callout)
            }
            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button(L("完了")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: ModelSheetSize.width, height: document == nil ? ModelSheetSize.height : 490)
    }
}
