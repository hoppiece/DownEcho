import Foundation
import CommonCrypto

struct ModelFile: Equatable {
    let name: String
    let digest: String
    let source: URL
    let size: Int64

    static let asr = "cohere-transcribe-2.0-Q8_0.gguf"
    static let speakers = "Nemotron-3-Diarization-BF16.gguf"
    static let vad = "silero-vad-v6.2-F32.gguf"

    static func manifest(_ text: String) throws -> [Self] {
        let invalid = Problem(L("モデルの一覧を読み込めません。DownEcho を再インストールしてください。"))
        var expected: Set = [asr, speakers, vad]
        let models = try text.split(whereSeparator: \.isNewline).map { line -> Self in
            let f = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard f.count == 5, f[0] == "model", expected.remove(f[1]) != nil,
                  f[2].count == 64, f[2].allSatisfy(\.isHexDigit),
                  let url = URL(string: f[3]), allows(url), url.host == "huggingface.co",
                  url.lastPathComponent == f[1], url.pathComponents.count == 6,
                  url.pathComponents[3] == "resolve", url.pathComponents[4].count == 40,
                  url.pathComponents[4].allSatisfy(\.isHexDigit),
                  let bytes = Int64(f[4]), (1...4_000_000_000).contains(bytes) else { throw invalid }
            return Self(name: f[1], digest: f[2], source: url, size: bytes)
        }
        guard expected.isEmpty else { throw invalid }
        return models
    }

    static func allows(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host, url.user == nil, url.password == nil,
              url.port == nil || url.port == 443 else { return false }
        return host == "huggingface.co" || host.hasSuffix(".huggingface.co") || host.hasSuffix(".hf.co")
    }

    // Never pass unverified files in Application Support to the native GGUF reader.
    func matches(_ url: URL) throws -> Bool {
        try verifiedHandle(url) != nil
    }

    // Pass this same read-only descriptor to the translation service. Never
    // reopen a pathname between verification and inference.
    func verifiedHandle(_ url: URL) throws -> FileHandle? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == size else { return nil }
        var hash = CC_SHA256_CTX()
        CC_SHA256_Init(&hash)
        var count: Int64 = 0
        while let data = try file.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            count += Int64(data.count)
            guard count <= size else { return nil }
            _ = data.withUnsafeBytes { CC_SHA256_Update(&hash, $0.baseAddress, CC_LONG(data.count)) }
        }
        var bytes = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        CC_SHA256_Final(&bytes, &hash)
        guard count == size, bytes.map({ String(format: "%02x", $0) }).joined() == digest else { return nil }
        try file.seek(toOffset: 0)
        return file
    }

    func install(_ temporary: URL, in directory: URL) throws {
        guard try matches(temporary) else { throw Problem(L("モデルの検証に失敗しました。もう一度ダウンロードしてください。")) }
        let file = directory.appendingPathComponent(name)
        try Task.checkCancellation()
        // URLSession and Application Support can reside on different volumes.
        if rename(temporary.path, file.path) == 0 { return }
        guard errno == EXDEV else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let staging = directory.appendingPathComponent(UUID().uuidString + ".part")
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.copyItem(at: temporary, to: staging)
        try Task.checkCancellation()
        guard rename(staging.path, file.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

struct ModelStore {
    let manifest: URL
    let directory: URL
    let bundled: Bool

    init(resources: URL, support: URL) {
        manifest = resources.appendingPathComponent("Models.lock")
        bundled = !FileManager.default.fileExists(atPath: manifest.path)
        directory = bundled ? resources.appendingPathComponent("Models") :
            support.appendingPathComponent("DownEcho/Models", isDirectory: true)
    }

    // Run the multi-gigabyte hash pass off the main actor.
    func inspect() async throws -> [ModelFile] { try missing() }

    func missing() throws -> [ModelFile] {
        if bundled { return [] }
        let models = try ModelFile.manifest(String(contentsOf: manifest, encoding: .utf8))
        return try models.filter { try !$0.matches(directory.appendingPathComponent($0.name)) }
    }

}

struct ModelDownloader {
    let directory: URL

    func download(_ models: [ModelFile], progress: @escaping @Sendable (Int64) -> Void) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        var done: Int64 = 0
        for model in models {
            try Task.checkCancellation()
            let transfer = ModelTransfer(model, base: done, progress: progress)
            let client = URLSession(configuration: config, delegate: transfer, delegateQueue: nil)
            defer { client.invalidateAndCancel() }
            let task = client.downloadTask(with: model.source)
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    // Serialize startup with didComplete, even if cancelled before resume.
                    client.delegateQueue.addOperation {
                        transfer.start(task, in: directory, completion: continuation)
                    }
                }
            } onCancel: {
                task.cancel()
            }
            try Task.checkCancellation()
            done += model.size
            progress(done)
        }
    }
}

private final class ModelTransfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let model: ModelFile
    let base: Int64
    let progress: @Sendable (Int64) -> Void

    init(_ model: ModelFile, base: Int64, progress: @escaping @Sendable (Int64) -> Void) {
        self.model = model
        self.base = base
        self.progress = progress
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, ModelFile.allows(url) else { completionHandler(nil); return }
        completionHandler(URLRequest(url: url))
    }

    // Callbacks are serialized on the session's delegate queue. The temporary
    // URL is only valid inside didFinishDownloadingTo. Always resume once.
    private var destination: URL?
    private var completion: CheckedContinuation<Void, Error>?
    private var result: Result<Void, Error>?

    func start(_ task: URLSessionDownloadTask, in directory: URL, completion: CheckedContinuation<Void, Error>) {
        guard task.state == .suspended else { completion.resume(throwing: CancellationError()); return }
        self.destination = directory
        self.completion = completion
        task.resume()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten bytes: Int64, totalBytesExpectedToWrite expected: Int64) {
        guard bytes <= model.size, expected < 0 || expected == model.size else { downloadTask.cancel(); return }
        if bytes >> 20 != (bytes - bytesWritten) >> 20 { progress(base + bytes) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        result = Result {
            guard let http = downloadTask.response as? HTTPURLResponse, http.statusCode == 200,
                  let url = http.url, ModelFile.allows(url), let destination else { throw URLError(.badServerResponse) }
            try model.install(location, in: destination)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        completion?.resume(with: result ?? .failure(error ?? URLError(.cannotLoadFromNetwork)))
        completion = nil
    }
}
