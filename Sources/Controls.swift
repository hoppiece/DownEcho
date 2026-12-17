import SwiftUI
import ApplicationServices

struct ApplicationPicker: View {
    @ObservedObject var studio: Studio
    @Environment(\.dismiss) private var dismiss
    @State private var filter = ""

    private var results: [PlaybackApp] {
        studio.applications.filter { filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("再生元").font(.headline)
                Spacer()
                Button("更新", systemImage: "arrow.clockwise") { studio.refreshApps() }
                    .labelStyle(.iconOnly).help("アプリを再検索")
            }
            TextField("アプリを検索", text: $filter)
            Toggle("すべてのアプリ", isOn: Binding(
                get: { studio.outputs == [.system] },
                set: { studio.outputs = $0 ? [.system] : [] }
            )).toggleStyle(.checkbox)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 9) {
                    ForEach(studio.outputs.filter { track in
                        track != .system && !studio.applications.contains { $0.track == track }
                    }, id: \.self) { track in
                        Button("\(track.rawValue)（未検出）を外す") { studio.outputs.removeAll { $0 == track } }
                    }
                    ForEach(results) { app in
                        Toggle(isOn: Binding(get: { studio.outputs.contains(app.track) }, set: { flag in
                            studio.outputs.removeAll { $0 == .system || $0 == app.track }
                            if flag { studio.outputs.append(app.track) }
                        })) {
                            HStack {
                                Text(app.name).lineLimit(1)
                                Spacer()
                                if app.playing {
                                    Image(systemName: "speaker.wave.2").foregroundStyle(.secondary)
                                        .accessibilityLabel("再生中").help("再生中")
                                }
                            }
                        }.toggleStyle(.checkbox).help(app.id)
                    }
                    if results.isEmpty {
                        Text(filter.isEmpty ? "再生を始めてから更新してください" : "該当するアプリはありません")
                            .foregroundStyle(.secondary)
                    }
                }.padding(3)
            }.frame(height: 230)
            HStack {
                if studio.outputs != [.system] {
                    Text("\(studio.outputs.count) 個を選択").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("完了") { dismiss() }.disabled(studio.outputs.isEmpty).keyboardShortcut(.defaultAction)
            }
        }.padding(16).frame(width: 324)
    }
}

struct Sidebar: View {
    @ObservedObject var studio: Studio
    @State private var pickApps = false

    private var source: Binding<Source?> {
        Binding(get: { studio.wantsInsertion ? .mic : studio.source },
                set: { if let value = $0, !studio.busy { studio.source = value } })
    }

