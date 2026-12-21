import AVFoundation
import Darwin

enum PrivateOutput {
    // Create with owner-only access from the first byte. Keep an existing
    // export intact until the new file is complete on the same volume.
    static func create(_ url: URL) throws -> FileHandle {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    static func save(_ text: String, to url: URL) throws {
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        let handle = try create(tmp)
        do {
            try handle.write(contentsOf: Data(text.utf8))
            try handle.close()
            guard Darwin.rename(tmp.path, url.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
    }
}

// Work on the serialized signal queue, never inside Core Audio callbacks.
// Keep only the last two seconds in memory to align interleaved device
// callbacks. Every track uses the same 16 kHz time base as its Segmenter.
final class Recording {
    private static let rate = 16_000
    private static let block = 4096
    private let url: URL
    private var file: AVAudioFile?
    private let buffer: AVAudioPCMBuffer
    private var blocks = [Int: [Float]]()
    private var written = 0
    private var end = 0

    init(folder: URL) throws {
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let stem = "DownEcho " + stamp.string(from: Date())
        var url = folder.appendingPathComponent(stem + ".wav")
        if FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent(stem + " " + UUID().uuidString.prefix(6) + ".wav")
        }
        self.url = url
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Self.rate,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
        ]
        // Reserve a fresh name. Never replace an existing recording.
        try PrivateOutput.create(url).close()
        do {
            let output = try AVAudioFile(forWriting: url, settings: settings)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            guard let pcm = AVAudioPCMBuffer(pcmFormat: output.processingFormat, frameCapacity: UInt32(Self.block))
            else { throw Problem(L("録音用のメモリが不足しています。")) }
            buffer = pcm
            file = output
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    deinit {
        // The device might have failed to open after we prepared the writer.
        if let file {
            file.close()
            if written == 0 { try? FileManager.default.removeItem(at: url) }
        }
    }

    func failure(_ error: Error) -> String {
        let message = L("録音を停止しました。%@", error.localizedDescription)
        guard written > 0 else { return message }
        return message + L("\n途中までの録音が残っています。\n") + url.path
    }

    func append(_ samples: [Float], at seconds: Double) throws {
        guard !samples.isEmpty else { return }
        let start = max(0, Int((seconds * Double(Self.rate)).rounded()))
        guard start >= written else { throw Problem(L("入力間の遅延が大きいため、録音の同期が取れません。")) }
        var index = 0
        while index < samples.count {
            let frame = start + index
            let offset = frame % Self.block
            let n = min(Self.block - offset, samples.count - index)
            let key = frame / Self.block
            var chunk = blocks.removeValue(forKey: key) ?? Array(repeating: Float.zero, count: Self.block)
            for i in 0..<n { chunk[offset + i] += samples[index + i] }
            blocks[key] = chunk
            index += n
        }
        end = max(end, start + samples.count)
        try flush(until: (start - 2 * Self.rate) / Self.block * Self.block)
    }

    private func flush(until limit: Int) throws {
        guard let file, let dst = buffer.floatChannelData?[0] else { throw Problem(L("録音先に書き込めません。")) }
        while written < limit {
            let count = min(Self.block, limit - written)
            if let chunk = blocks.removeValue(forKey: written / Self.block) {
                for i in 0..<count { dst[i] = min(1, max(-1, chunk[i])) }
            } else {
                dst.update(repeating: 0, count: count)
            }
            buffer.frameLength = UInt32(count)
            try file.write(from: buffer)
            written += count
        }
    }

    func finish(duration: Double) throws -> URL? {
        guard end > 0 else { return nil }
        try flush(until: max(end, Int((duration * Double(Self.rate)).rounded())))
        file?.close()
        file = nil
        return url
    }
}

// A document can contain separate recording sessions, unrecorded passages
// and imported audio. Store only time ranges here, never a copy of the text.
struct MediaClip: Identifiable {
    // Probe actual frames before replacing an open document. A valid container
    // or a nonzero reported duration alone does not guarantee decodable audio.
    static func checkedDuration(_ url: URL) throws -> Double {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let invalid = Problem(L("音声のあるファイルを開いてください。"))
        guard file.length > 0, format.sampleRate.isFinite, format.sampleRate > 0,
              let probe = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024) else { throw invalid }
        try file.read(into: probe)
        guard probe.frameLength > 0 else { throw invalid }
        return Double(file.length) / format.sampleRate
    }

    struct Cue: Equatable {
        let id: UUID
        let start: Double
        let end: Double
    }
    let id: UUID
    let url: URL
    let origin: Double
    let cues: [Cue]
    private let maxCueLength: Double

    init(id: UUID, url: URL, origin: Double, rows: [Line]) {
        self.id = id
        self.url = url
        self.origin = origin
        cues = rows.filter { !$0.preview && $0.session == id }.map {
            Cue(id: $0.id, start: max(0, $0.start - origin), end: $0.end - origin)
        }
        maxCueLength = cues.reduce(0) { max($0, $1.end - $1.start) }
    }

    func active(at time: Double) -> [Cue] {
        // Find the last possible start, then check overlapping tracks.
        var lo = 0, hi = cues.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if cues[mid].start <= time { lo = mid + 1 } else { hi = mid }
        }
        var active = [Cue]()
        while lo > 0 {
            lo -= 1
            let cue = cues[lo]
            if cue.start < time - maxCueLength { break }
            if cue.end > time { active.append(cue) }
        }
        return active
    }
}

struct TailFollow {
    var enabled = true

    // Appending a row or rewrapping the current preview can move the bottom
    // hundreds of points. Only deliberate scrolling away should unpin it.
    mutating func update(distance: Double, userMoved: Bool) {
        if distance <= 18 { enabled = true }
        else if userMoved { enabled = false }
    }
}
