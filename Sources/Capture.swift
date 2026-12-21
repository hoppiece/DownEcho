import AVFoundation
import CoreAudio
import AppKit

struct Microphone: Identifiable, Equatable {
    let id: String     // Core Audio UID survives replugging. Device IDs do not.
    let name: String
    let deviceID: AudioObjectID

    static func discover() throws -> [Self] {
        try AudioHardwareSystem.shared.devices.compactMap { device -> Self? in
            guard (try? device.isAlive) == true, (try? device.isHidden) != true,
                  (try? device.inputStreamConfiguration.contains { $0.mNumberChannels > 0 }) == true,
                  let uid = try? device.uid, !uid.isEmpty, let name = try? device.name else { return nil }
            return Self(id: uid, name: name, deviceID: device.id)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func resolve(_ uid: String, in devices: [Self]) throws -> AudioObjectID? {
        if uid.isEmpty { return nil }
        guard let selected = devices.first(where: { $0.id == uid }) else {
            throw Problem(L("選択したマイクが見つかりません。接続するか、入力デバイスを変更してください。"))
        }
        return selected.deviceID
    }

    static func select(_ id: AudioObjectID, on node: AVAudioInputNode) throws {
        guard let unit = node.audioUnit else { throw Problem(L("マイクを設定できません。")) }
        var requested = id
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let property = kAudioOutputUnitProperty_CurrentDevice
        let status = AudioUnitSetProperty(unit, property, kAudioUnitScope_Global, 0, &requested, size)
        var actual = AudioObjectID(kAudioObjectUnknown)
        guard status == noErr,
              AudioUnitGetProperty(unit, property, kAudioUnitScope_Global, 0, &actual, &size) == noErr,
              actual == id else { throw Problem(L("選択したマイクを使用できません。入力デバイスを確認してください。")) }
    }
}

// Attach one listener for the lifetime of the sidebar's model.
final class MicrophoneMonitor {
    private var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private let block: AudioObjectPropertyListenerBlock
    private let system = AudioObjectID(kAudioObjectSystemObject)
    init(_ changed: @escaping () -> Void) {
        block = { _, _ in changed() }
        AudioObjectAddPropertyListenerBlock(system, &address, .main, block)
    }
    deinit { AudioObjectRemovePropertyListenerBlock(system, &address, .main, block) }
}

struct PlaybackApp: Identifiable, Hashable {
    let id: String
    let name: String
    var processes: [AudioObjectID]
    var playing: Bool
    var track: Track { .app(id: id, name: name) }

    // A Chromium audio service may be a nested Helper.app. Resolve its
    // enclosing application directory, never match by a loose name prefix.
    static func enclosing(_ url: URL) -> URL? {
        var path = url
        var result: URL?
        while path.path.count > 1 {
            if path.pathExtension == "app" { result = path }
            path.deleteLastPathComponent()
        }
        return result
    }

    static func discover() throws -> [PlaybackApp] {
        var result = [String: PlaybackApp]()
        var bundleIDs = [URL: String]()
        for process in try AudioHardwareSystem.shared.processes {
            guard let pid = try? process.pid, pid > 0, pid != getpid() else { continue }
            let app = NSRunningApplication(processIdentifier: pid)
            let reported = try? process.bundleID
            let fromURL = (app?.bundleURL ?? app?.executableURL).flatMap(enclosing)
            // Core Audio often exposes Chromium's helper with just the bundle
            // ID. Resolve the exact parent only if macOS recognizes the ID.
            let helperParent: URL? = fromURL == nil ? (reported ?? app?.bundleIdentifier).flatMap { id in
                guard let suffix = id.range(of: ".helper", options: [.caseInsensitive, .backwards]),
                      suffix.upperBound == id.endIndex || id[suffix.upperBound] == "." else { return nil }
                let parentID = String(id[..<suffix.lowerBound])
                return NSWorkspace.shared.urlForApplication(withBundleIdentifier: parentID)
            } : nil
            let outer = fromURL ?? helperParent
            if let outer, bundleIDs[outer] == nil { bundleIDs[outer] = Bundle(url: outer)?.bundleIdentifier }
            let bundle = outer.flatMap { bundleIDs[$0] } ?? reported ?? app?.bundleIdentifier
            let key = (bundle?.isEmpty == false ? bundle : nil) ?? "pid-\(pid)"
            let name = outer.map { $0.deletingPathExtension().lastPathComponent }
                ?? app?.localizedName ?? key
            let playing = (try? process.isRunningOutput) == true
            var group = result[key] ?? PlaybackApp(id: key, name: name, processes: [], playing: false)
            group.playing = group.playing || playing
            group.processes.append(process.id)
            result[key] = group
        }
        return result.values.sorted { a,b in
            if a.playing != b.playing { return a.playing }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    static func ids(for track: Track, in apps: [PlaybackApp]) throws -> [AudioObjectID]? {
        if track == .system { return nil }
        guard case let .app(key, name) = track else { throw Problem(L("音声ソースが不正です。")) }
        guard let app = apps.first(where: { $0.id == key }), !app.processes.isEmpty else {
            throw Problem(L("%@ の音声が見つかりません。音声を再生して一覧を更新してください。", name))
        }
        return app.processes
    }
}

enum Source: String, CaseIterable, Identifiable {
    case mic, playback, meeting
    var id: Self { self }
    var tracks: [Track] {
        switch self {
        case .mic: return [.mic]
        case .playback: return [.system]
        case .meeting: return [.system, .mic]
        }
    }
    var title: String {
        switch self {
        case .mic: return L("マイク")
        case .playback: return L("Mac の音声")
        case .meeting: return L("マイク ＋ Mac")
        }
    }
    var icon: String {
        switch self {
        case .mic: return "mic.fill"
        case .playback: return "speaker.wave.2.fill"
        case .meeting: return "person.2.fill"
        }
    }
}

// Input buffers belong to the audio subsystem and expire when the callback
// returns. Copy the samples here, and perform all conversion outside the callback.
func ownedBuffer(_ list: UnsafePointer<AudioBufferList>, format: AVAudioFormat) -> AVAudioPCMBuffer? {
    let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
    let stride = format.streamDescription.pointee.mBytesPerFrame
    guard let input = inputs.first, stride > 0, input.mDataByteSize >= stride else { return nil }
    let frames = input.mDataByteSize / stride
    guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
    copy.frameLength = frames
    let outputs = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
    guard inputs.count == outputs.count else { return nil }
    for (src, dst) in zip(inputs, outputs) {
        guard let from = src.mData, let to = dst.mData, src.mDataByteSize >= dst.mDataByteSize else { return nil }
        memcpy(to, from, Int(dst.mDataByteSize))
    }
    return copy
}

final class Resampler {
    private let target = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
    private var converter: AVAudioConverter?
    private var scratch: AVAudioPCMBuffer?

    func convert(_ buffer: AVAudioPCMBuffer) throws -> [Float] {
        if converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: target)
            converter?.downmix = true
            converter?.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        }
        let length = ceil(Double(buffer.frameLength) * 16000 / buffer.format.sampleRate) + 128
        return try pull(buffer, capacity: UInt32(length))
    }

    func drain() throws -> [Float] {
        guard converter != nil else { return [] }
        defer { converter = nil }
        return try pull(nil, capacity: 2048)
    }

    private func pull(_ buffer: AVAudioPCMBuffer?, capacity: UInt32) throws -> [Float] {
        // Confined to the signal queue. The returned array owns its samples.
        if (scratch?.frameCapacity ?? 0) < capacity {
            scratch = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity)
        }
        guard let converter, let out = scratch
        else { throw Problem(L("音声を 16 kHz に変換できません")) }
        out.frameLength = 0
        var supplied = false
        var error: NSError?
        let result = converter.convert(to: out, error: &error) { _, state in
            if !supplied, let buffer {
                supplied = true
                state.pointee = .haveData
                return buffer
            }
            state.pointee = buffer == nil ? .endOfStream : .noDataNow
            return nil
        }
        if let error { throw error }
        guard result != .error, let data = out.floatChannelData else { throw Problem(L("音声形式を確認してください")) }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(out.frameLength)))
    }
}

