import SwiftUI

extension TranslationTarget {
    var title: String {
        switch self {
        case .automatic: return L("日英自動")
        case .japanese: return L("日本語")
        case .english: return L("英語")
        }
    }
}

private func licenseURL() -> URL {
    let lang = AppLanguage.preference
    let japanese = lang == .ja || (lang == .system && Bundle.main.preferredLocalizations.first == "ja")
    return URL(string: "https://plamo.preferredai.jp/info/plamo-community-license-" + (japanese ? "ja" : "en"))!
}

struct TranslationSwitch: View {
    @ObservedObject var translation: Translation

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { translation.enabled }, set: { on in
                if on { translation.prepare(enable: true) } else { translation.disable() }
            })) {
                Text(L("翻訳（実験的）"))
            }
            .toggleStyle(.switch).controlSize(.small)
            .disabled(translation.phase == .checking || translation.phase == .downloading)
            if translation.enabled {
                Picker(L("翻訳先"), selection: Binding(get: { translation.target }, set: translation.changeTarget)) {
                    ForEach(TranslationTarget.allCases, id: \.self) { Text($0.title).tag($0) }
                }.pickerStyle(.menu)
            } else if translation.phase == .checking {
                ProgressView(L("モデルを確認中…")).controlSize(.small)
            }
            if let error = translation.error, translation.phase != .failed {
                Text(error).foregroundStyle(.secondary).font(.caption).fixedSize(horizontal: false, vertical: true)
            }
        }
        .sheet(isPresented: $translation.showSetup) { TranslationSetup(translation: translation) }
    }
}

struct TranslationSettings: View {
    @ObservedObject var translation: Translation
    @State private var open = false
    var body: some View {
        Button(L("翻訳モデル…")) {
            open = true
            translation.prepare(enable: false)
        }
        .disabled(translation.showSetup || translation.phase == .checking || translation.phase == .downloading)
        .sheet(isPresented: $open) { TranslationSetup(translation: translation) }
    }
}

private struct TranslationSetup: View {
    @ObservedObject var translation: Translation
    @Environment(\.dismiss) private var dismiss
    @State private var agreed = false

    private func size(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("PLaMo 3 Translate").font(.title2.weight(.semibold))
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 7) {
                GridRow { Text(L("途中の翻訳")); Text("0.8B · Q4_K_M"); Text(size(TranslationModels.draft.size)) }
                GridRow { Text(L("確定した翻訳")); Text("2B · Q4_K_M"); Text(size(TranslationModels.final.size)) }
            }.monospacedDigit()
            Divider()
            Link(L("PLaMo コミュニティライセンス ↗"), destination: licenseURL())
            switch translation.phase {
            case .checking:
                ProgressView(L("モデルを確認中…")).controlSize(.small)
            case .downloading:
                ProgressView(value: Double(translation.received), total: Double(max(1, translation.size)))
                Text("\(size(translation.received)) / \(size(translation.size))").monospacedDigit()
            case .ready:
                Label(L("ダウンロード済み"), systemImage: "checkmark.circle")
            default:
                Text(L("Hugging Face から取得し、このMacで翻訳します。商用利用には条件があります。"))
                    .fixedSize(horizontal: false, vertical: true)
                if let error = translation.error {
                    Text(error).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if !translation.consented {
                    Toggle(L("ライセンスに同意する"), isOn: $agreed).toggleStyle(.checkbox)
                }
            }
            HStack {
                Text("Built with PLaMo").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if translation.phase == .ready {
                    Button(L("完了")) { dismiss() }.keyboardShortcut(.defaultAction)
                } else {
                    Button(L("キャンセル")) { translation.cancelSetup(); dismiss() }.keyboardShortcut(.cancelAction)
                    if translation.phase == .consent || translation.phase == .failed {
                        Button(translation.size > 0 ? L("ダウンロード（%@）", size(translation.size)) : L("再試行")) {
                            translation.install()
                        }.disabled(!agreed && !translation.consented).keyboardShortcut(.defaultAction)
                    }
                }
            }
        }
        .padding(24).frame(width: 450)
        .interactiveDismissDisabled(translation.phase != .ready)
        .onDisappear { if translation.phase != .ready { translation.cancelSetup() } }
    }
}
