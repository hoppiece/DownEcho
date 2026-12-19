import Foundation
import class HaasCoreML.HaasTranscriber
import enum HaasCoreML.HaasError

enum ASRModel: String, CaseIterable {
    case cohere, haas
    var title: String { self == .haas ? "Haas-ja 1.5 β" : "Cohere 2" }
    func language(_ preferred: SpeechLanguage) -> SpeechLanguage { self == .haas ? .ja : preferred }
}

// Optional FP16 model. Neither the first-run installer nor the app bundle includes it.
enum HaasModels {
    struct Incomplete: LocalizedError {
        let files: [ModelFile]
        var errorDescription: String? { L("Haas のモデルを再ダウンロードしてください。") }
    }

    static let revision = "d94a9ea278fe0b23d2e4fcc3c4d5e11d547ee061"
    static let folder = "Haas-ja-v1.5-fp16"
    static let directory = URL.applicationSupportDirectory.appendingPathComponent("DownEcho/" + folder, isDirectory: true)
    static let files = [
        file("encoder.mlpackage/Manifest.json", 617,
             "2fdbb8a16fbdd4e4784342cb1e449ecc98b0f4fa7f3d9b66039597a2305b2d95"),
        file("config.json", 916,
             "49a2d989a6e4175513d5714c42ea52c493e2527f946227c92415b1d968b27841"),
        file("mel_window.f32", 1_600,
             "6a66c2c694505b41b8987c4885a618e1a32612b43a4935a208a3c9c956b22d02"),
        file("vocab.json", 23_661,
             "156c91933e9297a962ace483cf6a82af744e973c68ed6087b9b283ea0ed5c0d0"),
        file("mel_filterbank.f32", 131_584,
             "eb5cf9eb93b8038062ebc849b14ec85098abe1c915bc22262be8ad336bcf563a"),
        file("tokenizer.json", 405_686,
             "84b89b105a1fad5df41331da14326f3edb80ecb9970a9bda5f1892b5c278a832"),
        file("encoder.mlpackage/Data/com.apple.CoreML/model.mlmodel", 4_270_166,
             "d19a17a376bfe932cb9667c9bdeda18fd4c4456f271e476f70c021e78a987309"),
        file("decoder.bin", 25_019_004,
             "204b6001f3b2e7b7bd0e1092f74b2ce65eac72ba6fb7016ea93a9c59aa74a02a"),
        file("encoder.mlpackage/Data/com.apple.CoreML/weights/weight.bin", 1_268_065_344,
             "90a686077c009938e203f5c48f3b6889a4b8922805c7f08adc184f615783c4d1"),
    ]

    private static func file(_ path: String, _ size: Int64, _ digest: String) -> ModelFile {
        let url = URL(string: "https://huggingface.co/third-intelligence/Haas-ja-v1.5-CoreML/resolve/\(revision)/\(folder)/\(path)")!
        return ModelFile(name: path, digest: digest, source: url, size: size)
    }

    static func prepareDownload() async throws -> [ModelFile] { try missing(create: true) }

    // The package has nested paths. Refuse symlinked directories before reading
    // or installing any files. Individual files are opened with O_NOFOLLOW.
    static func missing(in root: URL = directory, create: Bool = false) throws -> [ModelFile] {
        let fm = FileManager.default
        let directories = ["", "encoder.mlpackage", "encoder.mlpackage/Data",
                           "encoder.mlpackage/Data/com.apple.CoreML", "encoder.mlpackage/Data/com.apple.CoreML/weights"]
        if create {
            try fm.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        for path in directories {
            let url = path.isEmpty ? root : root.appendingPathComponent(path)
            var st = stat()
            if lstat(url.path, &st) != 0 {
                guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                if create {
                    try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                }
            } else if st.st_mode & S_IFMT != S_IFDIR {
                throw Problem(L("Haas のモデルフォルダを確認してください。"))
            }
        }
        return try files.filter { try !$0.matches(root.appendingPathComponent($0.name)) }
    }
}

// Called exclusively on the serial loader and inference queues. Keep Core ML's
// async work off the blocking caller and out of the main actor.
private final class AsyncResult<Value>: @unchecked Sendable {
    private let ready = DispatchSemaphore(value: 0)
    private var result: Result<Value, Error>?

    func wait(_ operation: @escaping () async throws -> Value) throws -> Value {
        Task.detached(priority: .userInitiated) { [self] in
            do { result = .success(try await operation()) }
            catch let error as HaasError { result = .failure(Problem(error.description)) }
            catch { result = .failure(error) }
            ready.signal()
        }
        ready.wait()
        return try result!.get()
    }
}

final class HaasEngine {
    private let model: HaasTranscriber

    init(directory: URL) throws {
        let missing = try HaasModels.missing(in: directory)
        guard missing.isEmpty else { throw HaasModels.Incomplete(files: missing) }
        model = try AsyncResult().wait {
            let asr = try await Self.load(directory)
            do {
                try await Self.prepare(asr)
                return asr
            } catch HaasError.loadFailed {
                // A stale compiled cache must not force a fresh download.
                // Retry exactly once using the verified source package.
                let fresh = try await Self.load(directory, rebuild: true)
                try await Self.prepare(fresh)
                return fresh
            }
        }
    }

    private static func load(_ directory: URL, rebuild: Bool = false) async throws -> HaasTranscriber {
        try await HaasTranscriber.load(directory: directory, computeUnits: .cpuAndGPU,
                                       cacheRevision: HaasModels.revision, rebuild: rebuild)
    }

    // Each Core ML window holds its own weights. Pad short turns to the
    // smallest window covering even the segmenter's longest utterance.
    static func window(hop: Int, sizes: [Int]) -> Int? {
        guard hop > 0 else { return nil }
        let frames = Segmenter.limitFrames * 512 / hop
        return sizes.first { $0 >= frames }
    }

    private static func prepare(_ asr: HaasTranscriber) async throws {
        guard let size = window(hop: asr.config.mel.hop, sizes: asr.config.windows) else {
            throw Problem(L("Haas のモデルを再ダウンロードしてください。"))
        }
        try await asr.prepare(windows: [size])
    }

    func decode(_ pcm: [Float], clean: Bool, timing: Bool) throws -> Recognition {
        try AsyncResult().wait { [model] in
            var words: [TimedWord] = []
            let emit: (String, Int, Int) -> Void = { text, start, end in
                words.append(TimedWord(text: text, start: start, end: end))
            }
            let text = try await model.transcribe(pcm, mode: clean ? "intended" : "verbatim",
                                                  onEmission: timing ? emit : nil)
            return Recognition(text: text, words: words)
        }
    }
}
