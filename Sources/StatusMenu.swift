import AppKit
import Combine

// NSStatusItem keeps the non-template recording dot red on both menu bar
// appearances. Animate only the button image, never the transcript.
@MainActor
final class StatusMenu: NSObject, NSMenuDelegate {
    private let studio: Studio
    var openMain: (() -> Void)?
    private var item: NSStatusItem?
    private var subscription: AnyCancellable?
    private var timer: Timer?
    private var frame = 0

    init(studio: Studio) { self.studio = studio }

    func install() {
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refresh),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        subscription = Publishers.CombineLatest4(studio.$phase, studio.$recording, studio.$error, studio.$interfaceLanguage)
            .combineLatest(studio.$statusVisibility, studio.$loadingASR, studio.$haasSetup)
            .receive(on: RunLoop.main).sink { [weak self] _ in self?.refresh() }
        refresh()
    }

    private var recording: Bool { studio.phase == .live && studio.recording }

    @objc private func refresh() {
        timer?.invalidate()
        timer = nil
        guard studio.statusVisibility.showsIcon(busy: studio.busy) else {
            if let item { NSStatusBar.system.removeStatusItem(item) }
            item = nil
            return
        }
        if item == nil {
            let menu = NSMenu()
            menu.delegate = self
            menu.autoenablesItems = false
            let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            status.menu = menu
            item = status
        }
        guard let button = item?.button else { return }
        let title = studio.loadingMessage ?? (recording ? L("録音中") : (studio.error != nil ? L("DownEcho を確認") : studio.phase.title))
        button.toolTip = title
        button.setAccessibilityLabel("DownEcho · " + title)
        guard studio.busy else {
            button.image = NSImage(systemSymbolName: studio.error == nil ? "waveform" : "exclamationmark.triangle.fill",
                                   accessibilityDescription: title)
            return
        }
        frame = 0
        drawFrame()
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let timer = Timer(timeInterval: 0.125, target: self, selector: #selector(drawFrame), userInfo: nil, repeats: true)
        timer.tolerance = 0.025
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    @objc private func drawFrame() {
        item?.button?.image = Self.image(frame: frame, recording: recording)
        frame = (frame + 1) % 12
    }

    static func image(frame: Int, recording: Bool) -> NSImage {
        let phase = CGFloat(frame) * .pi / 6
        let image = NSImage(size: NSSize(width: recording ? 29 : 19, height: 18), flipped: false) { _ in
            NSColor.labelColor.setFill()
            for i in 0..<5 {
                let h = 4 + CGFloat(6 - abs(i - 2)) * (1 + sin(phase * 2 + CGFloat(i) * 1.45))
                let r = NSRect(x: CGFloat(i) * 4 + 0.5, y: (18 - h) / 2, width: 2, height: h)
                NSBezierPath(roundedRect: r, xRadius: 1, yRadius: 1).fill()
            }
            if recording {
                NSColor.systemRed.withAlphaComponent(0.68 + 0.32 * cos(phase)).setFill()
                NSBezierPath(ovalIn: NSRect(x: 22, y: 6, width: 6, height: 6)).fill()
            }
            return true
        }
        image.isTemplate = !recording
        return image
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector? = nil, enabled: Bool = true) {
            let option = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            option.target = self
            option.isEnabled = enabled && action != nil
        }
        let source = studio.wantsInsertion ? L("マイク入力") : studio.source.title
        add(studio.loadingMessage ?? (source + "  ·  " + (recording ? L("録音中") : studio.phase.title)))
        add(studio.busy ? L("停止") : L("文字起こしを開始"), #selector(toggle), enabled: studio.canToggle)
        add(L("DownEcho を表示"), #selector(show))
        add(L("全文をコピー"), #selector(copyAll), enabled: studio.hasContent)
        if !studio.recentDictation.isEmpty {
            add(L("直前の音声入力をコピー"), #selector(copyLast))
            add(L("直前の音声入力を消去"), #selector(forget))
        }
        menu.addItem(.separator())
        add(L("DownEcho を終了"), #selector(quit))
    }

    @objc private func toggle() { studio.toggle() }
    @objc private func show() { openMain?(); NSApp.activate(ignoringOtherApps: true) }
    @objc private func copyAll() { studio.copy() }
    @objc private func copyLast() { studio.copy(studio.recentDictation) }
    @objc private func forget() { studio.forgetDictation() }
    @objc private func quit() { NSApp.terminate(nil) }
}