    var body: some View {
        VStack(spacing: 0) {
            List(selection: source) {
                Section("入力") {
                    ForEach(Source.allCases) { input in
                        Label(input.title, systemImage: input.icon).tag(input)
                    }
                    if studio.source != .playback || studio.wantsInsertion {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("入力デバイス").font(.callout).foregroundStyle(.secondary)
                            Picker("入力デバイス", selection: $studio.microphone) {
                                Text("システムのデフォルト").tag("")
                                if !studio.microphone.isEmpty && !studio.microphones.contains(where: { $0.id == studio.microphone }) {
                                    Text("未接続のマイク").tag(studio.microphone)
                                }
                                ForEach(studio.microphones) { mic in Text(mic.name).tag(mic.id) }
                            }.labelsHidden().pickerStyle(.menu).frame(maxWidth: .infinity)
                                .accessibilityLabel("入力デバイス")
                                .help(studio.microphones.first { $0.id == studio.microphone }?.name ?? "入力デバイスを選択")
                        }.padding(.vertical, 5).selectionDisabled()
                    }
                    if studio.source != .mic && !studio.wantsInsertion {
                        VStack(alignment: .leading, spacing: 7) {
                            Text("再生元").font(.callout).foregroundStyle(.secondary)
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
                            .accessibilityLabel("再生元、\(studio.outputName)")
                            .popover(isPresented: $pickApps) { ApplicationPicker(studio: studio) }
                            if studio.source == .meeting {
                                Text("通話のミュート中もマイクは有効です。")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }.padding(.vertical, 6).selectionDisabled()
                    }
                }
                Section("文字起こし") {
                    VStack(spacing: 12) {
                        Picker("言語", selection: $studio.language) {
                            ForEach(SpeechLanguage.allCases, id: \.self) { lang in
                                Text(lang.title).tag(lang)
                            }
                        }.pickerStyle(.menu).accessibilityLabel("言語")
                        Toggle("話者分離", isOn: $studio.diarize)
                            .toggleStyle(.switch).controlSize(.small)
                            .accessibilityLabel("話者分離").help("入力元ごとに最大8人を識別")
                        Toggle("録音を保存", isOn: Binding(
                            get: { studio.busy ? studio.recording : studio.keepAudio },
                            set: { enabled in
                                if enabled && studio.recordingFolder == nil { studio.chooseFolder() }
                                else { studio.keepAudio = enabled }
                            }
                        )).toggleStyle(.switch).controlSize(.small)
                            .accessibilityLabel("録音を保存").help("開始時から WAV に保存。⌘ を2回の音声入力は対象外")
                        if studio.keepAudio && (!studio.busy || studio.recording), let folder = studio.recordingFolder {
                            Button { studio.chooseFolder() } label: {
                                HStack {
                                    Image(systemName: "folder")
                                    Text(folder.lastPathComponent).lineLimit(1).truncationMode(.middle)
                                    Spacer(minLength: 0)
                                    Image(systemName: "chevron.right").imageScale(.small)
                                }
                            }.font(.callout).buttonStyle(.plain).foregroundStyle(.secondary)
                                .accessibilityLabel("録音の保存先、\(folder.lastPathComponent)")
                                .help("保存先を変更　\(folder.path)")
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .padding(.vertical, 5).selectionDisabled()
                }
            }
            .listStyle(.sidebar).disabled(studio.busy)
            HStack {
                SettingsLink {
                    Label("設定", systemImage: "gearshape")
                }.buttonStyle(.plain).help("設定（⌘,）")
                Spacer()
                if studio.insertion != .off {
                    if studio.commandReady {
                        SettingsLink { Text("音声入力　⌘ 2回") }.buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .help("ほかのアプリでマイク入力を開始・停止")
                            .accessibilityLabel("音声入力、Commandを2回。設定を開く")
                    } else if !studio.access {
                        Button("音声入力を許可…") { studio.enableInsertion() }
                            .help("アクセシビリティの許可が必要です")
                    } else {
                        Button("再登録") { studio.refreshAccess() }.help("音声入力のショートカットを再登録")
                    }
                }
            }.font(.callout).padding(.horizontal, 16).padding(.vertical, 14)
        }
        .navigationSplitViewColumnWidth(min: 192, ideal: 215, max: 280)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            studio.refreshAccess()
            studio.refreshMicrophones()
        }
    }
}

struct Preferences: View {
    @ObservedObject var studio: Studio
    @State private var models = false
    var body: some View {
        Form {
            Section {
                Picker("ほかのアプリに挿入", selection: $studio.insertion) {
                    ForEach(Insertion.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
                }.disabled(studio.busy)
                if studio.insertion != .off {
                    LabeledContent("開始・停止", value: "⌘ を2回")
                    if !studio.access {
                        Button("アクセシビリティを許可…") { studio.enableInsertion() }
                    } else if !studio.commandReady {
                        Button("ショートカットを再登録") { studio.refreshAccess() }
                    }
                }
            } header: { Text("音声入力") }
            Section("文字起こし") {
                Toggle("言いよどみを減らす", isOn: $studio.clean).disabled(studio.busy)
                LabeledContent("開始・停止", value: studio.shortcutReady ? "⌃⌥スペース" : "ショートカットを使用できません")
            }
            Section {
                Button("モデルとライセンス…") { models = true }
            }
        }
        .formStyle(.grouped).frame(width: 460, height: 386)
        .sheet(isPresented: $models) { ModelDetails(studio: studio) }
    }
}

private struct ModelDetails: View {
    @ObservedObject var studio: Studio
    @Environment(\.dismiss) private var dismiss
    @State private var document: String?
    @State private var content = ""

    private func license(_ title: String, _ file: String) -> some View {
        Button(title) {
            guard let root = Bundle.main.resourceURL else { return }
            content = (try? String(contentsOf: root.appendingPathComponent(file), encoding: .utf8))
                ?? "ライセンスを読み込めません。"
            document = title
        }.buttonStyle(.link)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let document {
                Button("戻る", systemImage: "chevron.left") { self.document = nil }
                    .buttonStyle(.link)
                Text(document).font(.headline)
                ScrollView {
                    Text(verbatim: content).font(.callout).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.id(document)
            } else {
                Text("モデルとライセンス").font(.headline)
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 14) {
                    GridRow {
                        Text("音声認識")
                        Text("Cohere Transcribe 2 (2B)")
                        license("Apache 2.0", "Licenses/LICENSE-Apache-2.txt")
                    }
                    GridRow {
                        Text("発話検出")
                        Text("Silero VAD 6.2")
                        license("MIT", "Licenses/LICENSE-silero.txt")
                    }
                    GridRow {
                        Text("話者分離")
                        Text("Nemotron 3 Diarization")
                        license("OpenMDW 1.1", "Licenses/LICENSE-nemotron.txt")
                    }
                    GridRow {
                        Text("実行環境")
                        Text(studio.backend.isEmpty ? "読み込み中" : studio.backend)
                    }
                }
                Divider()
                HStack(spacing: 16) {
                    license("DownEcho", "LICENSE")
                    license("transcribe.cpp", "Licenses/LICENSE-transcribe.txt")
                    license("ggml", "Licenses/LICENSE-ggml.txt")
                    license("モデルの出典", "Licenses/Models.txt")
                }
                HStack(spacing: 16) {
                    license("DownEcho NOTICE", "NOTICE")
                    license("Silero NOTICE", "Licenses/NOTICE-silero.txt")
                    license("Nemotron NOTICE", "Licenses/NOTICE-nemotron.txt")
                }.font(.callout)
            }
            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button("完了") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 530, height: document == nil ? 330 : 490)
    }
}
