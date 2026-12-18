import Foundation
import AVFoundation

extension Tests {
    static func checkLiveSettings() throws {
        try require(StatusVisibility.always.showsIcon(busy: false) &&
                    !StatusVisibility.active.showsIcon(busy: false) &&
                    StatusVisibility.active.showsIcon(busy: true) &&
                    !StatusVisibility.never.showsIcon(busy: true), "menu bar visibility respects activity and user choice")
        let original = RecognitionOptions(clean: false, diarize: true, language: .auto)
        let changed = RecognitionOptions(clean: true, diarize: false, language: .en)
        let options = RecognitionPolicy(original)
        var first = Phrase(track: .system, start: 0, samples: [], preview: true)
        var mic = Phrase(track: .mic, start: 1, samples: [], preview: true)
        try require(options.resolve(first) == original, "preview takes a snapshot of recognition settings")
        options.update(changed)
        try require(options.resolve(mic) == changed && options.resolve(first) == original,
                    "overlapping sources pick up changes independently")
        mic.preview = false
        first.preview = false
        options.update(original)
        try require(options.resolve(mic) == changed && options.resolve(first) == original,
                    "finals keep the same recognition and speaker settings as their preview")
        options.update(changed)
        try require(options.resolve(Phrase(track: .system, start: 10, samples: [])) == changed,
                    "new utterances without previews pick up changes")
        var perf = Performance()
        perf.add(Throughput(audio: 4, duration: 0.5, characters: 12, draftDuration: 0.5, start: 2))
        perf.add(Throughput(audio: 4, duration: 0.5, characters: 18, draftDuration: 0.5, start: 0))
        try require(perf.total?.factor == 3 && perf.total?.charactersPerSecond == 15,
                    "overlapping sources count media time once and include draft inference")
        perf.add(Throughput(audio: 1, duration: 1, characters: 6, start: 3))
        perf.add(Throughput(audio: 2, duration: 1, characters: 4, start: 12))
        try require(perf.total?.factor == 2 && perf.total?.charactersPerSecond == 10,
                    "nested speech and silent gaps cannot inflate speed")
    }

    static func checkLiveReconfiguration(root: URL, engine: Decoder, ja: [Float], en: [Float]) throws {
        var done = false
        var output = [Line]()
        var issues = [String]()
        let run = try Pipeline(directory: root, decoder: engine, clean: false, tracks: [.system],
                               diarize: false, language: .ja) { event in
            switch event {
            case .lines(let rows): output += rows.filter { !$0.preview }
            case .failure(let message), .warning(let message): issues.append(message)
            case .done: done = true
            default: break
            }
        }
        run.startClock()
        var time = ProcessInfo.processInfo.systemUptime
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        func send(_ samples: [Float]) throws -> [Line] {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
            buffer.frameLength = buffer.frameCapacity
            samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
            let first = output.count
            time += Double(samples.count) / 16_000
            run.receive(.system, buffer: buffer, uptime: time)
            time += 1.2
            run.checkForPause(at: time)
            let deadline = Date().addingTimeInterval(45)
            while output.count == first && issues.isEmpty && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.03))
            }
            guard first < output.count, issues.isEmpty else { throw Problem("No result after settings change: \(issues)") }
            return Array(output[first...])
        }
        let before = try send(ja)
        run.updateRecognition(RecognitionOptions(clean: true, diarize: true, language: .en))
        let during = try send(en)
        run.updateRecognition(RecognitionOptions(clean: false, diarize: false, language: .ja))
        let after = try send(ja)
        run.stop()
        let deadline = Date().addingTimeInterval(30)
        while !done && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.03)) }
        try require(done && issues.isEmpty && before.first?.speakers == nil && after.first?.speakers == nil &&
                    during.contains { $0.speakers?.isEmpty == false } &&
                    before.map(\.text).joined().contains("日本語") && during.map(\.text).joined().contains("meeting") &&
                    after.map(\.text).joined().contains("日本語"), "live Japanese → English → Japanese, toggling speaker detection")
    }
}
