import Foundation

extension Tests {
    static func checkHaasModels() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let dir = root.appendingPathComponent(HaasModels.folder)
        let files = HaasModels.files
        try require(HaasEngine.window(hop: 160, sizes: [512, 1008, 2000, 3008]) == 2000 &&
                    HaasEngine.window(hop: 160, sizes: [512, 1008]) == nil &&
                    HaasEngine.window(hop: 0, sizes: [2000]) == nil,
                    "one warmed encoder covers all VAD segment lengths and rejects incompatible shapes")
        try require(ASRModel.allCases.count == 2 && SpeechLanguage.allCases.allSatisfy {
            ASRModel.haas.language($0) == .ja && ASRModel.cohere.language($0) == $0
        }, "Japanese-only selection leaves the Cohere preference intact")
        try require(files.count == 9 && Set(files.map(\.name)).count == files.count && files.allSatisfy {
            ModelFile.allows($0.source) && $0.source.host == "huggingface.co" &&
                $0.source.pathComponents[4] == HaasModels.revision && HaasModels.revision.count == 40 && $0.source.pathComponents[4].allSatisfy(\.isHexDigit) &&
                $0.source.path.hasSuffix("/" + HaasModels.folder + "/" + $0.name) &&
                !$0.name.contains("..") && !$0.name.hasPrefix("/") &&
                $0.digest.count == 64 && $0.digest.allSatisfy(\.isHexDigit) && $0.size > 0
        }, "all required Haas files have distinct safe paths, a pinned revision, size and SHA-256")
        try require(try HaasModels.missing(in: dir) == files && !fm.fileExists(atPath: dir.path),
                    "checking optional weights makes no directory and starts no transfer")
        let missing = try HaasModels.missing(in: dir, create: true)
        try require(missing == files && files.allSatisfy {
            fm.fileExists(atPath: dir.appendingPathComponent($0.name).deletingLastPathComponent().path)
        }, "create the nested Core ML package only after opting in")
        let path = "encoder.mlpackage/Data/com.apple.CoreML/weights/weight.bin"
        let test = ModelFile(name: path,
                             digest: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
                             source: files[0].source, size: 3)
        let tmp = root.appendingPathComponent("temporary")
        try Data("abc".utf8).write(to: tmp)
        try test.install(tmp, in: dir)
        try require(try test.matches(dir.appendingPathComponent(path)), "install a verified nested weight atomically")
        do {
            _ = try Decoder(directory: root, model: .haas, haasDirectory: dir)
            throw Problem("loaded an incomplete model")
        } catch let failure as HaasModels.Incomplete {
            try require(failure.files == files, "reject incomplete Core ML data before parsing or compiling it")
        }
        let package = dir.appendingPathComponent("encoder.mlpackage")
        try fm.removeItem(at: package)
        try fm.createSymbolicLink(at: package, withDestinationURL: root)
        try require((try? HaasModels.missing(in: dir, create: true)) == nil &&
                    !fm.fileExists(atPath: root.appendingPathComponent("Data").path),
                    "never install through a symlinked package directory")
    }

    static func checkHaasInference(_ samples: [Float], root: URL, directory: URL) throws {
        let engine = try Decoder(directory: root, model: .haas, haasDirectory: directory)
        defer { engine.close() }
        let phrase = Phrase(track: .file, start: 0, samples: samples)
        var review = PhraseReview()
        var draft = phrase
        draft.preview = true
        let early = try engine.recognize(draft, clean: false, language: .ja, timing: false, review: &review)
        let final = try engine.recognize(phrase, clean: false, language: .ja, timing: true, review: &review)
        guard let early, let final else { throw Problem("missing Haas result") }
        try require(engine.backend == "Core ML" && early.words.isEmpty && early.text == final.text &&
                    final.text.contains("会議") && final.words.count > 5, "Haas draft and timed final preserve Japanese speech")
        try require(zip(final.words, final.words.dropFirst()).allSatisfy { $0.end <= $1.start } &&
                    final.words.allSatisfy { $0.start >= 0 && $0.end > $0.start && $0.end <= samples.count / 16 },
                    "Haas emission times are ordered inside the utterance")
        let clean = try engine.decode(samples, clean: true, language: .ja, timing: false)
        try require(clean.text.contains("会議"), "Haas intended style also returns the meeting phrase")
        engine.close()
        try require((try? engine.decode(samples, clean: false, language: .ja, timing: false)) == nil,
                    "closed Haas decoder cannot silently switch to Cohere")
    }
}