typealias AudioSink = (Track, AVAudioPCMBuffer, Double) -> Void

struct InputSelection: Equatable {
    var source: Source = .meeting
    var microphone = ""
    var outputs: [Track] = [.system]

    var tracks: [Track] {
        source == .mic ? [.mic] : outputs + (source == .meeting ? [.mic] : [])
    }

    // Editing an inactive device in Settings must not flush the live audio buffers.
    func hasSameRoute(as other: Self) -> Bool {
        tracks == other.tracks && (!tracks.contains(.mic) || microphone == other.microphone)
    }

    var valid: Bool {
        !outputs.isEmpty && outputs.allSatisfy(\.isPlayback) &&
        (outputs == [.system] || !outputs.contains(.system)) && Set(outputs).count == outputs.count
    }
}

// Device lifetimes belong to the main thread. Only the callback gate is
// shared with Core Audio. A retired device can still deliver a late buffer,
// even if the same source was selected again a moment later.
final class Inputs {
    typealias Open = (Track, String, @escaping AudioSink, @escaping () -> Void) throws -> () -> Void
    typealias Prepare = (Set<Track>, Set<Track>) throws -> () -> Void

    private final class Gate {
        private let lock = NSLock()
        private var active = [Track: UUID]()

        func deliver(_ track: Track, _ id: UUID, _ send: () -> Void) {
            lock.withLock { if active[track] == id { send() } }
        }

