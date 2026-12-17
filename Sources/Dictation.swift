import AppKit
import ApplicationServices
import Carbon.HIToolbox

// Two clean taps on the same Command key. Compare aggregate event counts
// to disqualify shortcuts and clicks without observing typed keys or text.
struct CommandTaps {
    private var down: Double?
    private var up: Double?
    private var side: UInt16 = 0
    private var count: UInt32 = 0
    private var pid: pid_t = 0

    mutating func change(key: UInt16, flags: NSEvent.ModifierFlags, at time: Double,
                         activity: UInt32, app: pid_t) -> Bool {
        guard [UInt16(kVK_Command), UInt16(kVK_RightCommand)].contains(key),
              flags.intersection([.shift, .control, .option, .function]).isEmpty, app > 0 else {
            self = CommandTaps()
            return false
        }
        if flags.contains(.command) {
            if down != nil { self = CommandTaps(); return false }
            if side != key || activity != count || app != pid || time - (up ?? 0) > 0.36 { up = nil }
            down = time
            side = key
            count = activity
            pid = app
            return false
        }
        guard let start = down, key == side, activity == count, pid == app,
              time >= start, time - start <= 0.29 else {
            self = CommandTaps()
            return false
        }
        if let first = up, start >= first, time - first <= 0.55 {
            self = CommandTaps()
            return true
        }
        down = nil
        up = time
        return false
    }
}

final class CommandMonitor {
    private var handle: Any?
    private var taps = CommandTaps()
    func listen(_ action: @escaping () -> Void) -> Bool {
        guard handle == nil else { return true }
        handle = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self else { return }
            let count = [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
                .reduce(UInt32(0)) { $0 &+ CGEventSource.counterForEventType(.combinedSessionState, eventType: $1) }
            let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
            if self.taps.change(key: event.keyCode, flags: event.modifierFlags, at: event.timestamp,
                                activity: count, app: pid) {
                action()
            }
        }
        return handle != nil
    }
    func cancel() {
        if let handle { NSEvent.removeMonitor(handle) }
        handle = nil
        taps = CommandTaps()
    }
    deinit { cancel() }
}

// Carbon registers the Control-Option-Space shortcut for the in-app recorder.
final class Shortcut {
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }

    func register() -> Bool {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let context, let event else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  id.signature == 0x44456368, id.id == 1 else { return OSStatus(eventNotHandledErr) }
            let shortcut = Unmanaged<Shortcut>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async { shortcut.action() }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr else { return false }
        let id = EventHotKeyID(signature: 0x44456368, id: 1)
        return RegisterEventHotKey(UInt32(kVK_Space), UInt32(controlKey | optionKey), id,
                                   GetApplicationEventTarget(), 0, &ref) == noErr
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
    }
}

enum Insertion: String, CaseIterable {
    case off = "オフ"
    case live = "発話ごと"
    case stop = "停止時"
}

struct DictationTarget {
    let pid: pid_t
    let name: String
    private let window: AXUIElement?
    private let element: AXUIElement?
    private let document: String?

    private static func attribute(_ obj: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        if AXUIElementCopyAttributeValue(obj, key as CFString, &result) == .success { return result }
        return nil
    }
    private static func child(_ obj: AXUIElement, _ key: String) -> AXUIElement? {
        guard let item = attribute(obj, key), CFGetTypeID(item) == AXUIElementGetTypeID() else { return nil }
        return (item as! AXUIElement)
    }

    init() throws {
        guard AXIsProcessTrusted() else {
            throw Problem("アクセシビリティで DownEcho を許可し、もう一度開始してください。")
        }
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid() else {
            throw Problem("ほかのアプリの入力欄で ⌘ を2回押してください。")
        }
        pid = app.processIdentifier
        name = app.localizedName ?? "入力先"
        let ax = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(ax, 0.4)
        element = Self.child(ax, kAXFocusedUIElementAttribute)
        window = Self.child(ax, kAXFocusedWindowAttribute)
        document = window.flatMap { Self.attribute($0, kAXDocumentAttribute) as? String }
        guard element != nil || window != nil else {
            throw Problem("入力先を確認できません。入力欄をクリックしてやり直してください。")
        }
        let subrole = element.flatMap { Self.attribute($0, kAXSubroleAttribute) as? String }
        guard !IsSecureEventInputEnabled(), subrole != kAXSecureTextFieldSubrole else {
            throw Problem("保護された入力欄には音声入力できません。")
        }
    }

    private static func same(_ lhs: AXUIElement?, _ rhs: AXUIElement?) -> Bool {
        if let lhs, let rhs { return CFEqual(lhs, rhs) }
        return lhs == nil && rhs == nil
    }

    func validate() throws {
        let now = try DictationTarget()
        guard pid == now.pid, Self.same(window, now.window), document == now.document,
              Self.same(element, now.element) else {
            throw Problem("入力先が変わりました。文章は DownEcho に残っています。")
        }
    }

    // Web content and Electron editors often expose an AX group or web area
    // whose selected text is read-only. Use the application's own paste command.
    func paste(_ text: String) throws {
        try validate()
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        else { throw Problem("貼り付け操作を作成できません。") }
        down.flags = .maskCommand
        up.flags = .maskCommand
        let lease = try TemporaryPasteboard(.general, text: text)
        do { try validate() } catch { lease.restore(); throw error }
        guard lease.ownsContents else { throw Problem("クリップボードが変更されました。") }
        down.postToPid(pid)
        up.postToPid(pid)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { lease.restore() }
    }
}

final class TemporaryPasteboard {
    private let board: NSPasteboard
    private let originals: [NSPasteboardItem]
    private var count = -1
    var ownsContents: Bool { board.changeCount == count }

