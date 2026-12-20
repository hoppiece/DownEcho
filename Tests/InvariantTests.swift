import Foundation

extension Tests {
    private static func checkMicrophoneLanguage() throws {
        var language = MicrophoneLanguageContext()
        let long = [Float](repeating: 0, count: 32_000)
        let short = Phrase(track: .mic, start: 6, samples: [Float](repeating: 0, count: 12_000))
        func selected(_ phrase: Phrase, model: ASRModel = .cohere, requested: SpeechLanguage = .auto) -> SpeechLanguage {
            var review = PhraseReview()
            return language.prepare(phrase, model: model, requested: requested, review: &review)
        }
        let first = Phrase(track: .mic, start: 0, samples: long)
        let second = Phrase(track: .mic, start: 3, samples: long)
        language.observe(first, text: "こんにちは。", requested: .auto)
        try require(selected(short) == .auto, "One utterance does not force Japanese")
        language.observe(second, text: "おはようございます。", requested: .auto)
        let padded = Phrase(track: .mic, start: 4.84, samples: short.samples)
        try require(selected(padded) == .ja, "Shared pre-roll retains recent Japanese context")
        language.observe(padded, text: "うん。", requested: .auto)
        let preview = Phrase(track: .mic, start: 6, samples: short.samples, preview: true)
        try require(selected(short) == .ja && selected(preview) == .auto &&
                    selected(Phrase(track: .mic, start: 6, samples: long)) == .auto &&
                    selected(Phrase(track: .system, start: 6, samples: short.samples)) == .auto &&
                    selected(Phrase(track: .mic, start: 36, samples: short.samples)) == .auto &&
                    selected(short, model: .haas, requested: .auto) == .auto &&
                    selected(short, model: .cohere, requested: .en) == .en,
                    "Only recent short auto-detected Cohere microphone finals use Japanese context")
        // An automatic draft can be much longer in English than its final
        // Japanese equivalent. The short final is below the retry threshold.
        let final = Phrase(track: .mic, start: 6, samples: [Float](repeating: 0, count: 46 * 512))
        var review = PhraseReview()
        let draft = Recognition(text: "Yes, that's right.", words: [])
        let reply = Recognition(text: "そうですね。", words: [])
        _ = review.display(draft, samples: 40 * 512)
        let before = review.resolve(reply, phrase: final) { _ in reply }
        try require(before.incomplete, "The mismatched draft would trigger loss detection")
        let choice = language.prepare(final, model: .cohere, requested: .auto, review: &review)
        let after = review.resolve(reply, phrase: final) { _ in reply }
        try require(choice == .ja && !after.incomplete && review.reference(for: before, samples: final.samples.count) == nil,
                    "A language override discards incompatible draft evidence")
        _ = review.display(draft, samples: 40 * 512)
        _ = language.prepare(final, model: .cohere, requested: .en, review: &review)
        try require(review.resolve(reply, phrase: final) { _ in reply }.incomplete,
                    "Unchanged recognition language preserves draft loss detection")

        let initial = RecognitionOptions(clean: false, diarize: true, language: .auto)
        let policy = RecognitionPolicy(initial)
        policy.microphoneLanguage = language
        _ = policy.resolve(preview)
        policy.update(RecognitionOptions(clean: false, diarize: true, language: .en))
        policy.update(initial)
        var pending = preview
        pending.preview = false
        _ = policy.resolve(pending)
        try require(policy.microphoneLanguage.prepare(pending, model: .cohere, requested: .auto, review: &review) == .ja,
                    "An in-flight microphone phrase keeps its original settings")
        _ = policy.resolve(short)
        try require(policy.microphoneLanguage.prepare(short, model: .cohere, requested: .auto, review: &review) == .auto,
                    "Switching languages in silence clears context before the next microphone phrase")

        var explicit = language
        explicit.observe(short, text: "はい。", requested: .ja)
        try require(explicit.prepare(short, model: .cohere, requested: .auto, review: &review) == .auto,
                    "An explicitly selected language cannot seed automatic detection")
        language.observe(Phrase(track: .mic, start: 7, samples: long), text: "株式会社日本電気", requested: .auto)
        try require(selected(Phrase(track: .mic, start: 10, samples: short.samples)) == .ja &&
                    selected(Phrase(track: .mic, start: 36, samples: short.samples)) == .auto,
                    "Kanji alone neither clears nor renews the hint")
        language.observe(Phrase(track: .mic, start: 10, samples: long), text: "Let us begin.", requested: .auto)
        try require(selected(Phrase(track: .mic, start: 13, samples: short.samples)) == .auto,
                    "A new language resets the microphone hint")
    }