        func swap(_ ids: [Track: UUID], commit: () -> Void) {
            // Only enqueue the boundary here. Device I/O, model loading and
            // draining the previous buffers must happen outside this lock.
            lock.withLock {
                commit()
                active = ids
            }
        }
    }

    private struct Endpoint {
        let id: UUID
        let uid: String
        let close: () -> Void
    }
    private let gate = Gate()
    private var devices = [Track: Endpoint]()
    private let open: Open

    init(open: @escaping Open = CaptureDevice.open) { self.open = open }

    func replace(_ tracks: [Track], microphone: String, sink: @escaping AudioSink,
                 interrupted: @escaping () -> Void, prepare: Prepare) throws {
        var next = [Track: Endpoint]()
        var added = Set<Track>()
        do {
            for track in tracks {
                let uid = track == .mic ? microphone : ""
                if let device = devices[track], device.uid == uid {
                    next[track] = device
                    continue
                }
                let id = UUID()
                let close = try open(track, uid, { [gate] input, buffer, time in
                    gate.deliver(input, id) { sink(input, buffer, time) }
                }, { [weak self] in
                    guard self?.devices[track]?.id == id else { return }
                    interrupted()
                })
                next[track] = Endpoint(id: id, uid: uid, close: close)
                added.insert(track)
            }
            let removed = Set(devices.keys.filter { devices[$0]?.id != next[$0]?.id })
            let commit = try prepare(removed, added)
            let old = devices
            devices = next
            gate.swap(next.mapValues(\.id), commit: commit)
            for track in removed { old[track]?.close() }
        } catch {
            for track in added { next[track]?.close() }
            throw error
        }
    }

    func stop() {
        gate.swap([:]) {}
        let old = devices
        devices.removeAll()
        for device in old.values { device.close() }
    }

    deinit { stop() }
}

private final class CaptureDevice {
    private var engine: AVAudioEngine?
    private var tap: SystemTap?
    private var observer: NSObjectProtocol?

