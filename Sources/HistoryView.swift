import SwiftUI

struct HistorySection: View {
    @ObservedObject var studio: Studio
    @State private var entries = [HistoryEntry]()
    @State private var search = ""
    @State private var loaded = false
    @State private var failed = false

    private var matches: [HistoryEntry] {
        search.isEmpty ? entries : entries.filter { $0.title.localizedStandardContains(search) }
    }

    var body: some View {
        Section {
            if !entries.isEmpty {
                TextField(L("タイトルで検索"), text: $search)
                    .textFieldStyle(.roundedBorder).selectionDisabled()
            }
            if failed {
                Text(L("一部の履歴を読み込めません。")).font(.caption).foregroundStyle(.secondary)
            }
            if !loaded {
                ProgressView().controlSize(.small)
            } else if matches.isEmpty {
                Text(entries.isEmpty ? L("保存した履歴はありません") : L("該当する履歴はありません"))
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(matches) { entry in
                    row(entry)
                        .listRowInsets(EdgeInsets(top: 1, leading: 0, bottom: 1, trailing: 0))
                        .selectionDisabled()
                }
            }
        } header: {
            HStack {
                Text(L("履歴"))
                Spacer()
                Button(L("履歴に保存"), systemImage: "tray.and.arrow.down") { studio.saveToHistory() }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                    .help(L("履歴に保存") + "  ⌘S")
                    .disabled(!studio.canSaveHistory)
            }
        }
        .task(id: studio.historyRevision) {
            let store = studio.history
            let result = await Task.detached(priority: .userInitiated) { try? store.list() }.value
            guard !Task.isCancelled else { return }
            loaded = true
            failed = result == nil || result?.unreadable != 0
            entries = result?.entries ?? []
            if entries.isEmpty { search = "" }
        }
    }

    @ViewBuilder private func actions(_ entry: HistoryEntry) -> some View {
        Button(L("名前を変更…")) { studio.renameHistory(entry) }
        Divider()
        Button(L("履歴から削除…"), role: .destructive) { studio.removeHistory(entry) }
    }

    private func row(_ entry: HistoryEntry) -> some View {
        let current = studio.historyEntry?.id == entry.id
        return HStack(spacing: 5) {
            Button { studio.openHistory(entry) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.title).lineLimit(1).fontWeight(current ? .semibold : .regular)
                    HStack(spacing: 5) {
                        Text(entry.modified, format: .dateTime.year(.twoDigits).month(.twoDigits).day(.twoDigits))
                        Spacer(minLength: 1)
                        if entry.recordings > 0 {
                            Image(systemName: "waveform").accessibilityLabel(L("音声あり"))
                        }
                        Text(Transcript.clock(entry.elapsed)).monospacedDigit()
                    }
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(entry.title)
            .accessibilityAddTraits(current ? .isSelected : [])
            .disabled(studio.busy || !studio.readyForASR)
            Menu { actions(entry) } label: {
                Image(systemName: "ellipsis").frame(width: 16, height: 24)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel(L("履歴の操作")).disabled(studio.busy)
        }
        .padding(.horizontal, 9).padding(.vertical, 7)
        .background(current ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contextMenu { if !studio.busy { actions(entry) } }
    }
}
