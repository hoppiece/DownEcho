import SwiftUI
import AVFoundation

// Only the transport reads the high-frequency timer. Transcript rows
// update once per cue change, including overlapping call participants.
final class PlaybackCursor: ObservableObject {
    @Published var active = [MediaClip.Cue]()
    @Published var jump = 0
    var focus: UUID? { active.first?.id }
    func update(_ cues: [MediaClip.Cue]) {
        if active != cues { active = cues }
    }
}

final class Replay: ObservableObject {
    @Published private(set) var selected: MediaClip?
    @Published private(set) var time = 0.0
    @Published private(set) var duration = 0.0
    @Published private(set) var playing = false
    @Published private(set) var loop: MediaClip.Cue?
    @Published var speed: Float = 1 { didSet { player?.rate = speed } }
    let cursor = PlaybackCursor()
    var issue: ((String) -> Void)?
    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var preferred: UUID?

    @discardableResult
    func select(_ clip: MediaClip) -> Bool {
        do {
            let next = try AVAudioPlayer(contentsOf: clip.url)
            guard next.duration > 0 else { throw Problem(L("空の音声です。")) }
            clear()
            selected = clip
            next.enableRate = true
            next.rate = speed
            player = next
            duration = next.duration
            return true
        } catch {
            issue?(L("音声を再生できません。「%@」を確認してください。", clip.url.lastPathComponent))
            return false
        }
    }

    func clear() {
        pause()
        player = nil
        selected = nil
        loop = nil
        preferred = nil
        duration = 0
        time = 0
        cursor.update([])
    }

    func pause() {
        timer?.invalidate()
        timer = nil
        player?.pause()
        playing = false
    }

    func from(_ row: Line, in clip: MediaClip, repeating: Bool = false, through end: Double? = nil) {
        let keepLoop = repeating || loop != nil
        if selected?.id != clip.id && !select(clip) { return }
        guard let cue = clip.cues.first(where: { $0.id == row.id }) else { return }
        preferred = cue.id
        if keepLoop, let end {
            loop = MediaClip.Cue(id: cue.id, start: cue.start, end: max(cue.end, end - clip.origin))
        } else {
            loop = keepLoop ? cue : nil
        }
        seek(cue.start)
        play()
    }

    func toggleLoop() {
        if loop != nil { loop = nil }
        else if let cue = cursor.active.first {
            loop = cue
            seek(cue.start)
            play()
        }
    }

    func toggle() {
        if playing { pause() } else { play() }
    }

    private func play() {
        guard let player, duration > 0 else { return }
        if time >= duration - 0.005 { seek(loop?.start ?? 0) }
        if !playing {
            player.currentTime = time
            guard player.play() else { issue?(L("再生を開始できません。出力デバイスを確認してください。")); return }
            playing = true
            let tick = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.tick() }
            timer = tick
            RunLoop.main.add(tick, forMode: .common)
        }
        updateCues()
        cursor.jump += 1
    }

    func seek(_ seconds: Double) {
        guard let player else { return }
        time = min(duration, max(0, seconds))
        if let loop, time < loop.start || time >= loop.end { self.loop = nil }
        if time == duration { pause() }
        player.currentTime = time
        updateCues()
        cursor.jump += 1
    }

    private func updateCues() {
        var cues = selected?.active(at: time) ?? []
        if let preferred, let index = cues.firstIndex(where: { $0.id == preferred }) {
            cues.swapAt(0, index)
        } else { preferred = nil }
        cursor.update(cues)
    }

    private func tick() {
        guard let player else { return }
        if let loop, !player.isPlaying || player.currentTime >= min(duration, loop.end) {
            player.currentTime = loop.start
            if !player.isPlaying && !player.play() { pause(); return }
            time = loop.start
        } else if !player.isPlaying {
            pause()
            time = duration
        } else {
            time = player.currentTime
        }
        updateCues()
    }

    deinit { timer?.invalidate() }
}

struct ReplayBar: View {
    @ObservedObject var studio: Studio
    @ObservedObject var replay: Replay

    private func clock(_ value: Double) -> String {
        let stamp = Transcript.clock(value)
        return replay.duration >= 3600 ? stamp : String(stamp.dropFirst(3))
    }

    var body: some View {
        HStack(spacing: 11) {
            Button(L("5秒戻る"), systemImage: "gobackward.5") { replay.seek(replay.time - 5) }
                .help(L("5秒戻る"))
            Button(replay.playing ? L("一時停止") : L("再生"), systemImage: replay.playing ? "pause.fill" : "play.fill") {
                replay.toggle()
            }.frame(width: 19).font(.title3).help(replay.playing ? L("一時停止") : L("再生"))
            Button(L("5秒進む"), systemImage: "goforward.5") { replay.seek(replay.time + 5) }
                .help(L("5秒進む"))
            Text(clock(replay.time)).monospacedDigit()
            Slider(value: Binding(get: { replay.time }, set: { replay.seek($0) }),
                   in: 0...max(0.001, replay.duration))
                .controlSize(.small).accessibilityLabel(L("再生位置"))
                .accessibilityValue(Transcript.clock(replay.time))
            Text(clock(replay.duration)).monospacedDigit().foregroundStyle(.secondary)
            Button(replay.loop == nil ? L("発話を繰り返す") : L("繰り返しを解除"), systemImage: "repeat.1") {
                replay.toggleLoop()
            }
            .foregroundStyle(replay.loop == nil ? Color.secondary : Color.accentColor)
            .disabled(replay.cursor.active.isEmpty && replay.loop == nil)
            .help(replay.loop == nil ? L("この発話を繰り返す") : L("繰り返しを解除"))
            Picker(L("再生速度"), selection: $replay.speed) {
                ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 2], id: \.self) { speed in
                    Text(String(format: "%g×", speed)).tag(speed)
                }
            }.labelsHidden().fixedSize().controlSize(.small).help(L("再生速度"))
            Menu {
                if studio.clips.count > 1 {
                    ForEach(studio.clips) { clip in
                        Button {
                            replay.select(clip)
                        } label: {
                            let title = L("%@　%@", Transcript.clock(clip.origin), clip.url.lastPathComponent)
                            if clip.id == replay.selected?.id { Label(title, systemImage: "checkmark") }
                            else { Text(title) }
                        }
                    }
                    Divider()
                }
                if studio.historyEntry != nil {
                    Menu(L("音声を選び直す")) {
                        ForEach(studio.clips) { clip in
                            Button(L("%@　%@", Transcript.clock(clip.origin), clip.url.lastPathComponent)) {
                                studio.relink(clip)
                            }
                        }
                    }
                }
                if let clip = replay.selected {
                    Button(L("Finder に表示")) { NSWorkspace.shared.activateFileViewerSelecting([clip.url]) }
                    Button(L("この音声の字幕を保存…")) { studio.save(subtitle: true, clip: clip) }
                        .disabled(clip.cues.isEmpty)
                }
            } label: { Label(L("再生ファイル"), systemImage: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help(replay.selected?.url.lastPathComponent ?? L("再生ファイル"))
        }
        .labelStyle(.iconOnly).buttonStyle(.plain)
        .font(.callout).padding(.horizontal, 19).frame(height: 42)
        .background(.bar)
    }
}
