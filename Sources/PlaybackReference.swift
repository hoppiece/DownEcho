import Accelerate
import Foundation

// Signal queue only. Compare the two original inputs, never the mono WAV.
// A coincident timestamp or a similar transcript is not evidence of leakage.
final class PlaybackReference {
    private static let rate = 16_000
    private static let window = 1024
    private var pcm = [Float]()
    private var origin = 0

    // A single reference is meaningful for system audio or one selected app.
    // Recreate it on a route change so no samples cross an input boundary.
    static func forInputs(_ tracks: Set<Track>) -> PlaybackReference? {
        tracks.count == 2 && tracks.contains(.mic) && tracks.contains(where: \.isPlayback)
            ? PlaybackReference() : nil
    }

    func append(_ samples: [Float], at time: Double) {
        let start = Int((time * Double(Self.rate)).rounded())
        if abs(start - origin - pcm.count) > 1 {
            pcm.removeAll(keepingCapacity: true)
            origin = start
        }
        pcm += samples
        // Longest live segment is under 15 s. Trim in blocks, not on every callback.
        if pcm.count > 20 * Self.rate {
            let trim = pcm.count - 17 * Self.rate
            pcm.removeFirst(trim)
            origin += trim
        }
    }

    // Find the acoustic delay on the strongest 64 ms. Allow either callback
    // to arrive first. Verify the same delay throughout the microphone phrase,
    // keeping the entire phrase if any active window fails the match.
    func matches(_ phrase: Phrase) -> Bool {
        let n = Self.window
        let mic = phrase.samples
        guard phrase.track == .mic, mic.count >= 5 * n, pcm.count >= n else { return false }
        let start = Int((phrase.start * Double(Self.rate)).rounded()) - origin
        guard start >= -Self.rate / 3, start + mic.count <= pcm.count + Self.rate / 3 else { return false }

        var blocks = [(offset: Int, power: Float)]()
        for i in stride(from: 0, through: mic.count - n, by: n / 2) {
            let power = vDSP.sumOfSquares(mic[i..<i+n])
            blocks.append((i, power))
        }
        guard let peak = blocks.max(by: { $0.power < $1.power }), peak.power > 1e-7 else { return false }
        let at = start + peak.offset
        let low = max(0, at - Self.rate / 4), high = min(pcm.count - n, at + Self.rate / 8)
        guard low <= high else { return false }
        var dots = [Float](repeating: 0, count: high - low + 1)
        pcm.withUnsafeBufferPointer { reference in
            mic.withUnsafeBufferPointer { samples in
                vDSP_conv(reference.baseAddress! + low, 1, samples.baseAddress! + peak.offset, 1,
                          &dots, 1, vDSP_Length(high - low + 1), vDSP_Length(n))
            }
        }
        var energy = Double(vDSP.sumOfSquares(pcm[low..<low+n]))
        var score: Float = 0
        var delay = 0
        for i in low...high {
            if i > low {
                energy += Double(pcm[i+n-1] * pcm[i+n-1]) - Double(pcm[i-1] * pcm[i-1])
            }
            guard energy > 1e-7 else { continue }
            let value = dots[i-low] / sqrt(Float(energy) * peak.power)
            if abs(value) > abs(score) { score = value; delay = i - at }
        }
        guard abs(score) >= 0.82 else { return false }

        var count = 0
        var total: Float = 0
        for (i, power) in blocks where power >= peak.power * 0.0008 {
            let offset = start + i + delay
            guard offset >= 0, offset+n <= pcm.count else { return false }
            var best: Float = 0, bestIndex = offset
            // Small sample-clock differences accumulate during a long turn.
            let drift = 1 + abs(i - peak.offset) / 8000
            for j in max(0, offset-drift)...min(pcm.count-n, offset+drift) {
                let reference = pcm[j..<j+n]
                let ref = vDSP.sumOfSquares(reference)
                guard ref > 1e-8 else { continue }
                let dot = vDSP.dot(mic[i..<i+n], reference)
                let similarity = (score > 0 ? dot : -dot) / sqrt(power * ref)
                if similarity > best { best = similarity; bestIndex = j }
            }
            guard best >= 0.82 else { return false }
            // Check consonants and low-level voice under a loud vowel.
            // A high raw correlation can be dominated by the lowest frequencies.
            let aligned = max(0, bestIndex - 1)...min(pcm.count - n, bestIndex + 1)
            guard aligned.contains(where: { j in
                var x: Float = 0, y: Float = 0, xy: Float = 0
                for k in 1..<n {
                    let a = mic[i+k] - mic[i+k-1]
                    let b = pcm[j+k] - pcm[j+k-1]
                    x += a*a
                    y += b*b
                    xy += a*b
                }
                return (score > 0 ? xy : -xy) > 0.75 * sqrt(x*y)
            }) else { return false }
            count += 1
            total += best
        }
        return count >= 8 && total >= 0.93 * Float(count)
    }
}
