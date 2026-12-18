import SwiftUI

// The SwiftUI shell owns the sheets. Scrolling, text selection, row recycling
// and scroll anchoring stay in AppKit, without a published scroll position.
struct TranscriptView: View {
    @ObservedObject var studio: Studio
    @ObservedObject var cursor: PlaybackCursor
    @State private var editing: TranscriptBlock?
    @State private var drafts = [Line]()

    var body: some View {
        TranscriptTable(translation: studio.translation, studio: studio, cursor: cursor) { block in
            drafts = block.lines
            editing = block
        }
        .sheet(item: $editing) { block in
            VStack(alignment: .leading, spacing: 14) {
                Text(L("発話を編集")).font(.headline)
                if studio.replay.selected?.id == block.first.session {
                    EditPlayback(replay: studio.replay)
                }
                if drafts.count == 1 {
                    TextEditor(text: $drafts[0].text).font(.body)
                        .frame(minWidth: 360, idealWidth: 430, minHeight: 120, idealHeight: 145)
                        .border(Color(nsColor: .separatorColor))
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach($drafts) { $line in
                                HStack(alignment: .firstTextBaseline) {
                                    let stamp = line.time(absolute: studio.absolute)
                                    if studio.clips.contains(where: { $0.id == line.session }) {
                                        Button { studio.play(line) } label: {
                                            Label(stamp, systemImage: "play.fill").labelStyle(.titleAndIcon)
                                        }.buttonStyle(.link).help(L("ここから再生"))
                                    } else {
                                        Text(stamp).foregroundStyle(.secondary)
                                    }
                                    TextField("", text: $line.text, axis: .vertical)
                                        .textFieldStyle(.roundedBorder).accessibilityLabel(stamp)
                                }.monospacedDigit()
                            }
                        }.padding(4)
                    }.frame(width: 470, height: min(310, CGFloat(drafts.count * 72)))
                }
                HStack {
                    Spacer()
                    Button(L("キャンセル")) { editing = nil }.keyboardShortcut(.cancelAction)
                    Button(L("変更")) { studio.replace(drafts); editing = nil }
                        .keyboardShortcut(.defaultAction)
                        .disabled(drafts.contains { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
                }
            }.padding(20)
        }
    }
}

private struct EditPlayback: View {
    @ObservedObject var replay: Replay

    var body: some View {
        HStack {
            Button(L("5秒戻る"), systemImage: "gobackward.5") { replay.seek(replay.time - 5) }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option]).help(L("5秒戻る"))
            Button(replay.playing ? L("一時停止") : L("再生"), systemImage: replay.playing ? "pause.fill" : "play.fill") {
                replay.toggle()
            }.keyboardShortcut("p", modifiers: [.command, .option])
            Button(L("5秒進む"), systemImage: "goforward.5") { replay.seek(replay.time + 5) }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option]).help(L("5秒進む"))
            Text(Transcript.clock(replay.time)).monospacedDigit().foregroundStyle(.secondary)
        }.labelStyle(.iconOnly).buttonStyle(.borderless)
    }
}

private struct SpeakerEditor: View {
    let id: SpeakerID
    @State var name: String
    let complete: (String?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("話者名")).font(.headline)
            TextField(id.initialName, text: $name).textFieldStyle(.roundedBorder)
                .onSubmit { if name.count <= 40 { complete(name) } }
            if name.count > 40 {
                Text(L("40文字以内で入力してください")).foregroundStyle(.red).font(.callout)
            } else {
                Text(L("今回の「%@」に一括適用（%@）", id.initialName, id.track.rawValue))
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Button(L("番号に戻す")) { complete("") }
                Spacer()
                Button(L("キャンセル")) { complete(nil) }.keyboardShortcut(.cancelAction)
                Button(L("変更")) { complete(name) }.keyboardShortcut(.defaultAction).disabled(name.count > 40)
            }
        }.frame(width: 286).padding(16)
    }
}

private struct TranscriptTable: NSViewRepresentable {
    @ObservedObject var translation: Translation
    @ObservedObject var studio: Studio
    @ObservedObject var cursor: PlaybackCursor
    let edit: (TranscriptBlock) -> Void
    func makeNSView(context: Context) -> TranscriptPanel { TranscriptPanel() }
    func updateNSView(_ panel: TranscriptPanel, context: Context) {
        panel.update(studio, cursor: cursor, edit: edit)
    }
}

