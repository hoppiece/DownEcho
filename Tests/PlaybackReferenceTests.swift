import Foundation

extension Tests {
    static func checkPlaybackReference() throws {
        let app = Track.app(id: "test", name: "Call")
        try require(PlaybackReference.forInputs([.mic]) == nil && PlaybackReference.forInputs([.system]) == nil &&
                    PlaybackReference.forInputs([.mic, .file]) == nil && PlaybackReference.forInputs([.mic, app]) != nil &&
                    PlaybackReference.forInputs([.mic, app, .system]) == nil,
                    "only one isolated playback reference paired with the microphone can suppress duplicates")
        let reference = PlaybackReference.forInputs([.mic, .system])!
        var seed: UInt32 = 42
        func noise() -> Float {
            seed = 1664525 &* seed &+ 1013904223
            return Float(Int32(bitPattern: seed)) / Float(Int32.max)
        }
        let stream = (0..<400_000).map { _ in noise() }
        for index in stride(from: 0, to: stream.count, by: 3200) {
            reference.append(Array(stream[index..<index+3200]), at: Double(index) / 16_000)
        }
        let signal = stream[320_000..<352_000].map { $0 * -0.16 }
        func match(_ samples: [Float], at time: Double = 20.075, track: Track = .mic) -> Bool {
            reference.matches(Phrase(track: track, start: time, samples: samples))
        }
        try require(match(signal) && match(signal, at: 19.96),
                    "attenuated inverted playback matches across callback skew and rolling buffer trimming")
        try require(!match(signal, at: 19.4) && !match(signal, track: .system) &&
                    !match(Array(signal.prefix(3000))) && !match(Array(repeating: 0, count: 16000)),
                    "keep stale, unrelated, very short or silent inputs")
        var overlap = signal
        for i in 8000..<11200 { overlap[i] += noise() * 0.2 }
        try require(!match(overlap) && !match(signal.map { _ in noise() }),
                    "a short independent reply inside a matching phrase protects the entire microphone cue")
        reference.append(Array(stream.prefix(16000)), at: 30)
        try require(!match(signal), "suspended playback cannot match a previous device epoch")
    }
}