    init(_ board: NSPasteboard, text: String) throws {
        self.board = board
        let before = board.changeCount
        var copies: [NSPasteboardItem] = []
        for item in board.pasteboardItems ?? [] {
            let copy = NSPasteboardItem()
            for type in item.types {
                guard let contents = item.data(forType: type), copy.setData(contents, forType: type) else {
                    throw Problem("元のクリップボードを保護するため貼り付けを中止しました。")
                }
            }
            copies.append(copy)
        }
        originals = copies
        guard before == board.changeCount else { throw Problem("クリップボードが変更されました。") }
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
        item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        board.prepareForNewContents(with: .currentHostOnly)
        guard board.writeObjects([item]) else {
            count = board.changeCount
            restore()
            throw Problem("クリップボードへ書き込めません。")
        }
        count = board.changeCount
    }

    func restore() {
        guard ownsContents else { return }
        board.prepareForNewContents(with: .currentHostOnly)
        if !originals.isEmpty { board.writeObjects(originals) }
    }
}

// Main-queue serialization prevents two quick recognitions from swapping
// each other's pasteboard payloads. Wait for shortcut modifiers to be released.
final class PasteQueue {
    private var jobs: [(DictationTarget, String, (String?) -> Void)] = []
    private var active = false
    private var generation = 0
    func enqueue(_ target: DictationTarget, _ text: String, completion: @escaping (String?) -> Void) {
        jobs.append((target, text, completion))
        if !active { active = true; next() }
    }
    func cancel() {
        jobs.removeAll()
        generation += 1
        active = false
    }
    private func next(_ attempt: Int = 0) {
        guard let job = jobs.first else { active = false; return }
        let ticket = generation
        let modifiers = NSEvent.modifierFlags.intersection([.control, .option, .command, .shift])
        if !modifiers.isEmpty && attempt < 35 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [self] in
                if ticket == generation { next(attempt + 1) }
            }
            return
        }
        jobs.removeFirst()
        do {
            if !modifiers.isEmpty { throw Problem("修飾キーを離してから音声入力してください。") }
            try job.0.paste(job.1)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.60) { [self] in
                guard ticket == generation else { return }
                job.2(nil)
                next()
            }
        } catch {
            cancel()
            job.2(error.localizedDescription)
        }
    }
}

// Non-activating feedback stays visible without taking focus from the editor.
final class DictationHUD {
    private var panel: NSPanel?
    private var hideJob: DispatchWorkItem?
    func listening(in application: String, preview: String? = nil) {
        present("\(application) に入力中", preview: preview, active: true, temporary: false)
    }

    func show(_ message: String, temporary: Bool = false) {
        present(message, preview: nil, active: false, temporary: temporary)
    }

    private func present(_ message: String, preview: String?, active: Bool, temporary: Bool) {
        hide()
        guard let screen = NSScreen.main else { return }
        let width = min(CGFloat(338), screen.visibleFrame.width - 24)
        let title = NSTextField(wrappingLabelWithString: message)
        title.font = .systemFont(ofSize: 13, weight: .medium)
        title.textColor = .labelColor
        title.maximumNumberOfLines = active ? 1 : 0
        title.lineBreakMode = active ? .byTruncatingTail : .byWordWrapping
        let maxTitleWidth = width - (active ? 143 : 32)
        let measured = title.cell?.cellSize(forBounds: .init(x: 0, y: 0, width: maxTitleWidth, height: 500))
        let row = active ? CGFloat(20) : max(20, ceil(measured?.height ?? 20))
        let height = row + (preview == nil ? 20 : 46)
        let frame = NSRect(x: 0, y: 0, width: width, height: height)
        let p = NSPanel(contentRect: frame, styleMask: [.nonactivatingPanel, .borderless],
                        backing: .buffered, defer: false)
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        let view = NSVisualEffectView(frame: frame)
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.wantsLayer = true
        view.layer?.cornerRadius = 10
        view.layer?.masksToBounds = true
        let bottom = height - 10 - row
        if active {
            let icon = NSImageView(frame: NSRect(x: 13, y: bottom + 1, width: 17, height: 17))
            icon.image = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "音声入力中")
            icon.contentTintColor = .systemRed
            view.addSubview(icon)
            let hint = NSTextField(labelWithString: "⌘ 2回で停止")
            hint.font = .systemFont(ofSize: 12)
            hint.textColor = .secondaryLabelColor
            hint.alignment = .right
            hint.frame = NSRect(x: width - 106, y: bottom, width: 90, height: 18)
            view.addSubview(hint)
        }
        title.alignment = active ? .left : .center
        title.frame = NSRect(x: active ? 38 : 16, y: bottom, width: maxTitleWidth, height: row)
        view.addSubview(title)
        if let preview {
            let line = NSTextField(labelWithString: preview)
            line.font = .systemFont(ofSize: 13)
            line.lineBreakMode = .byTruncatingHead
            line.frame = NSRect(x: 16, y: 11, width: width - 32, height: 19)
            view.addSubview(line)
        }
        p.contentView = view
        p.setFrameOrigin(.init(x: screen.visibleFrame.midX-width/2, y: screen.visibleFrame.minY+36))
        panel = p
        p.orderFrontRegardless()
        if preview == nil && NSWorkspace.shared.isVoiceOverEnabled {
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
        if temporary {
            let job = DispatchWorkItem { [weak self] in self?.hide() }
            hideJob = job
            DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: job)
        }
    }
    func hide() {
        hideJob?.cancel()
        panel?.orderOut(nil)
        panel = nil
    }
}