private enum RowStyle {
    // Alternate warm and cool hues in order of first appearance.
    static let colors: [NSColor] = [
        (0x145BBE, 0x80B7FF), (0xAC4500, 0xFFAC68),
        (0x00704D, 0x5BD9A5), (0x8B339F, 0xE39AFF),
        (0xB11A47, 0xFF889F), (0x006878, 0x50DBF1),
        (0x765800, 0xE8CA50), (0x5340AC, 0xB3AEFF)
    ].map { light, dark in
        NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
    }
    static let font = NSFont.systemFont(ofSize: 15)
    static let label = NSFont.systemFont(ofSize: 13, weight: .semibold)
    static let paragraph: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.lineSpacing = 3
        p.lineBreakMode = .byWordWrapping
        return p
    }()
    static let regular: [NSAttributedString.Key: Any] = [
        .font: font, .paragraphStyle: paragraph, .foregroundColor: NSColor.labelColor
    ]
    static let provisional = regular.merging([.foregroundColor: NSColor.secondaryLabelColor]) { _, new in new }
    struct TextPair {
        let body: NSAttributedString
        let translation: NSAttributedString?
    }

    static func text(_ block: TranscriptBlock, translations: [UUID: TranslationResult],
                     split: Bool, active: Set<UUID> = []) -> TextPair {
        let body = block.text.isEmpty ? NSMutableAttributedString(string: L("未認識"), attributes: provisional)
                                      : NSMutableAttributedString(string: block.text, attributes: regular)
        for (line, range) in zip(block.lines, block.ranges) {
            if line.preview { body.setAttributes(provisional, range: range) }
            if block.lines.count > 1 && active.contains(line.id) {
                body.addAttribute(.backgroundColor, value: NSColor.controlAccentColor.withAlphaComponent(0.22), range: range)
            }
        }
        let translation = split ? NSMutableAttributedString() : body
        var first = true
        for line in block.lines {
            guard let result = translations[line.id] else { continue }
            if !split && result.text == result.source { continue }
            let value = result.text
            var style = provisional
            style[.font] = split ? font : NSFont.systemFont(ofSize: 14)
            if !result.draft {
                style[.foregroundColor] = NSColor.labelColor.withAlphaComponent(split ? 0.85 : 0.70)
            }
            if active.contains(line.id) {
                style[.backgroundColor] = NSColor.controlAccentColor.withAlphaComponent(0.15)
            }
            let separator = first ? (split ? "" : "\n") : (translation.string.last.map { a in
                value.first.map { Transcript.needsSpace(a, $0) } ?? false
            } == true ? " " : "")
            translation.append(NSAttributedString(string: separator + value, attributes: style))
            first = false
        }
        return TextPair(body: body, translation: split && !first ? translation : nil)
    }
    static func field() -> NSTextField {
        let text = NSTextField(wrappingLabelWithString: "")
        text.isSelectable = true
        // A plain field editor flattens colors, font sizes and line spacing on click.
        text.allowsEditingTextAttributes = true
        text.lineBreakMode = .byWordWrapping
        text.maximumNumberOfLines = 0
        text.font = font
        return text
    }
}

private final class TranscriptCell: NSTableCellView {
    static let reuse = NSUserInterfaceItemIdentifier("utterance")
    private let bodyField = RowStyle.field()
    private let translationField = RowStyle.field()
    private var split = false
    private let timeButton = NSButton()
    private let play = NSButton()
    private let copyButton = NSButton()
    private let pencil = NSButton()
    private let source = NSTextField(labelWithString: "")
    private let warning = NSButton()
    private var names = [NSButton]()
    private var area: NSTrackingArea?
    private var inside = false
    private var active = false
    private var busy = false
    private var hasMedia = false
    private var language: AppLanguage?
    private var block: TranscriptBlock?
    private var line: Line? { block?.first }
    private var highlighted = Set<UUID>()
    private weak var host: TranscriptPanel?

