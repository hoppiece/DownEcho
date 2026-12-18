import Foundation

extension Tests {
    static func checkModels() throws {
        let lock = try String(contentsOfFile: "Dependencies.lock", encoding: .utf8)
        let rows = lock.components(separatedBy: "\n").filter { $0.hasPrefix("model ") }
        let manifest = rows.joined(separator: "\n")
        let models = try ModelFile.manifest(manifest)
        try require(models.count == 3 && models.allSatisfy { $0.size > 0 },
                    "the distribution manifest covers all native model paths")
        for invalid in [manifest + "\n" + rows[0], rows.dropFirst().joined(separator: "\n"),
                        manifest.replacingOccurrences(of: ModelFile.asr, with: "../foreign"),
                        manifest.replacingOccurrences(of: "https:", with: "http:"),
                        manifest.replacingOccurrences(of: models[0].digest, with: "invalid"),
                        manifest.replacingOccurrences(of: String(models[0].size), with: "-1")] {
            if (try? ModelFile.manifest(invalid)) != nil { throw Problem("unsafe model manifest accepted") }
        }
        try require(ModelFile.allows(URL(string: "https://cas-bridge.xethub.hf.co/file")!) &&
                    ["http://huggingface.co", "https://huggingface.co.example.org", "file:///tmp/model",
                     "https://examplehf.co", "https://user@huggingface.co", "https://huggingface.co:80"].allSatisfy {
                        !ModelFile.allows(URL(string: $0)!)
                    }, "reject unsafe sources, redirects, duplicate models and incorrect size or hash formats")

        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let embedded = ModelStore(resources: root, support: root)
        try require(embedded.bundled && (try embedded.missing()).isEmpty,
                    "offline builds never request a download")
        let fixtureHash = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        let fixture = models.map { "model \($0.name) \(fixtureHash) \($0.source.absoluteString) 3" }.joined(separator: "\n")
        try fixture.write(to: embedded.manifest, atomically: true, encoding: .utf8)
        let store = ModelStore(resources: root, support: root)
        try fm.createDirectory(at: store.directory, withIntermediateDirectories: true)
        let missing = try store.missing()
        try require(!store.bundled && missing.count == models.count, "first launch checks local files before consent")
        let temp = root.appendingPathComponent("staging")
        for model in missing {
            try Data("abc".utf8).write(to: temp)
            try model.install(temp, in: store.directory)
        }
        try require(try store.missing().isEmpty, "a complete installation can be reused offline")
        for body in ["ab", "abd", "abcd"] {
            try Data(body.utf8).write(to: temp)
            if (try? missing[0].install(temp, in: store.directory)) != nil {
                throw Problem("bad download replaced a verified model")
            }
        }
        try require(try store.missing().isEmpty, "short, oversized and same-length corrupt downloads leave existing models intact")
        let target = store.directory.appendingPathComponent(missing[0].name)
        try Data("abd".utf8).write(to: target)
        try require(try store.missing() == [missing[0]], "only damaged files require repair")
        try fm.removeItem(at: target)
        try fm.createSymbolicLink(at: target, withDestinationURL: store.directory.appendingPathComponent(missing[1].name))
        try require(try store.missing() == [missing[0]], "never load a cached symlink even when its target matches")
    }
}
