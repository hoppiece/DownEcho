import Foundation
import Accelerate

extension Tests {
    static func checkPlaybackReference() throws {
        let app = Track.app(id: "test", name: "Call")
        let options = MicrophoneOptions()
        try require(MicrophoneOptions.supportsEcho([.mic, .system]) &&
                    MicrophoneOptions.supportsEcho([.mic, app]) &&
                    !MicrophoneOptions.supportsEcho([.mic]) &&
                    !MicrophoneOptions.supportsEcho([.mic, .file]) &&
                    !MicrophoneOptions.supportsEcho([.mic, app, .app(id: "other", name: "Music")]) &&
                    !MicrophoneOptions.supportsEcho([.system, app]),
                    "settings and processing require one mic and a single playback reference")
        try require(MicrophoneProcessing.make(options, tracks: [.mic]) == nil &&
                    MicrophoneProcessing.make(options, tracks: [.system]) == nil &&
                    MicrophoneProcessing.make(options, tracks: [.mic, .file]) == nil &&
                    MicrophoneProcessing.make(options, tracks: [.mic, app]) != nil &&
                    MicrophoneProcessing.make(options, tracks: [.mic, app, .system]) == nil &&
                    MicrophoneProcessing.make(.init(echo: false), tracks: [.mic, app]) == nil &&
                    MicrophoneProcessing.make(.init(noise: true), tracks: [.mic]) != nil,
                    "process the mic only when selected and with at most one echo reference")
        var seed: UInt32 = 42
        func noise() -> Float {
            seed = 1664525 &* seed &+ 1013904223
            return Float(Int32(bitPattern: seed)) / Float(Int32.max) * 0.15
        }
        let count = 96_173
        let far = (0..<count).map { _ in noise() }
        let local = far.map { _ in noise() }
        func run(_ mic: [Float], playback: [Float]? = nil, skew: Double = 0, noise: Bool = false) throws -> [Float] {
            let processor = MicrophoneProcessing(echo: playback != nil, noise: noise)
            var output = [Float]()
            var aligned = true
            func emit(_ block: [Float], _ t: Double) {
                aligned = aligned && abs((t - 5) * 16_000 - Double(output.count)) < 0.01
                output += block
            }
            for i in stride(from: 0, to: mic.count, by: 487) {
                let range = i..<min(i+487, mic.count)
                let start = 5 + Double(i) / 16_000
                if let playback { processor.playback(Array(playback[range]), at: start+skew) }
                processor.receive(Array(mic[range]), at: start, emit: emit)
            }
            processor.drain(emit: emit)
            processor.drain(emit: emit)
            try require(aligned && output.count == mic.count && output.allSatisfy(\.isFinite),
                        "preserve sample count and media clock, including a partial frame and repeated drain")
            return output
        }
        let burst = MicrophoneProcessing(echo: true, noise: false)
        burst.playback(far, at: 3)
        var all = [Float]()
        burst.receive(far, at: 3.05, end: true) { block, _ in all += block }
        try require(all.count == far.count && vDSP.sumOfSquares(all) < 0.005 * vDSP.sumOfSquares(far),
                    "a multi-second callback keeps its leading reference samples")
        let unrelated = try run(local, playback: far)
        try require(unrelated == local, "no delay lock leaves independent mic samples unchanged")
        let leak = far.map { $0 * -0.24 }
        let silent = [Float](repeating: 0, count: count)
        let micOnly = try run(local, playback: silent)
        try require(micOnly == local, "silent playback bypasses DSP without shifting the mic clock")
        // The first active block follows a bypassed block. Its first output
        // frame still belongs to the local speaker, including the last sample.
        let cut = 16 * 8 * MicrophoneProcessing.frame
        let render = Array(silent[..<cut] + far[cut...])
        let captured = Array(local[..<cut] + leak[cut...])
        let switched = try run(captured, playback: render)
        try require(switched[..<cut] == local[..<cut] &&
                    vDSP.sumOfSquares(switched[cut...]) < 0.01 * vDSP.sumOfSquares(leak[cut...]),
                    "starting playback after bypass preserves the full reply and cancels the new echo")
        for skew in [-0.073, 0.04] {
            let cancelled = try run(leak, playback: far, skew: skew)
            try require(vDSP.sumOfSquares(cancelled) < 0.01 * vDSP.sumOfSquares(leak),
                        "cancel inverted digital leakage across either callback ordering")
        }

        var mixture = leak
        let reply = 46_000..<49_200
        for i in reply { mixture[i] += local[i] * 0.12 }
        let result = try run(mixture, playback: far)
        let gain = vDSP.dot(result[reply], local[reply]) / vDSP.sumOfSquares(local[reply])
        try require(gain > 0.06 && gain < 0.18, "a quiet 200 ms reply survives simultaneous playback")

        let p = MicrophoneProcessing(echo: true, noise: false)
        var emitted = [Double]()
        for second in [5.0, 10.0] {
            p.receive([0.1, -0.1], at: second) { _, t in emitted.append(t) }
        }
        p.drain { _, t in emitted.append(t) }
        try require(emitted == [5,10], "a mic interruption flushes pending audio before restarting the sample clock")

        let whistle = (0..<32_000).map { 0.1 * sin(Float($0) * (2 * Float.pi * 1517 / 16_000)) }
        let reduced = try run(whistle, noise: true)
        try require(vDSP.sumOfSquares(reduced.suffix(16_000)) < 0.01 * vDSP.sumOfSquares(whistle.suffix(16_000)),
                    "attenuate a sustained high-frequency tone")
        let detector = SustainedTone()
        for offset in stride(from: 0, to: 6400, by: 320) {
            let block = whistle[offset..<offset+320]
            guard detector.filter(block) == Array(block) else { throw Problem("notched a short beep") }
        }
        let filtered = try run(local, noise: true)
        try require(vDSP.sumOfSquares(filtered.suffix(16_000)) < 0.5 * vDSP.sumOfSquares(local.suffix(16_000)),
                    "reduce stationary noise when enabled")
    }
}