    init() {
        super.init(frame: .zero)
        identifier = Self.reuse
        [play, copyButton, pencil, timeButton, warning].forEach { button in
            button.title = ""
            button.isBordered = false
            button.imagePosition = .imageOnly
            button.contentTintColor = .secondaryLabelColor
            button.target = self
            addSubview(button)
        }
        timeButton.imagePosition = .imageLeading
        timeButton.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        timeButton.alignment = .right
        timeButton.action = #selector(toggleTime)
        play.action = #selector(playHere)
        copyButton.action = #selector(copyLine)
        pencil.action = #selector(editLine)
        source.font = .systemFont(ofSize: 12)
        source.lineBreakMode = .byTruncatingMiddle
        source.textColor = .secondaryLabelColor
        warning.action = #selector(inspect)
        warning.contentTintColor = .systemOrange
        addSubview(source)
        addSubview(bodyField)
        addSubview(translationField)
    }
    required init?(coder: NSCoder) { fatalError() }

    private func setSymbol(_ button: NSButton, _ symbol: String, _ title: String) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
        button.setAccessibilityLabel(title)
        button.toolTip = title
    }

    private var translated = [TranslationResult?]()
    func configure(_ next: TranscriptBlock, in panel: TranscriptPanel) {
        guard let studio = panel.studio else { return }
        let row = next.first
        host = panel
        busy = studio.busy
        hasMedia = panel.media.contains(row.session)
        let playing = panel.active.intersection(next.lines.map(\.id))
        active = !playing.isEmpty
        if language != studio.interfaceLanguage {
            setSymbol(copyButton, "doc.on.doc", L("発話をコピー"))
            setSymbol(pencil, "pencil", L("編集"))
        }
        let values = next.lines.map { studio.translation.results[$0.id] }
        if block?.lines != next.lines || playing != highlighted || language != studio.interfaceLanguage ||
            values != translated || split != panel.split {
            split = panel.split
            translated = values
            language = studio.interfaceLanguage
            highlighted = playing
            let text = RowStyle.text(next, translations: studio.translation.results, split: split, active: playing)
            bodyField.attributedStringValue = text.body
            translationField.isHidden = text.translation == nil
            if let translation = text.translation { translationField.attributedStringValue = translation }
            else if !translationField.stringValue.isEmpty { translationField.stringValue = "" }
        }
        block = next
        play.isHidden = !hasMedia || busy
        if hasMedia {
            setSymbol(play, active ? "speaker.wave.2.fill" : "play.fill", L("ここから再生"))
            play.contentTintColor = active ? .controlAccentColor : .secondaryLabelColor
        }
        let absolute = studio.absolute && row.wallTime != nil
        let stamp = row.time(absolute: absolute)
        let prefix = absolute ? L("時刻") : L("経過時間")
        timeButton.image = NSImage(systemSymbolName: absolute ? "clock" : "stopwatch", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .regular))
        timeButton.attributedTitle = NSAttributedString(string: " " + stamp, attributes: [
            .font: timeButton.font!, .foregroundColor: NSColor.secondaryLabelColor
        ])
        timeButton.setAccessibilityLabel(prefix + " " + stamp)
        timeButton.toolTip = row.wallTime == nil ? L("字幕の経過時間") : (absolute ? L("経過時間に切り替え") : L("時刻に切り替え"))
        warning.isHidden = !row.incomplete
        if row.incomplete {
            setSymbol(warning, "exclamationmark.triangle.fill", L("聞き取れなかった可能性のある区間を確認"))
        }
        let ids = next.continuation ? [] : row.identities
        while names.count < ids.count {
            let b = NSButton(title: "", target: self, action: #selector(rename(_:)))
            b.isBordered = false
            b.font = RowStyle.label
            b.alignment = .left
            b.cell?.lineBreakMode = .byTruncatingTail
            b.tag = names.count
            addSubview(b)
            names.append(b)
        }
        for (i, b) in names.enumerated() {
            b.isHidden = i >= ids.count
            guard !b.isHidden else { continue }
            let id = ids[i]
            let name = studio.book.name(id)
            let color = RowStyle.colors[studio.book.color(id) % RowStyle.colors.count]
            b.attributedTitle = NSAttributedString(string: name, attributes: [
                .font: RowStyle.label, .foregroundColor: row.preview ? color.withAlphaComponent(0.75) : color
            ])
            b.toolTip = row.preview ? L("認識中") : L("話者名を変更")
            b.setAccessibilityLabel(row.preview ? name + L("（認識中）") : name)
        }
        var labels = [String]()
        if row.speakers?.isEmpty == true { labels.append(L("話者不明")) }
        if studio.sourceMarkers.contains(row.id) { labels.append(row.track.rawValue) }
        source.stringValue = labels.joined(separator: "  ")
        source.toolTip = source.stringValue
        source.isHidden = labels.isEmpty
        updateButtons()
        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let columns = TranscriptColumns(bounds.width, play: hasMedia, split: split)
        let inset = columns.inset
        let left = columns.left
        let right = bounds.width - inset
        let y = isFlipped ? 9 : bounds.height - 29
        timeButton.frame = NSRect(x: right - 66, y: y, width: 66, height: 20)
        copyButton.frame = NSRect(x: right - 105, y: y, width: 21, height: 20)
        pencil.frame = NSRect(x: right - 130, y: y, width: 21, height: 20)
        warning.frame = NSRect(x: right - 155, y: y - 2, width: 24, height: 24)
        play.frame = NSRect(x: inset, y: y, width: 19, height: 20)
        var x = left
        let end = right - (warning.isHidden ? 134 : 157)
        var remaining = names.prefix(while: { !$0.isHidden }).count
        for b in names where !b.isHidden {
            let width = max(14, min(ceil(b.attributedTitle.size().width) + 3,
                                   floor((end - x) / CGFloat(max(1, remaining))) - 6))
            b.frame = NSRect(x: x, y: y, width: width, height: 20)
            x += width + 6
            remaining -= 1
        }
        source.frame = NSRect(x: x, y: y + 2, width: max(0, end - x), height: 16)
        let frame = NSRect(x: left - 2, y: isFlipped ? 32 : 10, width: columns.width, height: max(1, bounds.height - 42))
        bodyField.frame = frame
        if !translationField.isHidden {
            translationField.frame = frame.offsetBy(dx: columns.rightColumn - left, dy: 0)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if active {
            NSColor.controlAccentColor.withAlphaComponent(0.10).setFill()
            let columns = TranscriptColumns(bounds.width, play: hasMedia, split: split)
            NSBezierPath(roundedRect: bounds.insetBy(dx: columns.inset - 12, dy: 1),
                         xRadius: 6, yRadius: 6).fill()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let tracking = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                      owner: self, userInfo: nil)
        area = tracking
        addTrackingArea(tracking)
        if let window { inside = bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) }
        updateButtons()
    }

    private func updateButtons() {
        let show = (inside || NSWorkspace.shared.isVoiceOverEnabled || NSApp.isFullKeyboardAccessEnabled)
            && line?.preview == false
        copyButton.isHidden = !show
        pencil.isHidden = !show || busy
    }
    override func mouseEntered(with event: NSEvent) { inside = true; updateButtons() }
    override func mouseExited(with event: NSEvent) { inside = false; updateButtons() }

    @objc private func toggleTime() { if line?.wallTime != nil { host?.studio?.absolute.toggle() } }
    @objc private func playHere() { if let line { host?.studio?.play(line) } }
    @objc private func loopHere() {
        if let block { host?.studio?.play(block.first, repeating: true, through: block.lines.map(\.end).max()) }
    }
    @objc private func copyLine() {
        guard let block else { return }
        let text = block.lines.filter { !$0.preview }.map(\.text).reduce("", Transcript.join)
        if !text.isEmpty { host?.studio?.copy(text) }
    }
    @objc private func editLine() { if let block { host?.edit?(block) } }
    @objc private func inspect() {
        guard let line, let studio = host?.studio else { return }
        studio.inspecting = studio.reviews.first { $0.id == line.id }
    }
    @objc private func rename(_ sender: NSButton) {
        guard let line, !line.preview, line.identities.indices.contains(sender.tag) else { return }
        host?.rename(line.identities[sender.tag], sender: sender)
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        guard line?.preview == false else { return nil }
        let result = NSMenu()
        func add(_ name: String, _ action: Selector) {
            result.addItem(withTitle: name, action: action, keyEquivalent: "").target = self
        }
        if !play.isHidden {
            add(L("ここから再生"), #selector(playHere))
            add(L("この発話を繰り返す"), #selector(loopHere))
            result.addItem(.separator())
        }
        add(L("発話をコピー"), #selector(copyLine))
        if !busy { add(L("編集…"), #selector(editLine)) }
        return result
    }
}

private final class TranscriptPanel: NSView, NSTableViewDataSource, NSTableViewDelegate {
    weak var studio: Studio?
    var edit: ((TranscriptBlock) -> Void)?
    var active = Set<UUID>()
    var media = Set<UUID>()
    private let scroll = NSScrollView()
    private let table = NSTableView()
    private let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("text"))
    private let jump = NSButton()
    private let measure = RowStyle.field()
    private(set) var split = false
    private var translationRevision = 0
    private var transcript = TranscriptLayout()
    private var rows: [TranscriptBlock] { transcript.blocks }
    private var heights = [UUID: CGFloat]()
    private var revision = -1
    private var busy = false
    private var absolute = false
    private var lastSize = NSSize.zero
    private var deferredResize = false
    private var tail = TailFollow()
    private var motion: CADisplayLink?
    private var startTime: CFTimeInterval = 0
    private var startY: CGFloat = 0
    private var destination: CGFloat = 0
    private var changing = false
    private var dragging = false
    private var lastY: CGFloat = 0
    private var reviewing = false
    private var followingAudio = false
    private var focus: UUID?
    private var lastJump = 0
    private var popover: NSPopover?

    init() {
        super.init(frame: .zero)
        table.style = .plain
        table.headerView = nil
        table.intercellSpacing = .zero
        table.backgroundColor = .textBackgroundColor
        table.selectionHighlightStyle = .none
        table.allowsColumnResizing = false
        table.allowsColumnReordering = false
        table.usesAutomaticRowHeights = false
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.rowHeight = 65
        table.focusRingType = .none
        column.minWidth = 1
        column.resizingMask = []
        table.addTableColumn(column)
        table.dataSource = self
        table.delegate = self
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.documentView = table
        addSubview(scroll)
        jump.target = self
        jump.action = #selector(jumpToTarget)
        jump.bezelStyle = .rounded
        jump.imagePosition = .imageLeading
        jump.isHidden = true
        addSubview(jump)
        scroll.contentView.postsBoundsChangedNotifications = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(moved), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        center.addObserver(self, selector: #selector(startScroll), name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        center.addObserver(self, selector: #selector(stopScroll), name: NSScrollView.didEndLiveScrollNotification, object: scroll)
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { NotificationCenter.default.removeObserver(self) }

    private func resizeRows(visibleOnly: Bool) {
        heights.removeAll(keepingCapacity: true)
        guard !rows.isEmpty else { return }
        let range = table.rows(in: table.visibleRect)
        var indices = rows.indices
        if visibleOnly && range.location != NSNotFound && range.location < rows.count {
            indices = max(0, range.location - 6)..<min(rows.count, NSMaxRange(range) + 6)
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: indices))
        }
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        guard deferredResize else { return }
        deferredResize = false
        let previous = anchor()
        changing = true
        resizeRows(visibleOnly: false)
        if !reviewing && tail.enabled { pin() } else { restore(previous) }
        lastY = scroll.contentView.bounds.minY
        changing = false
        updateJump()
    }

    override func layout() {
        super.layout()
        let sizeChanged = bounds.size != lastSize
        lastSize = bounds.size
        let width = max(1, bounds.width)
        let isFirst = column.width <= 100
        let previous = anchor()
        let prior = changing
        changing = true
        scroll.frame = bounds
        let contentWidth = max(1, min(width, scroll.contentSize.width))
        let resized = abs(contentWidth - column.width) >= 0.5
        if resized {
            let widthChanged = TranscriptColumns(column.width, play: false, split: split).width !=
                TranscriptColumns(contentWidth, play: false, split: split).width
            column.width = contentWidth
            if widthChanged {
                deferredResize = inLiveResize
                resizeRows(visibleOnly: deferredResize)
            }
        }
        if (sizeChanged || resized) && !rows.isEmpty && !dragging {
            if !reviewing && (tail.enabled || isFirst) { pin() }
            else if resized { restore(previous) }
        }
        jump.frame = NSRect(x: bounds.width - 142, y: isFlipped ? bounds.height - 47 : 14, width: 128, height: 32)
        lastY = scroll.contentView.bounds.minY
        changing = prior
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard rows.indices.contains(row) else { return 65 }
        let line = rows[row]
        if let cached = heights[line.id] { return cached }
        let w = TranscriptColumns(column.width, play: media.contains(line.first.session), split: split).width
        let text = RowStyle.text(line, translations: studio?.translation.results ?? [:], split: split)
        func height(_ value: NSAttributedString) -> CGFloat {
            measure.attributedStringValue = value
            return measure.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: w, height: 1_000_000)).height ?? 19
        }
        let h = 44 + ceil(max(19, height(text.body), text.translation.map(height) ?? 0))
        heights[line.id] = h
        return h
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let cell = (tableView.makeView(withIdentifier: TranscriptCell.reuse, owner: nil) as? TranscriptCell) ?? TranscriptCell()
        cell.configure(rows[row], in: self)
        return cell
    }

    private func refreshVisible(from first: Int, also ids: Set<UUID>) {
        let range = table.rows(in: table.visibleRect)
        guard range.location != NSNotFound else { return }
        for i in range.location..<NSMaxRange(range) where rows.indices.contains(i) {
            guard i >= first || rows[i].lines.contains(where: { ids.contains($0.id) }) else { continue }
            (table.view(atColumn: 0, row: i, makeIfNecessary: false) as? TranscriptCell)?.configure(rows[i], in: self)
        }
    }

    // Snapshot the first visible row before a draft grows or shrinks. A
    // reader inspecting older text should not jump when the last row wraps.
    private func anchor() -> (UUID, CGFloat)? {
        guard !rows.isEmpty else { return nil }
        let y = scroll.contentView.bounds.minY
        let row = table.row(at: NSPoint(x: 1,y: max(0,y)))
        guard rows.indices.contains(row) else { return nil }
        return (rows[row].id, y - table.rect(ofRow: row).minY)
    }

    private func position(_ previous: (UUID, CGFloat)?) -> CGFloat? {
        guard let previous, let index = transcript.positions[previous.0] else { return nil }
        return table.rect(ofRow: index).minY + previous.1
    }

    private func restore(_ previous: (UUID, CGFloat)?) {
        if let y = position(previous) { move(to: y) }
    }

    func update(_ studio: Studio, cursor: PlaybackCursor, edit: @escaping (TranscriptBlock) -> Void) {
        self.studio = studio
        self.edit = edit
        let nextActive = Set(cursor.active.map(\.id))
        let nextSplit = studio.sideBySide && studio.translation.enabled
        let layoutChanged = nextSplit != split
        let translated = layoutChanged ? nil : studio.translation.changes.since(translationRevision)
        let translationChanged = layoutChanged || translationRevision != studio.translation.changes.revision
        translationRevision = studio.translation.changes.revision
        let dataChanged = revision != studio.changes.revision || transcript.count != studio.lines.count
        let flagsChanged = absolute != studio.absolute || busy != studio.busy
        let seek = cursor.jump != lastJump
        let cueChanged = focus != cursor.focus
        guard dataChanged || translationChanged || flagsChanged || seek || nextActive != active || cueChanged else { return }
        changing = true
        defer {
            lastY = scroll.contentView.bounds.minY
            changing = false
            updateJump()
        }
        if studio.busy && !busy && reviewing {
            reviewing = false
            tail.enabled = true
            followingAudio = false
        }
        if !studio.busy && seek {
            reviewing = true
            followingAudio = true
            resetTail()
        }
        let previous = anchor()
        let oldY = scroll.contentView.bounds.minY
        split = nextSplit
        let oldMedia = media
        let activeChanges = active.symmetricDifference(nextActive)
        var refreshFrom = flagsChanged ? 0 : Int.max
        media = Set(studio.clips.map(\.id))
        absolute = studio.absolute
        busy = studio.busy
        active = busy ? [] : nextActive
        focus = busy ? nil : cursor.focus
        lastJump = cursor.jump
        if dataChanged || translationChanged || media != oldMedia {
            let delta = studio.changes.since(revision)
            let oldCount = rows.count
            let first = delta.first == Int.max ? oldCount : transcript.update(studio.lines, from: delta.first)
            refreshFrom = min(refreshFrom, delta.labels ? 0 : first)
            revision = studio.changes.revision
            var changed = IndexSet(integersIn: first..<rows.count)
            // Adding a recording changes the playback gutter only for its
            // own session. Earlier sessions retain their measured heights.
            if media != oldMedia {
                let affected = oldMedia.symmetricDifference(media)
                for i in 0..<first where affected.contains(rows[i].first.session) {
                    changed.insert(i)
                    refreshFrom = min(refreshFrom, i)
                }
            }
            if let translated {
                for id in translated {
                    if let position = transcript.positions[id] { changed.insert(position) }
                }
            } else {
                changed = IndexSet(integersIn: rows.indices)
                refreshFrom = 0
            }
            for i in changed { heights[rows[i].id] = nil }
            if heights.count > rows.count + 32 {
                heights = heights.filter { transcript.positions[$0.key] != nil }
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                if oldCount == 0 { table.reloadData() }
                else {
                    if oldCount != rows.count { table.noteNumberOfRowsChanged() }
                    if !changed.isEmpty { table.noteHeightOfRows(withIndexesChanged: changed) }
                }
            }
            if rows.isEmpty {
                resetTail()
                tail.enabled = true
            } else if !dragging {
                if !reviewing && tail.enabled {
                    if oldCount == 0 || layoutChanged || translated == nil || oldMedia != media {
                        pin()
                    } else {
                        follow(from: position(previous) ?? oldY)
                    }
                } else if !changed.isEmpty { restore(previous) }
            }
        }
        if reviewing && followingAudio && !dragging && (seek || cueChanged) { reveal() }
        refreshVisible(from: refreshFrom, also: activeChanges.union(translated ?? []))
    }

    private var targetRect: NSRect? {
        guard let focus, let index = transcript.positions[focus] else { return nil }
        return table.rect(ofRow: index)
    }
    private var distance: CGFloat { max(0, bottom - scroll.contentView.bounds.minY) }
    private var bottom: CGFloat {
        max(0, table.frame.height + scroll.contentInsets.bottom - scroll.contentView.bounds.height)
    }
    private func move(to y: CGFloat) {
        let target = min(bottom, max(0,y))
        guard abs(scroll.contentView.bounds.minY - target) > 0.01 else { return }
        let prior = changing
        changing = true
        scroll.contentView.scroll(to: NSPoint(x: 0,y: target))
        scroll.reflectScrolledClipView(scroll.contentView)
        lastY = scroll.contentView.bounds.minY
        changing = prior
    }

    private func stopMotion() {
        motion?.invalidate()
        motion = nil
    }

    private func resetTail() {
        stopMotion()
        if scroll.contentInsets.bottom != 0 { scroll.contentInsets.bottom = 0 }
    }

    private func pin() {
        resetTail()
        move(to: bottom)
    }

    private func follow(from origin: CGFloat) {
        let height = scroll.contentView.bounds.height
        let plan = TranscriptTail(origin: origin, end: table.frame.height, height: height)
        if scroll.contentInsets.bottom != plan.padding { scroll.contentInsets.bottom = plan.padding }
        // AppKit may already have clamped the clip view as rows disappeared.
        move(to: origin)
        let y = scroll.contentView.bounds.minY
        let delta = plan.destination - y
        guard delta > 1, delta < height, window?.isVisible == true,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            stopMotion()
            move(to: plan.destination)
            return
        }
        // A reply that only changes text color should not restart the animation.
        if motion != nil && destination == plan.destination { return }
        startTime = CACurrentMediaTime()
        startY = y
        destination = plan.destination
        if motion == nil {
            let link = displayLink(target: self, selector: #selector(step))
            motion = link
            link.add(to: .main, forMode: .common)
        }
    }

    @objc private func step() {
        let t = min(1, max(0, (CACurrentMediaTime() - startTime) / 0.16))
        let remaining = (1 - t) * (1 - t)
        let scale = window?.backingScaleFactor ?? 1
        let y = destination - remaining * (destination - startY)
        move(to: t == 1 ? destination : (y * scale).rounded() / scale)
        if t >= 1 { stopMotion() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stopMotion() }
    }

    private func reveal() {
        guard let rect = targetRect else { return }
        let view = scroll.contentView.bounds
        if !view.contains(rect) { move(to: rect.minY - max(0, (view.height - rect.height) * 0.38)) }
    }
    private func updateJump() {
        let show = reviewing ? (!followingAudio && targetRect.map { !$0.intersects(scroll.contentView.bounds) } == true) : !tail.enabled
        guard show else { if !jump.isHidden { jump.isHidden = true }; return }
        let label = reviewing ? L("再生位置へ") : L("最新へ")
        if jump.title != label {
            jump.title = label
            jump.image = NSImage(systemSymbolName: reviewing ? "scope" : "arrow.down", accessibilityDescription: nil)
        }
        if jump.isHidden { jump.isHidden = false }
    }
    @objc private func jumpToTarget() {
        if reviewing { followingAudio = true; reveal() }
        else { tail.enabled = true; pin() }
        updateJump()
    }
    @objc private func startScroll() {
        dragging = true
        stopMotion()
    }
    @objc private func stopScroll() {
        dragging = false
        if !reviewing && tail.enabled { move(to: bottom) }
        else if scroll.contentView.bounds.maxY <= table.frame.height { resetTail() }
        updateJump()
    }
    @objc private func moved() {
        let y = scroll.contentView.bounds.minY
        defer { lastY = y }
        guard !changing, abs(y - lastY) >= 0.1 else { return }
        stopMotion()
        if reviewing {
            followingAudio = false
        } else {
            tail.update(distance: distance, userMoved: dragging || y < lastY)
        }
        updateJump()
    }

    func rename(_ id: SpeakerID, sender: NSButton) {
        guard let studio else { return }
        popover?.close()
        let p = NSPopover()
        p.behavior = .transient
        let editor = SpeakerEditor(id: id, name: studio.book.name(id)) { [weak p, weak studio] name in
            p?.close()
            if let name { studio?.rename(id, to: name) }
        }
        p.contentViewController = NSHostingController(rootView: editor)
        popover = p
        p.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }
}

// A phrase can span several speakers. Show the same time range on both
// sides of the comparison, without overwriting a single speaker's line.
struct RecognitionReview: View {
    @ObservedObject var studio: Studio
    let item: Studio.Review
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(L("聞き取りの確認")).font(.headline)
                Spacer()
                Text(item.row.track.rawValue + "  " + Transcript.clock(item.row.start))
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            Text(item.row.reference == nil
                ? L("認識が途中で途切れました。聞き取れた部分を残しています。")
                : L("途中で聞き取れた言葉の一部を、再認識で確認できませんでした。"))
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L("確定した文章")).font(.callout).foregroundStyle(.secondary)
                    Text(item.text.isEmpty ? L("未認識") : item.text).textSelection(.enabled)
                    if let earlier = item.row.reference {
                        Divider()
                        HStack {
                            Text(L("途中結果")).font(.callout).foregroundStyle(.secondary)
                            Spacer()
                            Button(copied ? L("コピーしました") : L("途中結果をコピー")) {
                                studio.copy(earlier)
                                copied = true
                            }.buttonStyle(.link).font(.callout)
                        }
                        Text(earlier).textSelection(.enabled)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 260)
            HStack {
                if !studio.busy && studio.clips.contains(where: { $0.id == item.row.session }) {
                    Button(L("ここから再生"), systemImage: "play.fill") {
                        studio.inspecting = nil
                        studio.play(item.row)
                    }
                }
                Spacer()
                if studio.reviews.count > 1, let current = studio.reviews.firstIndex(where: { $0.id == item.id }) {
                    Text("\(current + 1) / \(studio.reviews.count)").foregroundStyle(.secondary)
                    Button(L("次の区間")) {
                        studio.inspecting = studio.reviews[(current + 1) % studio.reviews.count]
                    }
                }
                Button(L("閉じる")) { studio.inspecting = nil }.keyboardShortcut(.cancelAction)
            }
        }.padding(20).frame(width: 480)
    }
}
