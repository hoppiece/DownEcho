import Foundation
import AVFoundation

extension Tests {
    static func checkInputSwitch() throws {
        let app = Track.app(id: "test", name: "Test")
        try require(InputSelection().tracks == [.system, .mic] &&
                    InputSelection(source: .playback, outputs: [app]).tracks == [app] &&
                    InputSelection(source: .mic).tracks == [.mic] &&
                    !InputSelection(outputs: [app, .system]).valid &&
                    !InputSelection(outputs: []).valid, "exclusive playback choices and default meeting input")
        try require(InputSelection(source: .mic).hasSameRoute(as: InputSelection(source: .mic, outputs: [app])) &&
                    InputSelection(source: .playback).hasSameRoute(as: InputSelection(source: .playback, microphone: "usb")) &&
                    !InputSelection().hasSameRoute(as: InputSelection(microphone: "usb")) &&
                    !InputSelection().hasSameRoute(as: InputSelection(outputs: [app])),
                    "only changes to active devices start a new capture route")
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1)!
        buffer.frameLength = 1
        var callbacks = [() -> Void](), interrupts = [() -> Void]()
        var opened = [Track](), closed = [Int](), delivered = [Int]()
        var interruptions = 0
        let routes = Inputs { track, uid, send, interrupt in
            if uid == "missing" { throw Problem("missing") }
            let i = opened.count
            opened.append(track)
            callbacks.append { send(track, buffer, Double(i)) }
            interrupts.append(interrupt)
            callbacks[i]() // Newly staged devices cannot send before commit.
            return { closed.append(i) }
        }
        func switchTo(_ tracks: [Track], _ mic: String = "", fail: Bool = false) throws {
            try routes.replace(tracks, microphone: mic, sink: { _, _, id in delivered.append(Int(id)) },
                               interrupted: { interruptions += 1 }) { _, _ in
                if fail { throw Problem("staging") }
                return { delivered.append(-1) }
            }
        }
        try switchTo([.system, .mic])
        callbacks[0]()
        try switchTo([.mic])
        callbacks[0]()
        callbacks[1]()
        try require(delivered == [-1, 0, -1, 1] && opened.count == 2 && closed == [0],
                    "retained mic stays open and removed playback cannot send")
        do { try switchTo([app, .mic], "missing") } catch {}
        do { try switchTo([.system, .mic], fail: true) } catch {}
        callbacks[1]()
        callbacks[2]()
        callbacks[3]()
        try require(delivered == [-1, 0, -1, 1, 1] && closed == [0, 2, 3],
                    "failed device or VAD setup preserves current source and discards staged devices")
        try switchTo([app, .mic], "external")
        callbacks[1]()
        callbacks[4]()
        callbacks[5]()
        interrupts[1]()
        interrupts[5]()
        try require(delivered.suffix(3) == [-1, 4, 5] && interruptions == 1,
                    "replaced mic cannot deliver late samples or interrupt its successor")
        try switchTo([.system])
        callbacks[0]()
        callbacks[6]()
        routes.stop()
        callbacks[6]()
        try require(delivered.suffix(2) == [-1, 6] && closed.sorted() == Array(0...6),
                    "reselected track accepts only the latest device until stop")
    }

    static func checkSwitchRecording(root: URL, engine: Decoder, ja: [Float], en: [Float]) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        var rows = [Line](), issues = [String](), urls = [URL]()
        var done = false
        let run = try Pipeline(directory: root, decoder: engine, clean: false, tracks: [.mic],
                               diarize: true, language: .auto, recordingFolder: folder) { event in
            switch event {
            case .lines(let group): rows += group.filter { !$0.preview }
            case .warning(let message), .recordingIssue(let message), .failure(let message): issues.append(message)
            case .recorded(let url): urls.append(url)
            case .done: done = true
            default: break
            }
        }
        run.startClock()
        let start = ProcessInfo.processInfo.systemUptime
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        func feed(_ track: Track, _ samples: [Float], at seconds: Double) {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
            buffer.frameLength = buffer.frameCapacity
            samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
            run.receive(track, buffer: buffer, uptime: start + seconds + Double(samples.count) / 16_000)
        }
        let app = Track.app(id: "test", name: "Call")
        let boundary = ja.count / 2
        feed(.mic, Array(ja[..<boundary]), at: 0)
        try run.prepareSwitch(removing: [], adding: [.system])()
        let cut = min(ja.count, boundary + 1500)
        feed(.mic, Array(ja[boundary..<cut]), at: Double(boundary) / 16_000)
        // Flush held audio while the current mic phrase is still open.
        run.updateMicrophone(.init(echo: false))
        feed(.mic, Array(ja[cut...]), at: Double(cut) / 16_000)
        let t1 = Double(ja.count) / 16000 + 0.5
        try run.prepareSwitch(removing: [.mic], adding: [])()
        feed(.system, en, at: t1)
        let t2 = t1 + Double(en.count) / 16000 + 0.5
        try run.prepareSwitch(removing: [.system], adding: [app])()
        feed(app, ja, at: t2)
        run.stop()
        let deadline = Date().addingTimeInterval(60)
        while !done && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.03)) }
        try require(done && issues.isEmpty && urls.count == 1, "live switches keep one WAV and finish cleanly")
        func words(_ track: Track) -> String { rows.filter { $0.track == track }.map(\.text).joined() }
        try require(words(.mic).contains("日本語") && words(.system).contains("meeting") && words(app).contains("日本語"),
                    "mic → meeting → Mac → app retains speech and commits retiring sources")
        let wav = try AVAudioFile(forReading: urls[0])
        let duration = Double(wav.length) / wav.processingFormat.sampleRate
        let srt = Transcript.render(rows, subtitle: true)
        let reopened = try Subtitles.parse(srt, duration: duration, session: UUID(), origin: 0)
        try require(abs(duration - t2 - Double(ja.count) / 16000) < 0.05 &&
                    rows.first(where: { $0.track == app }).map { $0.start >= t2 - 0.05 } == true &&
                    reopened.rows.count == rows.count, "switched WAV and SRT share the original timeline")
    }
}
