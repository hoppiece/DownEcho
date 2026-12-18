import SwiftUI

// The capture window and global shortcuts are installed only after verification.
struct ModelSetup: View {
    @ObservedObject var studio: Studio
    @State private var pending: [ModelFile] = []
    @State private var problem: String?
    @State private var bytes: Int64 = 0
    @State private var transfer: UUID?
    @State private var checkID = UUID()
    @State private var checking = true

    private var total: Int64 { pending.reduce(0) { $0 + $1.size } }
    private func size(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    var body: some View {
        VStack(spacing: 16) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 80, height: 80)
            if checking {
                ProgressView(L("モデルを確認中…")).controlSize(.small)
            } else {
                Text(L("音声認識モデル")).font(.title2.weight(.semibold))
                if !pending.isEmpty {
                    Text(L("Hugging Face から %@ をダウンロードします。以後はオフラインで文字起こしできます。", size(total)))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let problem {
                    Text(problem).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if transfer != nil {
                    ProgressView(value: Double(bytes), total: Double(total))
                    Text("\(size(bytes)) / \(size(total))").monospacedDigit().foregroundStyle(.secondary)
                    Button(L("キャンセル")) { transfer = nil; recheck() }
                } else if pending.isEmpty {
                    Button(L("再試行")) { recheck() }
                } else {
                    HStack {
                        Button(L("DownEcho を終了")) { NSApp.terminate(nil) }
                        Button(L("ダウンロード")) {
                            problem = nil
                            bytes = 0
                            transfer = UUID()
                        }.buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .multilineTextAlignment(.center)
        .frame(width: 370)
        .frame(minWidth: 640, maxWidth: .infinity, minHeight: 450, maxHeight: .infinity)
        .task(id: checkID) {
            do {
                let files = try await studio.models.inspect()
                try Task.checkCancellation()
                pending = files
                if files.isEmpty { studio.modelsReady = true }
                else { checking = false }
            } catch {
                guard !Task.isCancelled else { return }
                problem = error.localizedDescription
                checking = false
            }
        }
        .task(id: transfer) {
            guard let token = transfer else { return }
            do {
                try await ModelDownloader(directory: studio.models.directory).download(pending) { count in
                    Task { @MainActor in
                        if transfer == token { bytes = max(bytes, count) }
                    }
                }
                try Task.checkCancellation()
                studio.modelsReady = true
            } catch {
                guard !Task.isCancelled, transfer == token else { return }
                problem = L("ダウンロードできませんでした。%@", error.localizedDescription)
                transfer = nil
                recheck()
            }
        }
        .onDisappear { transfer = nil }
    }

    private func recheck() {
        checking = true
        pending = []
        checkID = UUID()
    }
}
