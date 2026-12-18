import Accelerate
import CSpeexDSP
import Foundation

struct MicrophoneOptions: Equatable {
    var echo = true
    var noise = false

    static func supportsEcho(_ tracks: Set<Track>) -> Bool {
        tracks.count == 2 && tracks.contains(.mic) && tracks.contains(where: \.isPlayback)
    }
}

// All state is local to a single live microphone route. Never process
// playback, imported files, or audio written to disk through this path.
final class MicrophoneProcessing {
    static let frame = 320
    private let reference: PlaybackReference?
    private let suppressNoise: Bool
    private var filter: SpeechFilter
    private var pending = [Float]()
    private var cursor: Int?
    private var outputStart = 0
    private var bufferedFrame = false

    static func make(_ options: MicrophoneOptions, tracks: Set<Track>) -> MicrophoneProcessing? {
        let echo = options.echo && MicrophoneOptions.supportsEcho(tracks)
        guard tracks.contains(.mic), echo || options.noise else { return nil }
        return MicrophoneProcessing(echo: echo, noise: options.noise)
    }

    init(echo: Bool, noise: Bool) {
        reference = echo ? PlaybackReference() : nil
        suppressNoise = noise
        filter = SpeechFilter(echo: echo, noise: noise)
    }

    func playback(_ samples: [Float], at seconds: Double) {
        reference?.append(samples, at: Int((seconds * 16_000).rounded()))
    }

    // Signal queue only. Keep sample timestamps, not callback times. Delay
    // the microphone a little to allow the playback callback to arrive.
    func receive(_ samples: [Float], at seconds: Double, end: Bool = false,
                 emit: ([Float], Double) throws -> Void) rethrows {
        let start = Int((seconds * 16_000).rounded())
        if let cursor, !samples.isEmpty, abs(start - cursor - pending.count) > 1 {
            try drain(emit: emit)
        }
        if cursor == nil { cursor = start; outputStart = start }
        pending += samples
        if end { try drain(emit: emit) }
        else { try process(final: false, emit: emit) }
    }

    func drain(emit: ([Float], Double) throws -> Void) rethrows {
        guard cursor != nil else { return }
        try process(final: true, emit: emit)
        pending.removeAll(keepingCapacity: true)
        cursor = nil
        bufferedFrame = false
        filter = SpeechFilter(echo: reference != nil, noise: suppressNoise)
    }

    private func process(final: Bool, emit: ([Float], Double) throws -> Void) rethrows {
        guard var time = cursor else { return }
        let frame = Self.frame
        let block = reference == nil ? frame : 8 * frame
        let wait = reference == nil ? 0 : 4 * frame
        let end = time + pending.count
        var consumed = 0
        var output = [Float]()
        while final ? time < end : time + block + wait <= end {
            let count = min(block, end - time)
            var audio = Array(pending[consumed..<consumed+count])
            let aligned = reference?.align(audio, at: time) == true
            if aligned { filter.resetEcho() }
            let padding = (frame - count % frame) % frame
            audio += repeatElement(0, count: padding)
            let render = !suppressNoise && reference?.lag == nil ? nil : reference?.samples(at: time, count: audio.count)
            let early = reference?.earlyResidual(audio, at: time)
            for i in stride(from: 0, to: audio.count, by: frame) {
                let range = i..<i+frame
                let processed = filter.run(audio[range], render: render?[range], early: early?[range])
                if bufferedFrame { output += processed }
                bufferedFrame = true
            }
            consumed += count
            time += count
        }
        if final && bufferedFrame {
            let silence = [Float](repeating: 0, count: frame)
            output += filter.run(silence[...], render: nil)
            output.removeLast(max(0, outputStart + output.count - end))
        }
        cursor = time
        pending.removeFirst(consumed)
        if !output.isEmpty {
            try emit(output, Double(outputStart) / 16_000)
            outputStart += output.count
        }
    }
}

private final class SpeechFilter {
    private let echo: OpaquePointer?
    private let tone: SustainedTone?
    private let noise: Bool
    private let preprocess: OpaquePointer
    private var previous = [Float]()
    private var useProcessedFrame = false
    private var echoTail = 0

    init(echo enabled: Bool, noise: Bool) {
        self.noise = noise
        tone = noise ? SustainedTone() : nil
        // 20 ms frames and a 120 ms adaptive echo path. AGC stays off.
        let size = Int32(MicrophoneProcessing.frame)
        echo = enabled ? speex_echo_state_init(size, 6 * size) : nil
        preprocess = speex_preprocess_state_init(size, 16_000)
        if let echo {
            var rate: Int32 = 16_000
            speex_echo_ctl(echo, SPEEX_ECHO_SET_SAMPLING_RATE, &rate)
            speex_preprocess_ctl(preprocess, SPEEX_PREPROCESS_SET_ECHO_STATE, UnsafeMutableRawPointer(echo))
        }
        set(SPEEX_PREPROCESS_SET_AGC, 0)
        set(SPEEX_PREPROCESS_SET_NOISE_SUPPRESS, noise ? -12 : 0)
        set(SPEEX_PREPROCESS_SET_ECHO_SUPPRESS, -36)
        set(SPEEX_PREPROCESS_SET_ECHO_SUPPRESS_ACTIVE, -8)
    }