    static func open(_ track: Track, _ microphone: String, _ sink: @escaping AudioSink,
                     _ interrupted: @escaping () -> Void) throws -> () -> Void {
        let device = CaptureDevice()
        try device.start(track, microphone, sink, interrupted)
        return { device.stop() }
    }

    private func start(_ track: Track, _ microphone: String, _ sink: @escaping AudioSink,
                       _ interrupted: @escaping () -> Void) throws {
        if track.isPlayback {
            let apps = try track == .system ? [] : PlaybackApp.discover()
            let ids = try PlaybackApp.ids(for: track, in: apps)
            let device = SystemTap()
            tap = device
            try device.start(track: track, ids: ids, sink: sink)
        } else {
            let deviceID = try microphone.isEmpty ? nil : Microphone.resolve(microphone, in: Microphone.discover())
            let engine = AVAudioEngine()
            let node = engine.inputNode
            if let deviceID { try Microphone.select(deviceID, on: node) }
            let format = node.outputFormat(forBus: 0)
            guard format.channelCount > 0, format.sampleRate > 0 else {
                throw Problem(L("使用できるマイクがありません。サウンド設定で入力デバイスを確認してください。"))
            }
            node.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                if let copy = ownedBuffer(buffer.audioBufferList, format: buffer.format) {
                    sink(.mic, copy, ProcessInfo.processInfo.systemUptime)
                }
            }
            self.engine = engine
            engine.prepare()
            try engine.start()
            observer = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
            ) { _ in interrupted() }
        }
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        tap?.stop()
        tap = nil
    }

    deinit { stop() }
}

// A private audio-only aggregate device. No screen frames, virtual driver,
// changes to the user's output volume, routing, or mute state.
private final class SystemTap {
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    private let io = DispatchQueue(label: "local.downecho.coreaudio", qos: .userInteractive)

    private func require(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else {
            throw Problem(L("%@に失敗しました（%@）。システム設定の「プライバシーとセキュリティ」でシステムオーディオ録音を許可し、アプリを開き直してください。", operation, String(status)))
        }
    }

    func start(track: Track, ids: [AudioObjectID]?, sink: @escaping AudioSink) throws {
        let description: CATapDescription
        if let ids, !ids.isEmpty {
            description = CATapDescription(stereoMixdownOfProcesses: ids)
        } else if track == .system {
            description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        } else {
            throw Problem(L("選択したアプリの再生音を取得できません。"))
        }
        description.uuid = UUID()
        description.name = "DownEcho • \(track.rawValue)"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try require(AudioHardwareCreateProcessTap(description, &tap), L("Mac の音声入力"))
        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: asbd))
        try require(AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &asbd), L("音声形式の取得"))
        guard asbd.mFormatID == kAudioFormatLinearPCM, asbd.mSampleRate > 0,
              let format = AVAudioFormat(streamDescription: &asbd)
        else { throw Problem(L("Mac の出力デバイスの音声形式を確認してください。")) }
        let config: [String: Any] = [
            kAudioAggregateDeviceNameKey: "DownEcho",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true
            ] as [String: Any]]
        ]
        try require(AudioHardwareCreateAggregateDevice(config as CFDictionary, &aggregate), L("録音デバイスの準備"))
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, io) { _, input, _, _, _ in
            if let copy = ownedBuffer(input, format: format) {
                sink(track, copy, ProcessInfo.processInfo.systemUptime)
            }
        }
        try require(status, L("再生音の取り込み"))
        try require(AudioDeviceStart(aggregate, proc), L("Mac の音声入力の開始"))
    }

    func stop() {
        if let proc {
            AudioDeviceStop(aggregate, proc)
            AudioDeviceDestroyIOProcID(aggregate, proc)
            self.proc = nil
        }
        if aggregate != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregate)
            aggregate = kAudioObjectUnknown
        }
        if tap != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tap)
            tap = kAudioObjectUnknown
        }
    }

    deinit { stop() }
}
