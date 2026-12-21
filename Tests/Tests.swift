import AVFoundation
import Foundation
import AppKit
import Carbon.HIToolbox

@main
struct Tests {
    static func require(_ ok: Bool, _ info: String) throws {
        if !ok { throw Problem("FAIL: " + info) }
        print("PASS  " + info)
    }

    static func main() {
        do { try run() }
        catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }

    static func checkLocalization() throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources")
        defer { AppLanguage.ja.apply(in: root) }
        func strings(_ language: String, _ name: String) throws -> [String: String] {
            let file = root.appendingPathComponent(language + ".lproj/" + name + ".strings")
            let data = try Data(contentsOf: file)
            return try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String] ?? [:]
        }
        for name in ["Localizable", "InfoPlist"] {
            let ja = try strings("ja", name), en = try strings("en", name)
            let format = try NSRegularExpression(pattern: #"%(\.\d+)?[f@%]"#)
            func arguments(_ text: String) -> [String] {
                format.matches(in: text, range: NSRange(text.startIndex..., in: text)).map {
                    (text as NSString).substring(with: $0.range)
                }
            }
            try require(!ja.isEmpty && ja.keys == en.keys && ja.allSatisfy { key, value in
                guard let translation = en[key], !translation.isEmpty else { return false }
                return arguments(value) == arguments(translation)
            }, "matching Japanese and English strings and placeholders in \(name)")
        }
        let row = Line(id: UUID(), track: .mic, start: 0, end: 1, text: "Hello こんにちは",
                       preview: false, speakers: [1])
        func reopen(_ content: String) throws -> Line {
            try Subtitles.parse(content, duration: 1, session: UUID(), origin: 0).rows[0]
        }
        AppLanguage.en.apply(in: root)
        let english = Transcript.render([row], subtitle: true)
        try require(english.contains("Microphone · Speaker 1") && L("入力レベル %@%%", "30") == "Input level 30%" &&
                    L(Insertion.stop.rawValue) == "When stopped" && SpeechLanguage.auto.rawValue == "auto",
                    "English UI formats values and preserves persistent options and decoder keys")
        AppLanguage.ja.apply(in: root)
        let restored = try reopen(english)
        let japanese = Transcript.render([row], subtitle: true)
        try require(japanese.contains("マイク · 話者 1") && restored.track == .mic && restored.text == row.text,
                    "English subtitles reopen in Japanese without changing the spoken text")
        AppLanguage.en.apply(in: root)
        let old = try reopen(japanese)
        try require(old.track == .mic && old.text == row.text, "legacy Japanese subtitles reopen in English")
    }

    static func run() throws {
        if CommandLine.arguments.contains("--unit") { try checkLocalization() }
        try checkTranscriptLayout()
        try checkHistory()
        try checkInvariants()
        try checkModels()
        try checkHaasModels()
        try checkTranslation()
        try checkPlaybackReference()
        let englishWords = ["We", "will", "start", "at", "ten."].enumerated().map { i, text in
            TimedWord(text: text, start: 3200 + i * 300, end: 3500 + i * 300)
        }
        let sentence = TimedWord(text: "始めましょう。", start: 0, end: 3200)
        let name = TimedWord(text: "きょう", start: 0, end: 300)
        try require(TimedWord.needsRefinement([sentence] + englishWords, text: "始めましょう。We will start at ten.") &&
                    !TimedWord.needsRefinement(englishWords, text: "We will start at ten.") &&
                    !TimedWord.needsRefinement([name] + englishWords, text: "きょう We will start at ten."),
                    "well-timed English words cannot mask a collapsed Japanese timestamp")
        try checkLiveSettings()
        try checkInputSwitch()
        let pause = Segmenter.Endpoint.pauseFrames
        try require(pause(.system, true, 110, 46) == 58 &&
                    pause(.app(id: "test", name: "Test"), true, 111, 46) == 38 &&
                    pause(.system, false, 63, 12) == 24 && pause(.mic, false, 60, 10) == 19,
                    "only very short auto-language playback gets the extended pause")
        try require(pause(.mic, false, 75, 10) == 19 && pause(.system, false, 75, 10) == 24 &&
                    pause(.file, true, 140, 16) == 38 && pause(.file, true, 140, 15) == 24 &&
                    pause(.system, true, 260, 8) == 9, "endpoint policy for dictation, short replies and long speech")
        func tap(_ detector: inout CommandTaps, _ start: Double, side: Int = kVK_Command,
                 before: UInt32 = 0, after: UInt32 = 0, press: Double = 0.08, pid: pid_t = 400) -> Bool {
            _ = detector.change(key: UInt16(side), flags: .command, at: start, activity: before, app: pid)
            return detector.change(key: UInt16(side), flags: [], at: start + press, activity: after, app: pid)
        }
        var detector = CommandTaps()
        try require(!tap(&detector, 0) && tap(&detector, 0.18), "Command double tap fires once on second release")
        try require(!tap(&detector, 1, side: kVK_RightCommand) && tap(&detector, 1.22, side: kVK_RightCommand),
                    "right Command also works")
        try require(!tap(&detector, 2) && !tap(&detector, 2.2, after: 1), "Command+C or mouse click cancels")
        try require(!tap(&detector, 3) && !tap(&detector, 3.2, before: 2, after: 2),
                    "intervening typing or click prevents a double tap")
        try require(!tap(&detector, 4) && !tap(&detector, 4.6) && !tap(&detector, 4.8, press: 0.5),
                    "long hold and slow taps ignored")
        try require(!tap(&detector, 6) && !tap(&detector, 6.2, pid: 401) && !tap(&detector, 6.4, side: kVK_RightCommand),
                    "mixed apps and changing sides ignored")
        _ = detector.change(key: UInt16(kVK_Shift), flags: .shift, at: 6.5, activity: 0, app: 400)
        try require(!tap(&detector, 6.6, side: kVK_RightCommand), "other modifier interrupts sequence")
        for name in ["demo", "demo.srt", "demo.srt.srt", "demo.SRT.srt.srt"] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            try require(Transcript.destination(url, suffix: "srt").lastPathComponent == "demo.srt", "normalize \(name)")
        }
        let mic = Microphone(id: "usb-1", name: "USB", deviceID: 123)
        let standard = try Microphone.resolve("", in: [mic])
        let explicit = try Microphone.resolve(mic.id, in: [mic])
        try require(standard == nil && explicit == 123, "system input and explicit UID route separately")
        do {
            _ = try Microphone.resolve(mic.id, in: [])
            try require(false, "missing device")
        } catch {
            try require(error.localizedDescription.contains("マイク"), "unplugged microphone never falls back to default")
        }
        var tail = TailFollow()
        tail.update(distance: 160, userMoved: false)
        try require(tail.enabled, "a tall new row preserves follow")
        tail.update(distance: 50, userMoved: true)
        tail.update(distance: 400, userMoved: false)
        try require(!tail.enabled, "reading earlier text stays unpinned during incremental updates")
        tail.update(distance: 4, userMoved: true)
        try require(tail.enabled, "scrolling back to the end resumes follow")
        var changes = TranscriptChanges()
        changes.record(from: 0)
        changes.record(from: 10_000)
        changes.record(from: 9_998)
        changes.record(from: 10_001)
        try require(changes.since(1) == (9_998, false) && changes.since(3) == (10_001, false),
                    "coalesced batches update only the affected suffix for each panel")
        changes.record(from: nil)
        try require(changes.since(4) == (Int.max, true) && changes.since(1) == (9_998, true),
                    "renaming a speaker refreshes labels across concurrent drafts")
        for _ in 0..<32 { changes.record(from: 10_002) }
        try require(changes.since(4) == (0, true) && changes.since(5) == (10_002, false),
                    "a stale panel safely reloads after the change history rolls over")
        changes.record(from: 0)
        try require(changes.since(6).first == 0, "document resets invalidate the entire suffix")
        let session = UUID()
        let rows = [
            Line(id: UUID(), track: .mic, start: 10, end: 12, text: "Yes.", preview: false, session: session),
            Line(id: UUID(), track: .system, start: 11, end: 13, text: "Good.", preview: false, session: session),
            Line(id: UUID(), track: .system, start: 11, end: 14, text: "Other", preview: false)
        ]
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try checkPrivateFiles(folder)
        try checkIncrementalUpdates()
        let clip = MediaClip(id: session, url: folder, origin: 9, rows: rows)
        try require(clip.cues.count == 2 && clip.active(at: 1).first?.id == rows[0].id &&
                    clip.active(at: 2.1).count == 2 && clip.active(at: 3).first?.id == rows[1].id &&
                    clip.active(at: 4).isEmpty, "playback highlights both tracks, with session offsets and exact end boundaries")
        try require(Transcript.render([rows[0]], subtitle: true, origin: 9).contains("00:00:01,000 --> 00:00:03,000"),
                    "per-recording subtitle starts at clip origin")
        do {
            let writer = try Recording(folder: folder)
            for n in 0..<400 {
                if n < 100 || n >= 300 {
                    try writer.append(Array(repeating: 0.25, count: 160), at: Double(n) / 100)
                }
                if n >= 50 && n < 150 {
                    try writer.append(Array(repeating: 0.125, count: 160), at: Double(n) / 100)
                }
            }
            guard let recorded = try writer.finish(duration: 4.25) else { throw Problem("no WAV") }
            let mode = try recorded.resourceValues(forKeys: [.isRegularFileKey])
            let attrs = try FileManager.default.attributesOfItem(atPath: recorded.path)
            try require(mode.isRegularFile == true && attrs[.posixPermissions] as? Int == 0o600,
                        "owner-only WAV recording")
            let validated = try MediaClip.checkedDuration(recorded)
            let broken = folder.appendingPathComponent("corrupt.wav")
            try Data("broken".utf8).write(to: broken)
            let empty = folder.appendingPathComponent("empty.wav")
            let settings = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!.settings
            try AVAudioFile(forWriting: empty, settings: settings).close()
            try require(validated == 4.25 && (try? MediaClip.checkedDuration(broken)) == nil &&
                        (try? MediaClip.checkedDuration(empty)) == nil &&
                        (try? MediaClip.checkedDuration(folder.appendingPathComponent("missing.wav"))) == nil,
                        "replacement imports require readable audio frames before dropping the current document")
            let audio = try AVAudioFile(forReading: recorded)
            let block = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: UInt32(audio.length))!
            try audio.read(into: block)
            try require(audio.length == 68_000 && audio.processingFormat.sampleRate == 16_000 &&
                        audio.fileFormat.streamDescription.pointee.mBitsPerChannel == 16, "WAV duration, 16 kHz PCM16")
            let channel = block.floatChannelData![0]
            let ok = [0.25,0.375,0.125,0,0.25,0].enumerated().allSatisfy { i, v in
                abs(Double(channel[[400, 12000, 20000, 40000, 55000, 65200][i]]) - v) < 0.001
            }
            try require(ok,"recorded overlap, dropout, resume, and trailing silence preserved")
            let again = try Recording(folder: folder)
            try again.append([0.5, 0.4], at: 0)
            let second = try again.finish(duration: 0)
            try require(recorded != second, "recordings never overwrite one another")
        }
        let saved = """
        1
        00:00:01,003 --> 00:00:30,009
        【Mac · Alex】Hello
        there.

        2
        00:00:02,550 --> 00:00:03,210
        【マイク · 話者 2＋話者 1】はい。

        3
        00:00:31,090 --> 00:00:34,001
        【Mac · Alex】Hi again.
        """
        let restored = try Subtitles.parse("\u{feff}"+saved.replacingOccurrences(of:"\n", with:"\r\n"),
                                           duration: 35, session: session, origin: 12)
        var restoredBook = SpeakerBook()
        for (key, name) in restored.names { restoredBook.rename(key, to: name) }
        let restoredClip = MediaClip(id: session, url: folder, origin: 12, rows: restored.rows)
        try require(restoredClip.active(at: 2.7).count == 2 && restoredClip.active(at: 27).first?.id == restored.rows[0].id,
                    "restored cues support long captions and overlap")
        try require(Transcript.render(restored.rows, subtitle: true, book: restoredBook, origin: 12) == saved + "\n",
                    "exact audio-relative SRT roundtrip including BOM, CRLF, names and multiline text")
        try require(restored.rows[0].identities == restored.rows[2].identities && restored.rows[1].identities.count == 2,
                    "restored speakers remain editable and distinct by source")
        let plain = try Subtitles.parse("00:00:00,000 --> 00:00:01,001\n【拍手】", duration: 2, session: session, origin: 0)
        try require(plain.rows.first?.text == "【拍手】", "preserve ordinary SRT stage directions")
        for bad in ["00:00:00,000 --> 00:00:01,000\n", "1\nthis is not a timestamp\nx", "00:00:04,000 --> 00:00:05,000\nx",
                    "1\n00:00:03,000 --> 00:00:01,000\nx"] {
            let parsed = try? Subtitles.parse(bad, duration: 4, session: session, origin: 0)
            try require(parsed == nil, "reject damaged or mismatched SRT before changing the document")
        }
        let mem = Performance.memory()
        try require((mem?.footprint ?? 0) > 0 && (mem?.resident ?? 0) > 0, "real task memory counters")
        var stats = Performance()
        for i in 1...6 { stats.add(Throughput(audio: Double(i), duration: 0.5, characters: 30)) }
        try require(stats.total?.factor == 8 && stats.total?.charactersPerSecond == 60, "rolling 5-clip speed")
        try require(Recognition.repeating(String(repeating:"アイ・デイズ・", count: 12)) &&
                    !Recognition.repeating("ええと、これを、これをお願いします。"), "detect runaway repetitions")
        let selected = PlaybackApp(id: "sample.browser", name: "Browser", processes: [2, 3], playing: true)
        let call = PlaybackApp(id: "sample.call", name: "Call", processes: [7], playing: true)
        let kept = try PlaybackApp.ids(for: selected.track, in: [selected, call])
        try require(kept == [2,3], "selected app uses only its audio processes")
        var rejected = false
        do { _ = try PlaybackApp.ids(for: call.track, in: [selected]) } catch { rejected = true }
        try require(rejected, "unavailable app never broadens capture")
        let helper = URL(fileURLWithPath: "/Applications/Browser.app/Contents/Frameworks/Browser Helper.app")
        try require(PlaybackApp.enclosing(helper)?.lastPathComponent == "Browser.app", "browser helper grouping")
        let phrase = Phrase(track: selected.track, start: 4, samples: Array(repeating: 0, count: 32_000))
        let words = [TimedWord(text: "はい", start: 0, end: 400),
                     TimedWord(text: "来週", start: 700, end: 1400)]
        let split = SpeakerAlignment.split(phrase: phrase, text: "はい。来週です！", words: words,
            turns: [Turn(speaker: 1, start: 0, end: 450), Turn(speaker: 2, start: 580, end: 1510)])
        try require(split.count == 2 && split[1].start == 4.7 && split.map(\.text).joined() == "はい。来週です！"
                    && split[0].text == "はい。" && split[1].speakers == [2], "speaker change preserves exact Japanese text")
        try require(Transcript.render(split, subtitle: true).contains("【Browser · 話者 2】来週です！") &&
                    Transcript.render(split, annotated: true).contains("Browser · 話者 1"), "speaker and source labels in SRT/TXT")
        let overlap = SpeakerAlignment.split(phrase: phrase, text: "はい", words: [words[0]],
            turns: [Turn(speaker: 1, start: 0, end: 410), Turn(speaker: 2, start: 0, end: 390)])
        try require(overlap.count == 1 && overlap.first?.speakers == [1,2], "overlap is labeled without duplicating text")
        let handoff = SpeakerAlignment.split(phrase: phrase, text: "はい", words: [words[0]],
            turns: [Turn(speaker: 1, start: 0, end: 210), Turn(speaker: 2, start: 210, end: 400)])
        try require(handoff.first?.speakers == [1], "consecutive voices inside a token do not imply overlap")
        let short = SpeakerAlignment.split(phrase: phrase, text: "え", words: [TimedWord(text: "え", start: 0, end: 80)],
            turns: [Turn(speaker: 1, start: 0, end: 80), Turn(speaker: 2, start: 0, end: 70)])
        try require(short.first?.speakers == [1,2], "concurrent Japanese subword shorter than 120 ms")
        for pair in [("コー", "ヒー"), ("2", "人")] {
            let text = pair.0 + pair.1
            let merged = SpeakerAlignment.split(phrase: phrase, text: text, words: [
                TimedWord(text: pair.0, start: 0, end: 500), TimedWord(text: pair.1, start: 900, end: 1400)],
                turns: [Turn(speaker: 1, start: 0, end: 510), Turn(speaker: 2, start: 900, end: 1400)])
            try require(merged.map(\.text) == [text], "keep Japanese word intact across a noisy handoff")
        }
        try checkJapaneseTiming(phrase)
        let english = SpeakerAlignment.split(phrase: phrase, text: "Okay, next stop.", words: [
            TimedWord(text:"O", start:0, end:80), TimedWord(text:"kay", start:80, end:300),
            TimedWord(text:"next", start:400, end:700)], turns: [
            Turn(speaker: 1, start:0, end:80), Turn(speaker: 2, start:80, end:900)])
        try require(english.count == 2 && english[0].text == "Okay, " && english[1].text == "next stop.",
                    "never split inside English words")
        // Two contiguous VAD regions with word-level label flicker.
        // These are timing/label fixtures, not a second audio recognition.
        func fragments(_ items: [(Int,[Int],String)]) -> [Line] {
            var clock = 0
            return items.map { ms, ids, text in
                defer { clock += ms }
                return Line(id: UUID(), track: .system, start: Double(clock)/1000, end: Double(clock+ms)/1000,
                            text: text, preview: false, speakers: ids)
            }
        }
        var unsplit = fragments([(4400,[1],"Hello, how are you?")])
        let voices = [Turn(speaker: 1, start: 0, end: 4000), Turn(speaker: 2, start: 3400, end: 4000),
                      Turn(speaker: 3, start: 3500, end: 3540)]
        SpeakerAlignment.previewLabels(&unsplit, turns: voices, phrase: phrase)
        try require(unsplit[0].speakers == [1], "no speculative labels on committed text")
        var tentative = phrase
        tentative.preview = true
        SpeakerAlignment.previewLabels(&unsplit, turns: voices, phrase: tentative)
        try require(unsplit.count == 1 && unsplit[0].speakers == [1,2] && unsplit[0].text == "Hello, how are you?",
                    "show second voice before word timing resolves, excluding 40ms noise")
        let exampleA = fragments([
            (730,[4],"出発の時"), (70,[2],"刻は、"), (240,[2,4],"朝"),
            (2400,[4],"の九時に変更しました。"),
            (1040,[3],"はい、"), (1600,[1],"荷物は預けますか。"),
            (1600,[3],"いいえ。"), (1120,[3,4],"今日は駅"), (400,[3],"の東"),
            (3632,[4],"口に集まってから、バスに乗る予定です。")])
        let exampleB = fragments([
            (5280,[1],"入口の案内板が見えるところで"), (800,[2],"待ち"),
            (400,[1],"ましょ"), (800,[1,4],"う。"), (3360,[4],"わか"),
            (320,[1],"り"), (240,[1,2,3],"まし"), (416,[1],"た。")])
        let a = SpeakerAlignment.stabilize(exampleA), b = SpeakerAlignment.stabilize(exampleB)
        try require(a.count == 5 && a[0].text.contains("時刻は、朝") && a[1].text == "はい、" &&
                    a[2].speakers == [1] && a[3].text == "いいえ。" && a[4].text.hasPrefix("今日は駅の東口"),
                    "small intrusions removed while genuine interjections survive")
        try require(b.count == 2 && b[0].text.hasSuffix("待ちましょう。") && b[1].text == "わかりました。",
                    "no chopped Japanese words at a transition")
        for (input, output) in [(exampleA, a),(exampleB, b)] {
            try require(input.map(\.text).joined() == output.map(\.text).joined() &&
                        input.first?.id == output.first?.id && input.last?.end == output.last?.end &&
                        zip(output,output.dropFirst()).allSatisfy { $0.end == $1.start },
                        "smoothing preserves every character, ID and time coverage")
        }
        let clearOverlap = SpeakerAlignment.stabilize(fragments([(1500,[1],"A."),(2400,[1,2],"Both."),(1700,[2],"B.")]))
        try require(clearOverlap.count == 3 && clearOverlap[1].speakers == [1,2], "sustained overlap retained")
        let gap = SpeakerAlignment.stabilize(fragments([(1500,[1],"前。"),(2400,[1,2],"同時。"),(1700,[1],"後。")]),
                                             sharedMS: [0,80,0])
        try require(gap.count == 1 && gap[0].speakers == [1], "brief overlap before a long silence stays with the speaker")
        var named = split[0]
        named.wallTime = Calendar.current.date(from: DateComponents(year: 2025, month: 10, day: 8, hour: 17, minute: 45, second: 37))
        var otherSession = named
        otherSession.session = UUID()
        var future = named
        future.text = "今後の発話"
        var book = SpeakerBook()
        book.register(named)
        book.register(otherSession)
        let ident = named.identities[0]
        book.rename(ident, to: "  Alex  ")
        try require(book.color(ident) != book.color(otherSession.identities[0]) &&
                    book.name(future.identities[0]) == "Alex" && book.name(otherSession.identities[0]) == "話者 1",
                    "speaker name and color scope across sessions")
        try require(Transcript.render([named], annotated: true, book: book, absolute: true).contains("[17:45:37] Browser · Alex") &&
                    Transcript.render([named], annotated:true, book:book).contains("[00:00:04]"), "wall clock or elapsed time in TXT")
        let srt = Transcript.render([named], subtitle:true, book:book, absolute:true)
        try require(srt.contains("00:00:04,000") && srt.contains("Browser · Alex") && !srt.contains("17:45:37"),
                    "subtitle keeps media time after rename and clock toggle")
        book.rename(ident, to:"")
        try require(book.name(ident) == "話者 1", "restore original speaker name")
        try require(!DictationTarget.accepts(role: kAXWindowRole, editable: nil) &&
                    !DictationTarget.accepts(role: kAXGroupRole, editable: nil) &&
                    !DictationTarget.accepts(role: "AXWebArea", editable: nil) &&
                    DictationTarget.accepts(role: kAXGroupRole, editable: nil, canReplace: true) &&
                    !DictationTarget.accepts(role: kAXTextFieldRole, editable: false) &&
                    DictationTarget.accepts(role: kAXTextAreaRole, editable: nil) &&
                    DictationTarget.accepts(role: "AXWebArea", editable: true),
                    "reject an unidentified or read-only target while accepting editors")
        if CommandLine.arguments.contains("--pasteboard") {
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            board.clearContents()
            board.setString("元のテスト", forType: .string)
            let first = try TemporaryPasteboard(board, text: "こんにちは。")
            try require(board.string(forType: .string) == "こんにちは。", "Japanese paste payload on isolated pasteboard")
            first.restore()
            try require(board.string(forType: .string) == "元のテスト", "restore original pasteboard")
            let second = try TemporaryPasteboard(board, text: "もう一度")
            board.clearContents()
            board.setString("変更後", forType: .string)
            second.restore()
            try require(board.string(forType: .string) == "変更後", "a later copy takes precedence")
            for type in TemporaryPasteboard.protectedTypes {
                board.clearContents()
                let plain = NSPasteboardItem(), protected = NSPasteboardItem()
                plain.setString("first", forType: .string)
                protected.setString("protected", forType: .string)
                protected.setData(Data(), forType: type)
                try require(board.writeObjects([plain, protected]), "prepare a protected clipboard item")
                let change = board.changeCount
                let blocked = try? TemporaryPasteboard(board, text: "replacement")
                try require(blocked == nil && change == board.changeCount && board.pasteboardItems?.count == 2,
                            "a protected secondary item leaves the pasteboard intact")
            }
            board.clearContents()
            let empty = try TemporaryPasteboard(board, text: "temporary")
            try require(empty.restore() && (board.pasteboardItems ?? []).isEmpty, "restore empty pasteboard")
        }
        do {
            func answer(_ s: String) -> Recognition { Recognition(text: s, words: []) }
            let brief = answer("お知らせです。")
            let draft = answer("お知らせです。次の会議は二時から始まります")
            let second = answer("お知らせです。次の会議は2時から始まります。")
            var review = PhraseReview()
            var ph = Phrase(track: .system, start: 0, samples: Array(repeating: 0, count: 160_000))
            try require(review.display(draft, samples: 125_000) &&
                        !review.display(brief, samples: 145_000), "keep a longer preview over a collapsed prefix")
            var retries = 0
            let resolved = review.resolve(brief, phrase: ph) { count in
                retries += count.parts
                return second
            }
            try require(retries == 2 && resolved.text == second.text && !resolved.incomplete,
                        "fresh split recognition recovers a missing clause, never a raw preview")
            let empty = review.resolve(answer(""), phrase: ph) { _ in second }
            try require(empty.text == second.text, "recheck an empty final after a nonempty preview")
            let ordinary = review.resolve(second, phrase: ph) { _ in retries += 1; return brief }
            try require(ordinary.text == second.text && retries == 2, "normal corrections incur no extra inference")
            let unsupported = review.resolve(brief, phrase: ph) { _ in answer("全く関係のない別の文章が出てきました。") }
            try require(unsupported.incomplete && unsupported.text == brief.text, "reject an unrelated longer retry")
            let failed = review.resolve(brief, phrase: ph) { _ in throw Problem("retry") }
            try require(failed.incomplete && failed.text == brief.text, "keep the first result on optional retry failure")
            var comparison = Line(id: ph.id, track: .system, start: 0, end: ph.end,
                                  text: failed.text, preview: false, incomplete: failed.incomplete)
            comparison.reference = review.reference(for: failed, samples: ph.samples.count)
            try require(comparison.reference == draft.text && !Transcript.render([comparison], subtitle: true).contains("会議") &&
                        review.reference(for: resolved, samples: ph.samples.count) == nil &&
                        review.reference(for: failed, samples: 120_000) == nil, "unverified words stay in the editor only")
            let repeated = answer("お知らせです。はいはいはいはいはいはいはいはい")
            let loop = review.resolve(brief, phrase: ph) { _ in repeated }
            try require(loop.text == brief.text && !review.display(repeated, samples: 150_000),
                        "short loops cannot win because of length")
            ph = Phrase(track: .system, start: 0, samples: Array(ph.samples.prefix(120_000)))
            let trimmed = review.resolve(brief, phrase: ph) { _ in retries += 1; return second }
            try require(!trimmed.incomplete && retries == 2, "exclude drafts extending past the actual VAD boundary")
            let file = Phrase(track: .file, start: 0, samples: Array(repeating: 0, count: 224_000),
                              voiceCenters: Array(stride(from: 256, to: 224_000, by: 512)))
            var attempts = [PhraseReview.Plan]()
            let spoken = Phrase(track: .system, start: 0, samples: Array(file.samples.prefix(160_000)),
                                voiceCenters: file.voiceCenters.filter { $0 < 160_000 })
            let alternative = review.resolve(brief, phrase: spoken) { plan in
                attempts.append(plan)
                return plan == .thirds ? second : brief
            }
            try require(attempts == [.halves, .thirds] && alternative.text == second.text && !alternative.incomplete,
                        "a different cut can resolve an omission after the first retry")
            let dubious = review.resolve(brief, phrase: spoken) { plan in
                plan == .thirds ? answer("お知らせです。次の会議。聞き取れない内容") : brief
            }
            try require(dubious.incomplete && dubious.text == brief.text, "reject weak evidence on a second retry")
            let fromFile = PhraseReview().resolve(brief, phrase: file) { plan in retries += plan.parts; return second }
            try require(retries == 6 && fromFile.text == second.text, "very sparse long audio can recover without drafts")
            let quiet = PhraseReview().resolve(brief, phrase: ph) { _ in retries += 1; return second }
            try require(quiet.text == brief.text && retries == 6, "quiet gaps alone do not trigger re-recognition")
            var middle = PhraseReview()
            let clause = answer("明日は駅前に集合してください。")
            _ = middle.display(brief, samples: 52_000)
            _ = middle.display(clause, samples: 108_000)
            var longer = answer("お知らせです。持ち物は折りたたみ傘と筆記用具です。")
            longer.splits = 1
            let restored = answer("お知らせです。明日は駅前に集合してください。持ち物は折りたたみ傘と筆記用具です。")
            let single = middle.resolve(longer, phrase: file) { _ in restored }
            try require(single.text == longer.text, "a single different draft is insufficient to replace a longer final")
            _ = middle.display(clause, samples: 128_000)
            let recovered = middle.resolve(longer, phrase: file) { plan in
                guard plan == .around([52_000, 108_000]) else { throw Problem("wrong boundaries") }
                return restored
            }
            try require(recovered.text == restored.text, "recover a stable interior clause even after an earlier cap split")
            longer.splits = 3
            let bounded = middle.resolve(longer, phrase: file) { _ in restored }
            try require(bounded.incomplete && bounded.text == longer.text &&
                        middle.reference(for: bounded, samples: file.samples.count) == clause.text,
                        "no extra windows after full cap recovery, retain comparison")
        }
        do {
            var drafts = DraftRows(), screen = [Line]()
            let first = UUID(), other = UUID()
            func row(_ id: UUID, _ source: Track, _ time: Double, _ text: String, _ preview: Bool) -> Line {
                Line(id: id, track: source, start: time, end: time + 1, text: text, preview: preview)
            }
            let old = drafts.replace([row(first,.mic,0,"a",true), row(UUID(),.mic,2,"b",true)], in: &screen)
            _ = drafts.replace([row(other,.system,1,"other",true)], in: &screen)
            let changed = drafts.replace([row(first,.mic,0,"a2",true), row(UUID(),.mic,2.5,"b2",true),
                                          row(UUID(),.mic,3,"c",true)], in: &screen)
            try require(screen.map(\.text) == ["a2","other","b2","c"] && old[1].id == changed[1].id,
                        "independent multi-turn drafts retain stable IDs and chronological order")
            try require(Transcript.render(screen).isEmpty, "tentative speakers and words excluded from export")
            _ = drafts.replace([row(first,.mic,0,"final",false)], in: &screen)
            try require(screen.map(\.text) == ["final","other"] && Transcript.render(screen) == "final",
                        "a shrinking final replaces every draft turn without duplicating pasted text")
        }
        if CommandLine.arguments.contains("--unit") { return }
        guard CommandLine.arguments.count >= 4 else { throw Problem("Expected MODEL_DIR JAPANESE_AUDIO ENGLISH_AUDIO") }
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let speech = URL(fileURLWithPath: CommandLine.arguments[2])
        let file = try AVAudioFile(forReading: speech)
        let mono = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(file.length))!
        try file.read(into: mono)
        let resampler = Resampler()
        let samples = try resampler.convert(mono) + resampler.drain()
        if let i = CommandLine.arguments.firstIndex(of: "--haas") {
            guard i + 1 < CommandLine.arguments.count else { throw Problem("Expected --haas MODEL_DIRECTORY") }
            try checkHaasInference(samples, root: root, directory: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
        }
        let other = try AVAudioFile(forReading: URL(fileURLWithPath: CommandLine.arguments[3]))
        let otherBuffer = AVAudioPCMBuffer(pcmFormat: other.processingFormat, frameCapacity: UInt32(other.length))!
        try other.read(into: otherBuffer)
        let voiceB = try resampler.convert(otherBuffer) + resampler.drain()
        if CommandLine.arguments.contains("--compare") {
            try OverlapProbe.compare(samples, voiceB, directory: root)
            return
        }
        var conversation = samples
        let secondStart = max(0, samples.count - 18500)
        conversation += Array(repeating: Float(0), count: voiceB.count)
        for (i, x) in voiceB.enumerated() { conversation[secondStart + i] += x }
        conversation.removeLast(samples.count - secondStart)
        do {
            let incremental = try Nemotron(directory: root)
            let id = UUID()
            var firstLabel = 0.0, secondLabel = 0.0
            for n in stride(from: 20480, to: conversation.count, by: 20480) {
                let turns = try incremental.identify(Phrase(id: id, track: .mic, start: 0,
                                                           samples: Array(conversation.prefix(n)), preview: true))
                if !turns.isEmpty && firstLabel == 0 { firstLabel = Double(n)/16000 }
                if Set(turns.map(\.speaker)).count >= 2 && secondLabel == 0 { secondLabel = Double(n)/16000 }
            }
            let committed = try incremental.identify(Phrase(id: id, track: .mic, start: 0, samples: conversation))
            let batch = try incremental.identify(conversation, track: .system)
            print("Provisional labels", firstLabel, secondLabel, "second voice onset", Double(secondStart)/16000,
                  "previous earliest", Double(conversation.count)/16000, "segments", committed.count,batch.count)
            try require(firstLabel > 0 && firstLabel <= 2.56 && secondLabel > 0 && secondLabel < Double(conversation.count)/16000,
                        "speaker labels resolve before end of overlapping speech")
            try require(committed == batch, "incremental and one-shot speaker boundaries agree after commit")
            let longID = UUID()
            let long = samples + voiceB + samples
            _ = try incremental.identify(Phrase(id: longID, track: .mic, start: 13,
                                               samples: Array(long.prefix(424*512)), preview: true))
            let cut = Array(long.prefix(Segmenter.safePrefix+256))
            let trimmed = try incremental.identify(Phrase(id: longID, track: .mic, start: 13, samples: cut))
            let reference = try incremental.identify(cut, track: .system)
            try require(trimmed == reference, "long utterance can cut earlier than last preview without double feeding")
            try incremental.finish()
        }
        let model = try Nemotron(directory: root)
        let turnsA = try model.identify(samples, track: selected.track)
        let turnsB = try model.identify(voiceB, track: selected.track)
        let again = try model.identify(samples, track: selected.track)
        let independent = try model.identify(voiceB, track: call.track)
        try model.finish()
        func mainSpeaker(_ turns: [Turn]) -> Int? {
            turns.max { ($0.end - $0.start) < ($1.end - $1.start) }?.speaker
        }
        print("Nemotron A / B / A / other track", [turnsA, turnsB, again, independent].map { mainSpeaker($0) ?? 0 })
        try require(mainSpeaker(turnsA) == 1 && mainSpeaker(turnsB) == 2 && mainSpeaker(again) == 1,
                    "Nemotron recognizes two distinct synthesized voices and remembers the first")
        try require(mainSpeaker(independent) == 1, "speaker state independent by application")
        do {
            let offline = try Nemotron(directory: root)
            let silence = [Float](repeating: 0, count: 16000)
            let audio = samples + silence + voiceB + silence
            let repeats = 1 + 32 * 16000 / audio.count
            var covered: Int64 = 0
            for _ in 0..<repeats {
                for i in stride(from: 0, to: audio.count, by: 8192) {
                    let end = min(i + 8192, audio.count)
                    let next = try offline.appendFile(Array(audio[i..<end]))
                    if next < covered { throw Problem("Offline timeline moved backwards") }
                    covered = next
                }
            }
            try require(covered > 0, "offline model publishes progress before end of file")
            let first = Phrase(track: .file, start: 0, samples: samples)
            let beforeFlush = try offline.fileTurns(for: first)
            try offline.finish()
            let offset = (repeats - 1) * audio.count
            let lastA = Phrase(track: .file, start: Double(offset) / 16000, samples: samples)
            let lastB = Phrase(track: .file, start: Double(offset + samples.count + silence.count) / 16000, samples: voiceB)
            let a = try offline.fileTurns(for: lastA), b = try offline.fileTurns(for: lastB)
            try require(!a.isEmpty && !b.isEmpty && mainSpeaker(a) == mainSpeaker(beforeFlush) &&
                        mainSpeaker(a) != mainSpeaker(b), "offline labels survive natural silence, chunk boundaries and flush")
            try require(b.allSatisfy { $0.start >= 0 && $0.start < $0.end && $0.end <= voiceB.count / 16 },
                        "absolute file times map to local clip boundaries")
        }
        try require(abs(Double(samples.count) / 16000 - Double(file.length) / file.processingFormat.sampleRate) < 0.02,
                    "16 kHz resampling preserves duration")

        for interleaved in [false, true] {
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2,
                                       interleaved: interleaved)!
            let stereo = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480)!
            stereo.frameLength = 480
            for i in 0..<480 {
                let sample = Float(sin(Double(i) * .pi / 18))
                stereo.floatChannelData![0][i * stereo.stride] = 0
                stereo.floatChannelData![1][i * stereo.stride] = sample
            }
            var flat = [Float]()
            for _ in 0..<100 {
                let copy = ownedBuffer(stereo.audioBufferList, format: format)!
                flat += try resampler.convert(copy)
            }
            flat += try resampler.drain()
            try require(abs(flat.count - 16000) <= 1 && (flat.max() ?? 0) > 0.25,
                        "48 kHz stereo, right-channel only, interleaved=\(interleaved)")
        }

        var commit = [Phrase]()
        var drafts = [Phrase]()
        let seg = try Segmenter(directory: root, track: .mic, previews: true) {
            if $0.preview { drafts.append($0) } else { commit.append($0) }
        }
        let quiet = [Float](repeating: 0, count: 32000)
        try seg.feed(quiet, at: 0)
        try seg.finish()
        try require(commit.isEmpty && drafts.isEmpty, "silence produces no transcript")
        let stream = samples + quiet + samples
        for i in stride(from: 0, to: stream.count, by: 337) {
            try seg.feed(Array(stream[i..<min(stream.count, i + 337)]), at: Double(i) / 16000)
        }
        try seg.finish()
        try require(commit.count >= 2 && commit.last!.end > Double(stream.count) / 16000 - 0.7,
                    "pause separates utterances and stop flushes the tail")
        try require(!drafts.isEmpty && drafts.allSatisfy { draft in commit.contains { $0.id == draft.id } },
                    "provisional IDs are finalized")
        let firstDraft = drafts.first.map { $0.end - $0.start } ?? 100
        print("First preview audio", firstDraft)
        try require(firstDraft <= 1.30, "first provisional decode after at most 1.3 s of buffered speech on fixture")
        commit.removeAll()
        let dense = Array(samples[8000..<(samples.count - 8000)])
        for i in 0..<5 { try seg.feed(dense, at: Double(dense.count * i) / 16000) }
        try seg.finish()
        try require(commit.count >= 3 && commit.allSatisfy { $0.samples.count <= 456 * 512 + 256 },
                    "long speech remains bounded")
        try require(commit.allSatisfy { ph in
            ph.voiceCenters.allSatisfy { (0..<ph.samples.count).contains($0) } &&
                ph.voiceCenters == Array(Set(ph.voiceCenters)).sorted()
        } && commit.first!.voiceCenters.count > 10, "voice evidence stays inside each cut")
        let line = Line(id: UUID(), track: .mic, start: 61.123, end: 62.3, text: "テスト", preview: false)
        let pending = Line(id: UUID(), track: .mic, start: 62.5, end: 65, text: "未確定", preview: true)
        try require(Transcript.render([line, pending], subtitle: true) == "1\n00:01:01,123 --> 00:01:02,300\nテスト\n",
                    "SRT timestamps and exclusion of unfinished text")

        // Force the real C library to return status 18 on a short, known clip.
        do {
            let small = try Decoder(directory: root, contextLimit: 32)
            let partial = try small.decode(samples, clean: true, language: .auto, timing: false, splitsLeft: 0)
            try require(partial.incomplete && !partial.text.isEmpty, "generation cap returns a marked partial result")
            let recovered = try small.decode(samples, clean: true, language: .auto, timing: true)
            print("Recovered", recovered.text, recovered.splits)
            try require(!recovered.incomplete && recovered.splits > 0 && recovered.text.contains("日本語") &&
                        recovered.text.contains("会議") && (recovered.words.last?.end ?? 0) > 4000,
                        "split at quiet boundary, preserve both halves and word offsets")
            let next = try small.decode(Array(samples.prefix(45_000)), clean: true, language: .auto, timing: false)
            try require(!next.incomplete && next.text.contains("こんにちは"), "next utterance succeeds in the same session")
            small.close()
            small.close()
            let closed = try? small.decode(samples, clean: true, language: .auto, timing: false)
            try require(closed == nil, "explicit shutdown is idempotent and rejects decoding after close")
        }

        do {
            // Even the smallest split cannot finish with this test limit.
            // Both sides of the pause must still reach the event consumer.
            let capped = try Decoder(directory: root, contextLimit: 12)
            var done = false, errors = [String](), incomplete = [Double](), committed = 0
            let forced = try Pipeline(directory: root, decoder: capped, clean: true, tracks: [.system], diarize: false) { event in
                switch event {
                case let .incomplete(_, start): incomplete.append(start)
                case .performance: committed += 1
                case let .failure(message): errors.append(message)
                case .done: done = true
                default: break
                }
            }
            let buffer = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!,
                                          frameCapacity: UInt32(stream.count))!
            buffer.frameLength = UInt32(stream.count)
            stream.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: stream.count) }
            forced.startClock()
            forced.receive(.system, buffer: buffer, uptime: ProcessInfo.processInfo.systemUptime + Double(stream.count)/16000)
            forced.stop()
            let limit = Date().addingTimeInterval(120)
            while !done && Date() < limit { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            try require(done && errors.isEmpty && incomplete.count >= 2 && committed >= 2,
                        "persistent caps warn per phrase without stopping the live pipeline")
        }
        do {
            let engine = try Decoder(directory: root)
            let ja = try engine.decode(samples, clean: true, language: .ja, timing: true)
            let auto = try engine.decode(voiceB, clean: true, language: .auto, timing: true)
            let en = try engine.decode(voiceB, clean: true, language: .en, timing: true)
            let mixed = try engine.decode(samples + voiceB, clean: true, language: .auto, timing: false)
            print("JA / Auto / EN / Mixed", ja.text, auto.text, en.text, mixed.text)
            try require(ja.text.contains("日本語") && ja.words.count > 5, "Japanese fixed with timestamps")
            try require([auto, en].allSatisfy { $0.text.contains("meeting") && $0.text.allSatisfy(\.isASCII) && $0.words.count > 10 },
                        "English after Japanese in same session, auto and fixed English")
            try require(mixed.text.contains("日本語") && mixed.text.contains("meeting"), "one clip containing Japanese and English")
            var perf = Performance()
            var tagged = Set<Track>()
            var done = false
            var text = ""
            var errors = [String]()
            var tracks = Set<Track>()
            var labels = [Int]()
            var recordings = [URL]()
            func observe(_ event: Event) {
                switch event {
                case let .lines(rows):
                    for line in rows where !line.preview {
                        labels += line.speakers ?? []
                        if line.speakers != nil { tagged.insert(line.track) }
                        text += line.text
                        if !line.text.isEmpty { tracks.insert(line.track) }
                    }
                case let .performance(sample): perf.add(sample)
                case let .failure(error), let .recordingIssue(error): errors.append(error)
                case let .recorded(url): recordings.append(url)
                case let .warning(error): errors.append(error)
                case .done: done = true
                default: break
                }
            }
            func wait() throws {
                let deadline = Date().addingTimeInterval(90)
                while !done && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
                guard done, errors.isEmpty else { throw Problem("timeout/error \(errors)") }
            }
            if CommandLine.arguments.contains("--overlap") {
                // Simulate Core Audio delivery at normal speed without a mic.
                let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
                var timeline = [Line](), pending = DraftRows()
                var firstLabel: Double?, secondLabel: Double?, firstFinal: Double?
                var start = 0.0
                let pipeline = try Pipeline(directory: root, decoder: engine, clean: true, tracks: [.system]) { event in
                    observe(event)
                    guard case .lines(let rows) = event else { return }
                    _ = pending.replace(rows, in: &timeline)
                    let elapsed = ProcessInfo.processInfo.systemUptime - start
                    let speakers = Set(rows.flatMap { $0.speakers ?? [] })
                    print("overlap",elapsed,rows.count,speakers.sorted(),rows.first?.preview == true ? "draft" : "final")
                    if rows.first?.preview == true {
                        if !speakers.isEmpty && firstLabel == nil { firstLabel = elapsed }
                        if speakers.count > 1 && secondLabel == nil { secondLabel = elapsed }
                    } else if firstFinal == nil { firstFinal = elapsed }
                }
                pipeline.startClock()
                start = ProcessInfo.processInfo.systemUptime
                for i in stride(from: 0, to: conversation.count, by: 1024) {
                    let count = min(1024,conversation.count-i)
                    let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(count))!
                    buf.frameLength = UInt32(count)
                    conversation[i..<(i+count)].withUnsafeBufferPointer { buf.floatChannelData![0].update(from:$0.baseAddress!,count:count) }
                    let deadline = start + Double(i+count)/16000
                    RunLoop.current.run(until:Date().addingTimeInterval(max(0, deadline-ProcessInfo.processInfo.systemUptime)))
                    pipeline.receive(.system, buffer: buf, uptime: deadline)
                }
                pipeline.stop()
                try wait()
                try require(firstLabel != nil && secondLabel != nil && (secondLabel ?? 100) < (firstFinal ?? 0),
                            "multi-speaker preview visible during speech")
                try require(timeline.allSatisfy { !$0.preview } && !timeline.isEmpty &&
                            timeline.map(\.text).joined() == text, "no stale preview IDs left after stop")
                return
            }
            if CommandLine.arguments.contains("--long") {
                // One continuous simulated playback stream, including VAD and
                // diarization. Accelerate the clock only as far as recognition permits.
                var lastEnd = 0.0, count = 0
                let long = try Pipeline(directory: root, decoder: engine, clean: true, tracks: [.system]) { event in
                    observe(event)
                    if case .lines(let rows) = event, let row = rows.last, !row.preview {
                        lastEnd = row.end
                        count += 1
                    }
                    if case .incomplete = event { errors.append("unrecovered clip") }
                }
                long.startClock()
                let start = ProcessInfo.processInfo.systemUptime
                var position = 0.0
                let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
                for i in 0..<66 {
                    let pcm = (i % 2 == 0 ? samples : voiceB) + quiet
                    let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(pcm.count))!
                    buf.frameLength = UInt32(pcm.count)
                    pcm.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: pcm.count) }
                    position += Double(pcm.count) / 16000
                    let previous = count
                    long.receive(.system, buffer: buf, uptime: start + position)
                    let limit = Date().addingTimeInterval(40)
                    while count == previous && errors.isEmpty && Date() < limit {
                        RunLoop.current.run(until: Date().addingTimeInterval(0.025))
                    }
                    try require(count > previous && errors.isEmpty, "simulated live \(i + 1) at \(Int(position))s")
                }
                long.stop()
                try wait()
                try require(lastEnd > 480 && lastEnd > position - 4, "long playback reaches final phrase at \(lastEnd)s")
                return
            }
            try checkLiveReconfiguration(root: root, engine: engine, ja: samples, en: voiceB)
            try checkSwitchRecording(root: root, engine: engine, ja: samples, en: voiceB)
            let run = try Pipeline(directory: root, decoder: engine, clean: true, tracks: [.file], diarize: true, callback: observe)
            run.read(speech)
            try wait()
            print("Cohere Transcribe 2", engine.backend, text, perf.total?.factor ?? 0, "x")
            try require(labels.contains(1), "Nemotron and Cohere 2B alignment in file pipeline")
            try require(text.contains("日本語") && text.contains("音声認識") && text.contains("会議"), "Japanese file, 2B")
            try require((perf.total?.factor ?? 0) > 0 && (perf.total?.charactersPerSecond ?? 0) > 0,
                        "inference performance in file pipeline")
            do {
                tracks.removeAll()
                done = false
                let live = try Pipeline(directory: root, decoder: engine, clean: false,
                                        tracks: [.mic, selected.track, call.track], diarize: true, callback: observe)
                live.startClock()
                let time = ProcessInfo.processInfo.systemUptime + Double(file.length) / file.processingFormat.sampleRate
                live.receive(.mic, buffer: mono, uptime: time)
                live.receive(selected.track, buffer: mono, uptime: time)
                live.receive(call.track, buffer: mono, uptime: time)
                live.stop()
                try wait()
                try require(tracks == [.mic, selected.track, call.track], "microphone and two simulated apps, immediate stop")
                tracks.removeAll()
                done = false
                try require(tagged == [.file,.mic,selected.track,call.track], "all tracks diarized including meeting mic")
                try require(recordings.isEmpty, "no audio file by default")
                let video = try Pipeline(directory: root, decoder: engine, clean: true, tracks: [.system],
                                         diarize: false, recordingFolder: folder, callback: observe)
                video.startClock()
                video.receive(.system, buffer: mono, uptime: time)
                video.checkForPause(at: time + 1.1)
                let deadline = Date().addingTimeInterval(15)
                while tracks.isEmpty && Date() < deadline {
                    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
                }
                try require(tracks == [.system] && !done, "paused playback commits before stop without silence callbacks")
                video.stop()
                try wait()
                let written = try recordings.first.map { try AVAudioFile(forReading: $0).length } ?? 0
                try require(recordings.count == 1 && abs(Int(written) - samples.count) < 320,
                            "live capture saves resampled input including short converter tail")
                try require(!tagged.contains(.system), "diarization off produces no speaker labels")
                tracks.removeAll()
                done = false
                let meeting = try Pipeline(directory: root, decoder: engine, clean: false, tracks: [.system, .mic],
                                           diarize: true, callback: observe)
                meeting.startClock()
                let end = ProcessInfo.processInfo.systemUptime + Double(file.length) / file.processingFormat.sampleRate
                meeting.receive(.system, buffer: mono, uptime: end)
                meeting.receive(.mic, buffer: mono, uptime: end + 0.05)
                meeting.stop()
                try wait()
                try require(tracks == [.system], "identical delayed mic playback appears only once in a meeting")
            }
        }
    }

    static func checkIncrementalUpdates() throws {
        var screen = [Line](), changes = DraftRows(), index = TranscriptIndex()
        let session = UUID(), a = UUID(), b = UUID()
        func line(_ id: UUID, _ start: Double, _ source: Track, _ text: String, _ preview: Bool) -> Line {
            Line(id: id, track: source, start: start, end: start + 1, text: text, preview: preview, session: session)
        }
        let batches = [
            [line(a, 0, .mic, "こんにちは", true), line(UUID(), 2, .mic, "次", true)],
            [line(b, 1, .system, "Yes", true)],
            [line(a, 0, .mic, "こんにちは。", false)],
            [line(b, 1, .system, "", false)],
            [line(UUID(), 3, .mic, "おはよう", false)],
            [line(UUID(), 2, .system, "Hello", false)]
        ]
        for batch in batches {
            let before = screen
            let update = changes.replace(batch, in: &screen)
            index.update(screen, batch: update, change: changes)
            var reference = TranscriptIndex()
            reference.rebuild(screen)
            try require(reference.characters == index.characters && reference.markers == index.markers &&
                        before.prefix(changes.changedFrom) == screen.prefix(changes.changedFrom),
                        "changed suffix matches full reindex after a multi-track update")
        }
        var buffer = DictationBuffer()
        let before = Transcript.render(screen, subtitle: true)
        let ignored = buffer.append([line(UUID(), 0, .mic, "draft", true)])
        let first = buffer.append([line(UUID(), 0, .mic, "Private", false)])
        let next = buffer.append([line(UUID(), 1, .mic, "message", false)])
        try require(ignored.isEmpty && first == "Private" && next == " message" &&
                    buffer.text == "Private message" && before == Transcript.render(screen, subtitle: true) &&
                    !before.contains("Private"), "editor dictation buffer excludes drafts and stays outside SRT")
    }

    static func checkPrivateFiles(_ folder: URL) throws {
        let url = folder.appendingPathComponent("example.srt")
        let prefix = "1\n00:00:00,000 --> 00:00:01,000\n"
        let session = UUID()
        func read(_ file: URL) throws -> Subtitles {
            try Subtitles.read(file, duration: 2, session: session, origin: 0)
        }
        try PrivateOutput.save(prefix + "first", to: url)
        try PrivateOutput.save(prefix + "second", to: url)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let restored = try read(url)
        try Subtitles.validateExport(Transcript.render(restored.rows, subtitle: true), rows: restored.rows)
        for value in ["text\n\nnext", String(repeating: "x", count: Subtitles.bodyLimit + 1)] {
            var invalid = restored.rows
            invalid[0].text = value
            let output = Transcript.render(invalid, subtitle: true)
            var rejected = false
            do {
                try Subtitles.validateExport(output, rows: invalid)
                try PrivateOutput.save(output, to: url)
            } catch { rejected = true }
            let original = try read(url)
            try require(rejected && original.rows.first?.text == "second", "unreadable SRT edits cannot overwrite an export")
        }
        try require(attrs[.posixPermissions] as? Int == 0o600 && restored.rows.first?.text == "second",
                    "atomic subtitle replacement retains private permissions")
        let link = folder.appendingPathComponent("linked.srt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        try require((try? read(link)) == nil && (try? read(folder)) == nil, "skip links and non-regular subtitle inputs")
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(Subtitles.byteLimit+1))
        try handle.close()
        try require((try? read(url)) == nil, "refuse oversized files before decoding")
        for count in [8,9] {
            let actors = (1...count).map(String.init).joined(separator: "＋")
            try PrivateOutput.save(prefix + "【Mac · \(actors)】test", to: url)
            let parsed = try? read(url)
            try require((parsed != nil) == (count == 8), "speaker count boundary \(count)")
        }
        for size in [Subtitles.bodyLimit,Subtitles.bodyLimit+1] {
            try PrivateOutput.save(prefix + String(repeating: "x", count: size), to: url)
            let parsed = try? read(url)
            try require((parsed != nil) == (size == Subtitles.bodyLimit), "body size boundary \(size)")
        }
    }

    static func checkJapaneseTiming(_ phrase: Phrase) throws {
        let source = "行きますか？はい、行きます。"
        let coarse = [TimedWord(text: source, start: 0, end: 2000)]
        let tokens = ["行き", "ます", "か", "はい", "行き", "ます"].enumerated().map { i, text in
            TimedWord(text: text, start: i * 300, end: i * 300 + 250)
        }
        let aligned = TimedWord.refine(coarse, text: source, detail: Recognition(text: "行きますか、はい行きます", words: tokens))
        let rows = SpeakerAlignment.split(phrase: phrase, text: source, words: aligned, turns: [
            Turn(speaker: 1, start: 0, end: 880), Turn(speaker: 2, start: 900, end: 2000)])
        try require(rows.map(\.text) == ["行きますか？", "はい、行きます。"] && rows.last?.speakers == [2],
                    "borrow matching token times despite punctuation and repeated words")
        let prefixed = Recognition(text: "先に。", words: []).joined(
            with: Recognition(text: source, words: aligned), offsetMS: 420)
        try require(prefixed.words[3].characterOffset == 9 && prefixed.words[3].start == 1320,
                    "retry shifts both time and character offsets")
        let bad = "明日は雪が降りますよ"
        let fallback = TimedWord.refine(coarse, text: bad, detail: Recognition(text: "行きますか、はい行きます", words: tokens))
        try require(fallback.count == 1, "different recognition does not supply timing")
        let partial = TimedWord.refine(coarse, text: source, detail: Recognition(text: source, words: tokens, incomplete: true))
        try require(partial.count == 1, "partial timing pass cannot replace the original")
    }
}
