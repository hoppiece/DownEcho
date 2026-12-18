import Foundation

// PFN weights are never part of Dependencies.lock or the first-run installer.
enum TranslationModels {
    static let draft = file("0.8", revision: "437115d67f543bcf630eac1cdc0735f8cdee4b2e",
                            size: 573_126_848,
                            sha: "70891ec70dc7ab4205745a38307867c2881b99239f20327927633abfe4bc9ec6")
    static let final = file("2", revision: "784723518cc5a92bdca184a79b4b9934c9543b2d",
                            size: 1_807_203_040,
                            sha: "1ffd9073afcc70e35ccc942428aa2b73d7aa2b9ea779bf504b775369e0276c13")
    static let all = [draft, final]
    static let key = "plamoConsent"
    static let receipt = "plamo-community-license/2026-11-17/" + all.map(\.digest).joined(separator: "/")
    static let store = ModelDownloader(directory: URL.applicationSupportDirectory
        .appendingPathComponent("DownEcho/Translation", isDirectory: true))

    private static func file(_ sizeB: String, revision: String, size: Int64, sha: String) -> ModelFile {
        let base = "plamo-3-translate-\(sizeB)b"
        let name = "\(base)-Q4_K_M.gguf"
        let url = URL(string: "https://huggingface.co/pfnet/\(base)-GGUF/resolve/\(revision)/\(name)?download=true")!
        return ModelFile(name: name, digest: sha, source: url, size: size)
    }

    static func missing(in directory: URL = store.directory) async throws -> [ModelFile] {
        try all.filter { try !$0.matches(directory.appendingPathComponent($0.name)) }
    }
}

struct TranslationWeights {
    let draft: FileHandle
    let final: FileHandle

    static func open(_ directory: URL = TranslationModels.store.directory) async throws -> Self? {
        func load(_ file: ModelFile) throws -> FileHandle? {
            try file.verifiedHandle(directory.appendingPathComponent(file.name))
        }
        guard let a = try load(TranslationModels.draft), let b = try load(TranslationModels.final) else { return nil }
        return Self(draft: a, final: b)
    }
}