    // Fixed inputs make a failed iteration reproducible without audio or a device.
    static func checkInvariants() throws {
        try checkMicrophoneLanguage()
        var seed: UInt64 = 0xD0_EC_10
        func pick(_ count: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int(seed >> 32) % count
        }
        let session = UUID(), other = UUID()
        let texts = ["か\u{3099}", "こんにちは。", "👩🏾‍💻", "sound", "OK?", "🎙️", "ﬁrst", "日本語 English"]
        let labels: [[Int]?] = [nil, [], [1], [1], [1, 2], [2]]
        var rows = [Line]()
        var layout = TranscriptLayout()
        for i in 0..<400 {
            let index = pick(rows.count + 1)
            let new = Line(id: UUID(), track: pick(4) == 0 ? .mic : .system,
                           start: Double(i), end: Double(i+1), text: texts[pick(texts.count)],
                           preview: pick(4) == 0, speakers: labels[pick(labels.count)],
                           session: pick(5) == 0 ? other : session)
            if index < rows.count && pick(4) == 0 {
                rows.remove(at: index)
            } else if index < rows.count && pick(3) == 0 {
                rows[index].text = new.text
                rows[index].preview.toggle()
                rows[index].incomplete.toggle()
                rows[index].speakers = new.speakers
            } else {
                rows.insert(new, at: index)
            }
            _ = layout.update(rows, from: index)
            var reference = TranscriptLayout()
            _ = reference.update(rows, from: 0)
            guard reference.positions == layout.positions,
                  reference.blocks.map(\.text) == layout.blocks.map(\.text),
                  reference.blocks.map(\.continuation) == layout.blocks.map(\.continuation),
                  layout.blocks.flatMap(\.lines) == rows,
                  layout.blocks.allSatisfy({ block in
                      block.ranges.count == block.lines.count && zip(block.lines, block.ranges).allSatisfy {
                          (block.text as NSString).substring(with: $1) == $0.text
                      }
                  }) else { throw Problem("layout mismatch at edit \(i)") }
        }
        try require(true, "400 mixed edits preserve UTF-16 highlights and match rebuilding from scratch")

        let phrase = Phrase(track: .system, start: 10, samples: [Float](repeating: 0, count: 32000))
        for i in 0..<150 {
            let tokens = (0..<10).map { _ in texts[pick(texts.count)] }
            let text = tokens.joined(separator: " ")
            let words = tokens.enumerated().compactMap { j, word -> TimedWord? in
                if pick(4) == 0 { return nil }
                return TimedWord(text: word, start: j * 200, end: j * 200 + 50 + pick(180))
            }
            let turns = (0..<8).map { _ -> Turn in
                let start = pick(2000)
                return Turn(speaker: 1 + pick(3), start: start, end: start + 50 + pick(800))
            }
            let split = SpeakerAlignment.split(phrase: phrase, text: text, words: words, turns: turns)
            guard split.map(\.text).joined().utf8.elementsEqual(text.utf8), split.first?.id == phrase.id,
                  split.first?.start == phrase.start, split.last?.end == phrase.end,
                  split.allSatisfy({ $0.track == phrase.track && $0.end > $0.start }),
                  zip(split, split.dropFirst()).allSatisfy({ $0.end == $1.start }) else {
                throw Problem("lost text or broken timeline in alignment \(i)")
            }
        }
        try require(true, "150 overlapping speaker assignments with missing anchors preserve every UTF-8 byte and the full interval")

        let offset = 3601.25
        rows = (0..<300).map { i -> Line in
            let start = offset + Double(i / 2) / 4
            return Line(id: UUID(), track: i.isMultiple(of: 2) ? .mic : .system,
                        start: start, end: start + Double(1 + pick(3000)) / 1000,
                        text: texts[pick(texts.count)], preview: pick(8) == 0,
                        speakers: [1, 2], session: pick(6) == 0 ? other : session)
        }
        let clip = MediaClip(id: session, url: URL(fileURLWithPath: "/example.wav"), origin: offset, rows: rows)
        let final = rows.filter { $0.session == session && !$0.preview }
        for time in clip.cues.flatMap({ [$0.start, $0.end, $0.end.nextDown] }) {
            let expected = final.filter { $0.start - offset <= time && time < $0.end - offset }
            guard Set(clip.active(at: time).map(\.id)) == Set(expected.map(\.id)) else {
                throw Problem("replay mismatch at \(time)")
            }
        }
        try require(true, "overlapping replay matches a linear scan at every boundary, excluding other sessions and drafts")
        let srt = Transcript.render(final, subtitle: true, origin: offset)
        let parsed = try Subtitles.parse("\u{FEFF}" + srt.replacingOccurrences(of: "\n", with: "\r\n"),
                                         duration: 42, session: session, origin: offset)
        try require(parsed.rows.count == final.count && zip(parsed.rows, final).allSatisfy {
            $0.text == $1.text && $0.track == $1.track && $0.speakers == $1.speakers &&
            abs($0.start - $1.start) < 0.00051 && abs($0.end - $1.end) < 0.00051
        }, "SRT preserves equal starts, overlaps and millisecond timing across recording offsets")
        for time in ["00::00:00", "00:00:1e0", "00:00:+01", ":00:00:01", "00:00:00..1", "00:00:01:"] {
            let bad = "\(time) --> 00:00:02,000\nexample\n"
            if (try? Subtitles.parse(bad, duration: 5, session: session, origin: 0)) != nil {
                throw Problem("accepted malformed subtitle time \(time)")
            }
        }
        try require(true, "malformed subtitle timestamps cannot silently shift cues")
    }
}
