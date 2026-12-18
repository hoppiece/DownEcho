import Accelerate
import Foundation

// A tap and a microphone have different device and callback delays. Pin
// their correspondence on speech, then let the adaptive filter track the
// acoustic path. All offsets here are in the signal queue's 16 kHz clock.
final class PlaybackReference {
    private var pcm = [Float]()
    private var origin = 0
    private(set) var lag: Int?

    func reset() {
        pcm.removeAll(keepingCapacity: true)
        lag = nil
    }

    func append(_ samples: [Float], at start: Int) {
        guard !samples.isEmpty else { return }
        if pcm.isEmpty || abs(start - origin - pcm.count) > 1 {
            reset()
            origin = start
        }
        pcm += samples
        // Keep the complete latest callback when Core Audio batches
        // several seconds before the paired mic callback. Bound even this
        // case to one segment plus the alignment history.
        let history = 32_000 + min(samples.count, 16 * 16_000)
        if pcm.count > history + 16_000 {
            let trim = pcm.count - history
            pcm.removeFirst(trim)
            origin += trim
        }
    }

    // Positive delay means the microphone trails the tap. Negative delays
    // are possible when the tap's first callback arrived later.
    func align(_ mic: [Float], at start: Int) -> Bool {
        let n = 1024
        guard mic.count >= n, pcm.count >= n else { return false }
        var peak: Float = 0
        var index = 0
        for i in stride(from: 0, through: mic.count - n, by: n / 2) {
            let power = vDSP.sumOfSquares(mic[i..<i+n])
            if power > peak { peak = power; index = i }
        }
        guard peak > 0.00001 else { return false }
        let at = start + index - origin
        let low = max(0, at - 4000), high = min(pcm.count - n, at + 2000)
        guard low <= high, vDSP.sumOfSquares(pcm[low..<high+n]) > 1e-6 else { return false }
        var dots = [Float](repeating: 0, count: high - low + 1)
        pcm.withUnsafeBufferPointer { reference in
            mic.withUnsafeBufferPointer { samples in
                vDSP_conv(reference.baseAddress! + low, 1, samples.baseAddress! + index, 1,
                          &dots, 1, vDSP_Length(high - low + 1), vDSP_Length(n))
            }
        }
        var energy = Double(vDSP.sumOfSquares(pcm[low..<low+n]))
        var score: Float = 0
        var candidate = 0
        for i in low...high {
            if i > low {
                energy += Double(pcm[i+n-1] * pcm[i+n-1]) - Double(pcm[i-1] * pcm[i-1])
            }
            guard energy > 1e-6 else { continue }
            let value = abs(dots[i-low]) / sqrt(Float(energy) * peak)
            if value > score { score = value; candidate = at - i }
        }
        guard score >= 0.55, lag.map({ abs($0 - candidate) > 128 }) ?? true else { return false }
        // Validate over the entire block before moving the delay. A
        // coincident vowel during double talk must not move a working filter.
        let offset = start - origin - candidate
        let a = max(0, -offset), b = min(mic.count, pcm.count - offset)
        guard b - a >= n else { return false }
        let x = pcm[offset+a..<offset+b], y = mic[a..<b]
        let norm = sqrt(vDSP.sumOfSquares(x) * vDSP.sumOfSquares(y))
        guard norm > 1e-6, abs(vDSP.dot(x, y)) >= 0.40 * norm else { return false }
        lag = candidate
        return true
    }

    func samples(at start: Int, count: Int, lead: Int = 160) -> [Float] {
        var result = [Float](repeating: 0, count: count)
        guard let lag else { return result }
        // Send the tap 10 ms ahead of the estimated direct path. This
        // leaves room for drift and early reflections in the causal filter.
        let offset = start - origin - lag + lead
        let a = max(0, -offset), b = min(count, pcm.count - offset)
        if a < b { result.replaceSubrange(a..<b, with: pcm[offset+a..<offset+b]) }
        return result
    }

    // A cold adaptive filter can leak the first words. For a strongly
    // correlated block, fit a few early reflections with orthogonal
    // matching pursuit. Keep the residual, never discard a microphone
    // utterance. Diffuse paths and double talk normally fail these checks.
    func earlyResidual(_ mic: [Float], at start: Int) -> [Float]? {
        let n = mic.count, span = 1024, before = 32
        guard lag != nil, n >= 1024 else { return nil }
        let x = samples(at: start - span, count: n + span + before, lead: 0)
        let energy = vDSP.sumOfSquares(mic)
        let direct = x[span..<span+n]
        guard energy > 1e-7, abs(vDSP.dot(mic, direct)) > 0.75 * sqrt(energy * vDSP.sumOfSquares(direct))
        else { return nil }

        // Pre-emphasis reduces ambiguity between adjacent vowel periods.
        func whiten(_ a: [Float]) -> [Float] {
            vDSP.add(multiplication: (a.dropLast(), -0.90), a.dropFirst())
        }
        let reference = whiten(x)
        var error = whiten(mic)
        let original = vDSP.sumOfSquares(error)
        var residual = mic
        var basis = [(white: [Float], raw: [Float])]()
        for _ in 0..<6 {
            var dots = [Float](repeating: 0, count: span + before + 1)
            let count = vDSP_Length(dots.count)
            vDSP_conv(reference, 1, error, 1, &dots, 1, count, vDSP_Length(n - 1))
            let index = Int(vDSP.indexOfMaximumMagnitude(dots).0)
            var w = Array(reference[index..<index+n-1])
            var r = Array(x[index..<index+n])
            for column in basis {
                let projection = -vDSP.dot(w, column.white)
                w = vDSP.add(multiplication: (column.white, projection), w)
                r = vDSP.add(multiplication: (column.raw, projection), r)
            }
            let norm = sqrt(vDSP.sumOfSquares(w))
            guard norm > 1e-6 else { break }
            w = vDSP.divide(w, norm)
            r = vDSP.divide(r, norm)
            let gain = vDSP.dot(error, w)
            guard gain * gain > 0.075 * vDSP.sumOfSquares(error) else { break }
            basis.append((w, r))
            residual = vDSP.add(multiplication: (r, -gain), residual)
            error = vDSP.add(multiplication: (w, -gain), error)
            if vDSP.sumOfSquares(error) < original * 1e-8 { break }
        }
        guard vDSP.sumOfSquares(error) < original * 0.04,
              vDSP.sumOfSquares(residual) < energy * 0.04 else { return nil }
        return residual
    }
}
