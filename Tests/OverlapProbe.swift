import Foundation

// A diagnostic, not a diarization error rate. Use the separate waveform
// energies as an approximate reference before mixing the synthesized voices.
enum OverlapProbe {
    static func compare(_ a: [Float], _ b: [Float], directory: URL) throws {
        let sampleRate = 16_000
        let frame = sampleRate / 20
        var mixed = [Float]()
        var activity = [Int]()
        for overlap in 0...6 {
            let start = mixed.count
            let shift = max(0, a.count / frame - overlap * 20) * frame
            let length = max(a.count, shift + b.count) + sampleRate
            let frames = (length + frame - 1) / frame
            mixed += Array(repeating: 0, count: frames * frame)
            activity += Array(repeating: 0, count: frames)
            for (offset, voice) in [(start, a), (start + shift, b)] {
                for i in stride(from: 0, to: voice.count, by: frame) {
                    let part = voice[i..<min(i + frame, voice.count)]
                    for j in part.indices { mixed[offset+j] += 0.5 * voice[j] }
                    let power = part.reduce(Float(0)) { $0 + $1 * $1 } / Float(part.count)
                    if power >= 0.0001 { activity[(offset+i)/frame] += 1 }
                }
            }
        }
        let model = try Nemotron(directory: directory)
        let live = try model.identify(mixed, track: .system)
        for i in stride(from: 0, to: mixed.count, by: 8192) {
            _ = try model.appendFile(Array(mixed[i..<min(i + 8192, mixed.count)]))
        }
        try model.finish()
        let file = try model.fileTurns(for: Phrase(track: .file, start: 0, samples: mixed))
        let reference = activity.filter { $0 == 2 }.count
        guard reference > 0 else { throw Problem("Synthetic voices did not overlap") }
        for (mode, turns) in [("live", live), ("offline", file)] {
            var common = 0, detected = 0
            for (i, count) in activity.enumerated() {
                let ms = i * 50 + 25
                let speakers = Set(turns.filter { $0.start <= ms && ms < $0.end }.map(\.speaker))
                if speakers.count >= 2 {
                    detected += 1
                    if count == 2 { common += 1 }
                }
            }
            print("50 ms overlap frames (\(mode))  reference=\(reference) predicted=\(detected) intersection=\(common)")
        }
    }
}