    private func set(_ option: Int32, _ value: Int32) {
        var setting = value
        speex_preprocess_ctl(preprocess, option, &setting)
    }

    func resetEcho() {
        if let echo { speex_echo_state_reset(echo) }
        echoTail = 0
    }

    deinit {
        speex_preprocess_state_destroy(preprocess)
        if let echo { speex_echo_state_destroy(echo) }
    }

    func run(_ audio: ArraySlice<Float>, render: ArraySlice<Float>?, early: ArraySlice<Float>? = nil) -> [Float] {
        // No delay lock yet (e.g. headphones). Preserve the same one-frame
        // handoff as overlap-add, without running a canceller on silence.
        if render == nil && !noise && !useProcessedFrame && echoTail == 0 {
            let passthrough = previous
            previous = Array(audio)
            return passthrough
        }
        func int16(_ value: Float) -> Int16 {
            Int16(clamping: Int((min(1, max(-1, value)) * 32767).rounded()))
        }
        let mic = (tone?.filter(audio) ?? Array(audio)).map(int16)
        var result = mic
        if let echo, let render {
            if vDSP.sumOfSquares(render) > 1e-7 { echoTail = 7 }
            let far = render.map(int16)
            speex_echo_cancellation(echo, mic, far, &result)
        }
        // Always train the room model on the actual microphone signal.
        if let early, vDSP.sumOfSquares(early) < vDSP.sumOfSquares(result.map { Float($0) / 32767 }) {
            result = early.map(int16)
        }
        // Speex overlap-add returns the previous frame. Pair bypass audio
        // with that frame too, including the last partial frame at stop.
        speex_preprocess_run(preprocess, &result)
        defer {
            previous = Array(audio)
            useProcessedFrame = noise || echoTail > 0
            echoTail = max(0, echoTail - 1)
        }
        guard useProcessedFrame else { return previous }
        let processed = result.map { Float($0) / 32767 }
        if vDSP.sumOfSquares(processed) > vDSP.sumOfSquares(previous) * 1.5 { return previous }
        return processed
    }
}

// A narrow notch is for a persistent whistle on the recognition input.
// It cannot control a feedback loop on another computer or change the
// speaker output. Reject moving peaks, low frequencies and short beeps.
final class SustainedTone {
    private let transform = vDSP_DFT_zop_CreateSetup(nil, 512, .FORWARD)
    private let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized,
                                     count: 320, isHalfWindow: false)
    private var candidate: Float = 0
    private var hits = 0
    private var hold = 0
    private var center: Float = 0
    private var wet: Float = 0
    private var z1: Float = 0, z2: Float = 0

    deinit { if let transform { vDSP_DFT_DestroySetup(transform) } }

    private func peak(_ input: ArraySlice<Float>) -> Float? {
        guard let transform, vDSP.sumOfSquares(input) > 0.001 else { return nil }
        let real = vDSP.multiply(input, window) + [Float](repeating: 0, count: 192)
        let zeros = [Float](repeating: 0, count: 512)
        var r = zeros, i = zeros
        vDSP_DFT_Execute(transform, real, zeros, &r, &i)
        var power = [Float](repeating: 0, count: 256)
        for k in 1..<256 { power[k] = r[k]*r[k] + i[k]*i[k] }
        let k = Int(vDSP.indexOfMaximum(power).0)
        guard (20...192).contains(k),
              vDSP.sum(power[k-2...k+2]) > 0.78 * vDSP.sum(power) else { return nil }
        let a = log(max(power[k-1], 1e-12)), b = log(power[k]), c = log(max(power[k+1], 1e-12))
        let delta = 0.5 * (a - c) / min(-1e-6, a - 2*b + c)
        return (Float(k) + delta) * (16_000 / 512)
    }

    func filter(_ input: ArraySlice<Float>) -> [Float] {
        if let hz = peak(input) {
            if abs(candidate - hz) > 6 { hits = 0; candidate = hz }
            hits += 1
            candidate += (hz - candidate) * 0.2
            if hits >= 25 {
                if hold == 0 || abs(center - candidate) < 8 {
                    center = candidate
                    hold = 10
                }
            }
        } else { hits = 0 }
        guard hold > 0 || wet > 0 else { return Array(input) }
        // A single second-order notch, roughly 25 Hz bandwidth. Fade
        // changes across a frame instead of switching at a sample edge.
        let c = cos(2 * Float.pi * center / 16_000)
        let radius: Float = 0.995
        let rate: Float = hold > 0 ? 1/320 : -1/320
        hold = max(0, hold - 1)
        let result = input.map { x -> Float in
            let y = radius * x + z1
            z1 = 2 * c * radius * (y - x) + z2
            z2 = radius * (x - radius * y)
            wet = min(1, max(0, wet + rate))
            return x + wet * (y - x)
        }
        if wet < 0.0001 { wet = 0; z1 = 0; z2 = 0 }
        return result
    }
}
