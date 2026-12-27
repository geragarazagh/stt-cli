import Foundation

// MARK: engine

// Whisper writes in the manner of the text before it, so an example of punctuation helps only in the language being
// spoken: measured on 40 real sentences, a Russian example on Ukrainian speech took errors from 9.7 % to 16.7 %, and an
// English one on Russian from 3.2 % to 21.7 %. Whisper names the language after a first run with no example.
nonisolated(unsafe) var punctuationExamples = [
    "ru": "Привет, как дела? Всё хорошо, спасибо. Ну, давай.",
    "uk": "Привіт, як справи? Усе добре, дякую. Ну, давай.",
    "en": "Hello, how are you? I'm fine, thanks. Well, let's go.",
    // Added only where 40 real sentences came out better with it than without.
    "de": "Hallo, wie geht's? Mir geht's gut, danke. Na dann, los.",
    "fr": "Salut, ça va ? Oui, très bien, merci. Bon, allons-y.",
    "es": "Hola, ¿cómo estás? Muy bien, gracias. Bueno, vamos.",
    "it": "Ciao, come stai? Tutto bene, grazie. Allora, andiamo.",
    "nl": "Hallo, hoe gaat het? Goed, dank je. Nou, laten we gaan.",
    "tr": "Merhaba, nasılsın? İyiyim, teşekkürler. Hadi, gidelim.",
    "ro": "Salut, ce mai faci? Sunt bine, mulțumesc. Hai, să mergem.",
    "ja": "こんにちは、お元気ですか？はい、元気です、ありがとう。じゃあ、行きましょう。",
    "zh": "你好，最近怎么样？我很好，谢谢。好，我们走吧。",
    "ar": "مرحبا، كيف حالك؟ أنا بخير، شكرا. حسنا، هيا بنا.",
]

// The dictionary's words (dictionary.swift) go first in Whisper's prompt: on 198 real dictations the 16 built-in names
// took Claude 0 > 16, GitHub 20 > 53, nothing invented in sentences that don't mention them. The engine's own vocabulary
// option refuses to work beside a prompt, so they are written into it. The built-in ones only in the languages where
// they were measured not to hurt; a person's own words everywhere, since they put them there.
nonisolated(unsafe) var nameLanguages: Set<String> = ["ru", "uk", "en", "de", "fr", "es", "nl", "tr", "ro", "pl", "sv", "vi", "ja"]

// Whisper's prompt holds 223 tokens and, when longer, keeps its END: the words at its front would go first, silently.
// So the prompt is fitted here with the model's own tokenizer: the words that fit (a person's first, then the built-in
// ones in their order), the punctuation example always, then as much of the text so far as is left, at most 200
// characters. Measured: a 230-token list left no room and took ё from 732 to 124 and the commas with it.
let promptTokens = 220, contextTokens = 40   // 3 under the limit for the leading space; 40 ≈ 140 Russian letters of context

// Everything the native library touches runs on one serial queue: a session is single-threaded.
final class Engine: @unchecked Sendable {
    let queue = DispatchQueue(label: "engine", qos: .userInitiated)

    // A dictation does not wait for the end of a file: `aheadOfFiles` puts its work in line as any other, and a file being read
    // lets through between two of its pieces (letOthersThrough) what has come meanwhile, in its order. An hour's film held
    // every dictation until its last piece, and by then another app was in front (2026-12-23). A changed setting (the
    // dictionary, the language, the model) goes the same way, or the next dictation would be read without it; the file goes on
    // with it too.
    private let lock = NSLock()
    private var waiting: [() -> Void] = [], ending = false
    func aheadOfFiles(_ work: @escaping () -> Void) {
        lock.lock(); waiting.append(work); lock.unlock()
        queue.async { _ = self.next() }
    }
    private func next() -> Bool {
        lock.lock(); let work = waiting.isEmpty ? nil : waiting.removeFirst(); lock.unlock()
        work?()
        return work != nil
    }
    /// On the engine's queue, between two pieces.
    func letOthersThrough() { while next() {} }
    /// The app is ending and waits no longer: what is being read stops at its next piece.
    func giveUp() { lock.lock(); ending = true; lock.unlock() }
    private var givenUp: Bool { lock.lock(); defer { lock.unlock() }; return ending }
    private var model: Model?
    private var session: Session?
    private var vadModel: Model?
    private var vad: VadSession?

    private var isWhisper = false
    private var language: String?
    var forced: String? { didSet { if forced != oldValue { aheads = [:] } } }   // the language chosen in the window; nil lets the model detect it
    // The dictionary, copied in on the engine's queue: own words, then the built-in ones still kept, and the replacements.
    var ownWords: [String] = [], builtIn: [String] = [], pairs: [(heard: String, written: String)] = []

    // transcribe.cpp ships Whisper's own fallback on (temperature_inc 0.2): a piece that fails its compression or
    // log-probability check is decoded again at 0.2, 0.4 ... 1.0, and when every tier fails the last one is kept. The low
    // tiers help (on 199 of his dictations, turning it off lost spoken words in 4: «просто, да, вот» became «просто»),
    // but at 0.8 and 1.0 Whisper samples nearly at random: that is where words of five languages glued together, Korean
    // and Chinese characters and a run of «ээээ» came from in a 2:32 dictation on his iPhone (2026-11-12; the same sound
    // on the Mac came out clean). So the first run keeps the library's fallback, and a piece that comes back garbled
    // (garbled() below) is decoded again with it off (temperatureInc 0) at 0, 0.2 and 0.4 only.
    //
    // Whisper: the words, an example of punctuation (without one it often writes long runs of speech with none at all),
    // and the end of the text so far, which keeps the grammar going across a cut.
    private func options(_ code: String?, after text: String) -> RunOptions {
        guard isWhisper else { return RunOptions(timestamps: .word, language: forced) }   // for a dictation's marks (marks.swift)
        return RunOptions(language: forced, family: .whisper(WhisperRunOptions(initialPrompt: prompt(code, after: text))))
    }

    private func tokens(_ s: String) -> Int { (try? model?.tokenize(" " + s).count) ?? s.utf8.count / 2 }

    // Before the language is known (the first run of a dictation) the prompt is empty, as before the dictionary.
    func prompt(_ code: String?, after text: String) -> String {
        guard let code else { return "" }
        let example = punctuationExamples[code] ?? ""
        // «<|…|>» is the model's own control mark: in the prompt it ends every recognition.
        // One of a third of the room is left out alone: it stood first and kept every word after it out with it.
        let words = (ownWords.filter { !$0.contains("<|") } + (nameLanguages.contains(code) ? builtIn : []))
            .filter { $0.utf8.count <= promptTokens / 3 || tokens($0) <= promptTokens / 3 }
        let tail = String(text.suffix(200))
        let room = promptTokens - min(tokens(tail), contextTokens)
        func head(_ n: Int) -> String { (n > 0 ? words.prefix(n).joined(separator: ", ") + ". " : "") + example }
        var lo = 0, hi = words.count   // the most words that fit, by halving: the token count grows with the number
        if tokens(head(hi)) > room {
            while hi - lo > 1 { let mid = (lo + hi) / 2; if tokens(head(mid)) <= room { lo = mid } else { hi = mid } }
            hi = lo
        }
        let fixed = head(hi)
        var context = tail
        while !context.isEmpty, tokens(fixed + " " + context) > promptTokens {
            context = String(context.dropFirst(max(1, context.count / 8)))
        }
        return context.isEmpty ? fixed : fixed + " " + context
    }

    var loaded: Bool { session != nil }

    private(set) var path: String?   // of the model loaded last; after a reading, of the one that made its text

    func load(path: String, vadPath: String? = Bundle.main.path(forResource: "silero-vad-v6.2-F32", ofType: "gguf")) throws {
        session = nil; model = nil; aheads = [:]
        if vad == nil, let vadPath {
            vadModel = try Model(path: vadPath)
            vad = try vadModel!.vadSession()
        }
        model = try Model(path: path)
        session = try model!.session()
        isWhisper = model!.arch == "whisper"
        self.path = path
    }

    // The native side asserts at exit when a Metal resource is still alive, so everything is let go first.
    func release() { aheads = [:]; session = nil; model = nil; vad = nil; vadModel = nil }

    func unload() { aheads = [:]; session = nil; model = nil }

    // `shouldGoOn` is asked between pieces, for long files: it gets the share done and false stops the job.
    func transcribe(_ pcm: [Float], shouldGoOn: ((Double) -> Bool)? = nil) throws -> String {
        try transcribeTimed(pcm, shouldGoOn: shouldGoOn).text
    }

    // The text, and the same speech as subtitle cues with times in the original sound (for the .srt beside a file). The
    // cues come from the model's own segments, moved back from the piece (silence cut out) to the file's time; a model
    // that gives no segment times gets one cue per piece.
    func transcribeTimed(_ pcm: [Float], shouldGoOn: ((Double) -> Bool)? = nil) throws -> (text: String, cues: [Cue]) {
        var p = Progress()
        try read(try pieces(pcm), into: &p, shouldGoOn: shouldGoOn)
        return finished(p)
    }

    // What has been recognised of one sound so far: the text and the cues grow piece by piece.
    private struct Progress {
        var text = ""
        var heard: String?   // the language its first piece was in: between two pieces another sound may be read (letOthersThrough)
        var spoken: String? = nil   // the language of the last piece, for the fillers that are words elsewhere
        var timed: [(start: Double, end: Double, text: String)] = []
        var count = 0   // pieces read
        var words: [TimedWord] = []   // with their times in the original sound, from a model that gives them (Parakeet)
    }

    // A piece the model could not end (it ran out of room or began to repeat itself) comes back as an error with what was
    // read up to there (`cut`). The reruns below are tried for a whole one; none, and what there is goes in with «[…]» after it,
    // so the hole is seen: one such piece of thirty seconds would otherwise throw a dictation of ten minutes away.
    private func whole(_ session: Session, _ piece: [Float], options: RunOptions) throws -> (run: Transcript, cut: Bool) {
        do { return (try session.run(piece, options: options), false) }
        catch TranscribeError.outputTruncated(_, let partial?) { return (partial, true) }
        catch TranscribeError.outputRepetition(_, let partial?) { return (partial, true) }
    }

    private func read(_ all: [([Float], [Stretch])], into p: inout Progress, shouldGoOn: ((Double) -> Bool)? = nil) throws {
        guard session != nil else { throw Failure.noModel }
        for (i, (piece, map)) in all.enumerated() {
            if givenUp { throw Failure.stopped }
            if let shouldGoOn, !shouldGoOn(Double(i) / Double(all.count)) { throw Failure.stopped }
            guard let session else { throw Failure.noModel }   // each time: another model may have been chosen since the last piece
            let last = p.heard ?? language
            // People mostly stay in one language, so the last one is tried first and a second run happens only on a change.
            let hint = prompt(forced ?? last, after: p.text)
            var (run, cut) = try whole(session, piece, options: options(forced ?? last, after: p.text))
            if isWhisper, forced == nil, p.count == 0, run.language != last {
                language = run.language
                if prompt(language, after: p.text) != hint { (run, cut) = try whole(session, piece, options: options(language, after: p.text)) }
            }
            if p.count == 0 { p.heard = language }
            // Whisper Turbo sometimes stops after a few words: «Vielen Dank.» or «Grazie.» for fifteen seconds of a speech,
            // or loops one phrase. Measured on 320 parliament speeches in eight languages (VoxPopuli): 20 pieces. The same
            // sound started 1.5 s later came out whole, so it is the decoder, not the sound. Such a piece runs again without
            // the prompt, then, if still short, at temperature 0.2 with a fixed seed (Whisper's own way out of a stuck
            // decode; it brought back 3 of the 20, the plain rerun others). Another run's text is taken only when it is twice
            // as long and 20 letters longer, so a shorter honest answer never loses to an invented tail. Three letters a
            // second is a third of slow speech, and pauses are already cut.
            // A garbled piece (garbled() below) goes the same way, with one more tier at 0.4; a rerun that reads as
            // speech replaces it whatever its length.
            let seconds = Double(piece.count) / 16000, said = forced ?? run.language ?? p.heard
            // Now and then the decoder gives nothing at all for clear speech: ten seconds at the end of a dictation of three minutes, once in
            // ten or twenty readings of the same sound (2026-12-24), and the words were gone without a sign. The same run again, prompt and
            // all, mostly brings them; then without the prompt. Over noise, where nothing is the right answer, that one invents a few words
            // («Thank you.»), so a text counts only with as many letters as speech of that length has, and without the prompt with thirty at least.
            // A film's credit alone («Продолжение следует...») is nothing too: it is dropped below. The language is left to the model, as at the
            // first try: told the one of an earlier piece, it writes other speech in that.
            func nothing(_ t: String) -> Bool { dropCredits(t.trimmingCharacters(in: .whitespacesAndNewlines)).isEmpty }
            for retry in 0..<4 where isWhisper && piece.count >= 3 * 16000 && !cut && nothing(run.text) {
                let o = retry < 2 ? options(forced ?? p.heard ?? language, after: p.text)
                    : RunOptions(language: forced, family: .whisper(WhisperRunOptions(temperature: retry == 2 ? nil : 0.2, temperatureInc: 0, seed: retry == 2 ? nil : 1)))
                let (again, againCut) = try whole(session, piece, options: o)
                // Its example of punctuation said back («Hello, how are you?») is what noise brings with the prompt.
                let echo = retry < 2 && (punctuationExamples[forced ?? p.heard ?? language ?? ""] ?? "").contains(again.text.trimmingCharacters(in: .whitespacesAndNewlines))
                if !againCut, !nothing(again.text), !echo, retry < 2 || again.text.count >= 30, !collapsed(again.text, seconds: seconds), !garbled(again.text, language: said) { run = again }
            }
            if isWhisper, piece.count >= 3 * 16000, cut || collapsed(run.text, seconds: seconds) || garbled(run.text, language: said) {
                let tier = { (t: Float?) in RunOptions(language: self.forced, family: .whisper(WhisperRunOptions(
                    temperature: t, temperatureInc: 0, seed: t == nil ? nil : 1))) }
                var silent = 0
                for o in [tier(nil), tier(0.2), tier(0.4)] {
                    let (again, againCut) = try whole(session, piece, options: o)
                    let broken = garbled(run.text, language: said), clean = !looped(again.text) && !garbled(again.text, language: said)
                    // Nothing at all reads as clean too, and one such try took the piece with it; three of three mean there is
                    // no speech in it, and the garble was the invention.
                    if again.text.trimmingCharacters(in: .whitespaces).isEmpty {
                        silent += 1
                        if silent == 3, broken { (run, cut) = (again, false) }
                        continue
                    }
                    // In place of a text the model could not end, a whole one: not the few words it stops after («Vielen Dank.»), nor much
                    // less than was already read, unless that was a loop or in part no words.
                    let whole = cut && !collapsed(again.text, seconds: seconds) && (looped(run.text) || again.text.count * 3 >= run.text.count * (broken ? 1 : 2))
                    if clean, !againCut, whole || !cut && (broken || looped(run.text)) || again.text.count >= max(2 * run.text.count, run.text.count + 20) { (run, cut) = (again, false) }
                    if !cut, !collapsed(run.text, seconds: seconds), !garbled(run.text, language: said) { break }
                }
            }
            p.spoken = forced ?? run.language ?? p.heard ?? p.spoken
            for w in run.words {
                p.words.append(TimedWord(start: original(Int(max(w.t0Ms, 0)) * 16, map), end: original(Int(max(w.t1Ms, 0)) * 16, map), text: w.text))
            }
            var t = dropCredits(run.text.trimmingCharacters(in: .whitespacesAndNewlines))
            if cut { t += t.isEmpty ? "[…]" : " […]" }
            // Every piece comes back as if it opened a sentence. Inside a sentence it doesn't, and Latin names keep their capital.
            if let last = p.text.last(where: { !"»”\")]".contains($0) }), !".?!…".contains(last), let first = t.first, first.isUppercase, first.isCyrillic,
               t.dropFirst().first?.isUppercase != true {   // «США», «МВД» stay
                t = first.lowercased() + t.dropFirst()
            }
            if !t.isEmpty { p.text += (p.text.isEmpty ? "" : " ") + t }
            let segments = run.segments.filter { $0.t1Ms > $0.t0Ms && !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
            if segments.isEmpty {
                if !t.isEmpty, let first = map.first, let last = map.last {
                    p.timed.append((Double(first.from) / 16000, Double(last.from + last.count) / 16000, t))
                }
            } else {
                for g in segments {
                    // ms to samples, kept inside the piece; a line break inside a cue would end it in the .srt
                    let at = { (ms: Int64) in self.original(Int(min(max(ms, 0), Int64(piece.count / 16))) * 16, map) }
                    p.timed.append((at(g.t0Ms), at(g.t1Ms), dropCredits(g.text.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces))))
                }
            }
            p.count += 1
        }
    }

    /// The words of the last sound read, with their times; read on the engine's queue right after it.
    private(set) var words: [TimedWord] = []

    private func finished(_ p: Progress) -> (text: String, cues: [Cue]) {
        let (text, spoken, timed) = (p.text, p.spoken, p.timed)
        let cues = timed.indices.map { i -> Cue in
            let t = timed[i], next = i + 1 < timed.count ? timed[i + 1].start : .infinity
            // Half a second at least, but not over the next one: two cues at once are drawn on top of each other.
            return Cue(start: t.start, end: max(t.end, min(t.start + 0.5, max(next, t.end))), text: printable(replace(clean(t.text, language: spoken), pairs)))
        }
            .filter { !$0.text.isEmpty }
        // A model without word times still gives its phrases': the silence between two of them is all marks.swift asks for.
        words = !p.words.isEmpty ? p.words : cues.flatMap { c in
            let w = c.text.split(whereSeparator: \.isWhitespace), middle = (c.start + c.end) / 2
            return w.indices.map { TimedWord(start: $0 == 0 ? c.start : middle, end: $0 == w.count - 1 ? c.end : middle, text: String(w[$0])) }
        }
        // Written forms come from the dictionary, which its window stores unchecked: printable() last.
        return (printable(replace(clean(text, language: spoken), pairs)), cues)
    }

    // MARK: while a dictation is still being said
    //
    // A long dictation is cut at pauses into pieces of about 30 s, and a piece is settled as soon as the next one has
    // begun: nothing said later changes it. So settled pieces are recognised while the person goes on speaking, and at the
    // stop only what came after the last cut is left. The text is made by the same steps in the same order (`read`), each
    // piece after the text of the ones before it, so the prompt, the reruns and the joins are those of a whole recording.
    // The one difference: the voice detector starts afresh in the pause at each cut, instead of having heard it all, and a low voice is
    // made louder for it by what is in that part (audible).
    // Kept only in memory, for each recording by a number of the app's (one may come from a phone while the Mac's own goes on); a change of model or language, or
    // an error, forgets it and the whole recording is read at the stop, as before.
    private struct Ahead { var progress = Progress(); var done = 0 }   // done: samples settled
    private var aheads: [Int: Ahead] = [:]

    // `more` is the sound from sample `start` of the recording to now. The answer: from which sample to give it next time.
    func readAhead(_ recording: Int, from start: Int, _ more: [Float]) -> Int {
        // Forgotten meanwhile: the whole is read at the stop.
        guard var a = aheads[recording] ?? (start == 0 ? Ahead() : nil), a.done == start else { return start }
        aheads[recording] = nil   // comes back only if nothing throws
        do {
            let all = shifted(try pieces(more), by: start)
            if let last = all.last?.1.first, all.count > 1 {
                try read(Array(all.dropLast()), into: &a.progress)
                // The next look begins in the middle of the pause before the open piece.
                let end = all[all.count - 2].1.last.map { $0.from + $0.count } ?? last.from
                a.done = min(end, last.from) + abs(last.from - end) / 2
            } else if all.isEmpty {
                a.done = start + max(0, more.count - 16000)   // only silence: not listened to again but its last second
            }
            aheads[recording] = a
            return a.done
        } catch { return start }
    }

    // The end of that recording: only what is not settled yet is read. Without anything read ahead, all of it.
    func transcribe(_ pcm: [Float], recording: Int, shouldGoOn: ((Double) -> Bool)? = nil) throws -> String {
        guard var a = aheads.removeValue(forKey: recording), a.done <= pcm.count else { return try transcribe(pcm, shouldGoOn: shouldGoOn) }
        try read(shifted(try pieces(Array(pcm[a.done...])), by: a.done), into: &a.progress, shouldGoOn: shouldGoOn)
        return finished(a.progress).text
    }

    var refusedAt = Date.distantPast
    // The same for words that cannot be said again. A reading that fails (the graphics chip out of memory or reset, a model that did
    // not load at launch) is tried once more, whole, with the model loaded afresh: with history off nothing else keeps the sound.
    // `model`: its file; nil, the one loaded last.
    func transcribeSurely(_ pcm: [Float], recording: Int, model file: String?) throws -> String {
        do {
            // Another one is loaded when it read the last dictation in this one's place (below): this one is tried again, but not at every
            // dictation, which would each time wait for two loads and lose what was read ahead.
            if let file, !loaded || path != file && Date().timeIntervalSince(refusedAt) > 600 { try load(path: file) }
            return try transcribe(pcm, recording: recording)
        } catch {
            // The model asked for, then the last one that worked: words by another model are worth more than none.
            if path != file { refusedAt = Date() }
            for again in [file, path == file ? nil : path].compactMap({ $0 }) where !givenUp && FileManager.default.fileExists(atPath: again) {
                do { try load(path: again); return try transcribe(pcm) } catch {}
            }
            throw error
        }
    }

    func forgetAhead(_ recording: Int) { aheads[recording] = nil }

    private func shifted(_ all: [([Float], [Stretch])], by offset: Int) -> [([Float], [Stretch])] {
        all.map { ($0.0, $0.1.map { (at: $0.at, from: $0.from + offset, count: $0.count) }) }
    }

    // A sample of a piece back to the sample of the original sound it came from (a pause between two stretches maps to
    // the end of the first).
    private func original(_ sample: Int, _ map: [Stretch]) -> Double {
        guard var best = map.first else { return 0 }
        for m in map where m.at <= sample { best = m }
        return Double(best.from + min(max(sample - best.at, 0), best.count)) / 16000
    }

    // Empty is not collapsed: over music or noise that got past the VAD an empty answer is the right one, and a run
    // without the prompt there is the one that invents («Thank you.» on 15 of 18 such clips, measured).
    private func collapsed(_ text: String, seconds: Double) -> Bool {
        let t = text.trimmingCharacters(in: .whitespaces)
        return !t.isEmpty && Double(t.count) < 3 * seconds || looped(t)
    }

    // The same phrase of one to five words four times running: «Herr Präsident, Herr Präsident, Herr Präsident, ...».
    // Three is still speech («до конца, до конца, до конца», a coach on the last lap).
    private func looped(_ text: String) -> Bool {
        repeats.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    // Text that is not speech: one letter twelve times running («ээээээээээээ»; Whisper writes a person's long «э» with
    // nine at most, «Эээээээээ, охуенно»), a Russian word that ends in Latin letters («впринялetti», «международыmus»)
    // twice in a piece (a Latin name with a Russian ending, «GitHubе», «MacBookа», is the other way round and stays), or
    // letters of a script the piece's language doesn't use (Korean, Chinese, Japanese, Thai, Arabic, Hebrew, Devanagari
    // in Russian speech). Measured 2026-11-12 on the 28 345 texts of every model and test set kept on his Mac (his
    // dictations, FLEURS, VoxPopuli): 11 flagged, every one of them broken.
    func garbled(_ text: String, language: String?) -> Bool {
        let all = NSRange(text.startIndex..., in: text)
        if letterRun.firstMatch(in: text, range: all) != nil { return true }
        // Half a letter: Whisper writes a Cyrillic one in two pieces and now and then gives one of them («\u{FFFD}много размера», 1 of 935
        // dictations, 2026-12-27; the same sound read again was whole).
        if text.contains("\u{FFFD}") { return true }
        if glued.numberOfMatches(in: text, range: all) >= 2 { return true }
        guard let language else { return false }
        return foreignScripts.contains { own, re in !own.contains(language) && re.firstMatch(in: text, range: all) != nil }
    }

    // A stretch of speech inside a piece: where it starts in the piece, where it came from in the sound, how long it is.
    typealias Stretch = (at: Int, from: Int, count: Int)

    // What the voice detector listens to: a low voice made louder. It goes by loudness too, and from a microphone turned low it took
    // whole sentences for silence: 26 of 313 short recordings by strangers (peaks under 0.007), and all of them found once
    // louder, while 300 clips of noise made as loud gave no more speech than before (2026-12-24). The measure is the tenth of a second
    // that ten others are louder than (in a short one, a twentieth of them): a knock does not hide a low voice. The model itself gets the sound as it was: it evens it out.
    // nil: loud enough as it is.
    static func audible(_ pcm: [Float]) -> [Float]? {
        let tenth = 1600
        var loud = stride(from: 0, to: max(1, pcm.count - tenth + 1), by: tenth).map { i -> Float in
            var sum: Float = 0
            for x in pcm[i..<min(i + tenth, pcm.count)] { sum += x * x }
            return (sum / Float(tenth)).squareRoot()
        }
        loud.sort()
        guard let level = loud.isEmpty ? nil : loud[loud.count - 1 - min(loud.count / 20, 10)], level > 0, level < 0.01 else { return nil }
        let gain = min(0.05 / level, 100)
        return pcm.map { max(-1, min(1, $0 * gain)) }
    }

    // Speech only, in pieces of at most about 30 s, cut at pauses. A pause inside a piece is kept up to 0.3 s.
    private func pieces(_ pcm: [Float]) throws -> [([Float], [Stretch])] {
        guard !pcm.isEmpty else { return [] }
        guard let vad else { return [(pcm, [(0, 0, pcm.count)])] }
        let rate = 16000, target = 30 * rate, gap = rate * 3 / 10
        let options = VadOptions(minSilenceMs: 300, speechPadMs: 120, maxSpeechMs: 30000)
        var found = try vad.run(pcm, options: options).segments
        // Whichever has more speech: a loud word alone in a long silence loses its ends when it is made louder still.
        // Not both together: a loud word and a low sentence then go to the model as one piece, and it wrote the word alone (24 recordings
        // made so, 2026-12-24: 38 words of the low sentences found against 47).
        if let louder = Self.audible(pcm) {
            let more = try vad.run(louder, options: options).segments
            let had = found.reduce(0) { $0 + Int($1.endSample - $1.startSample) }, has = more.reduce(0) { $0 + Int($1.endSample - $1.startSample) }
            if has > had { found = more }
        }
        var out: [([Float], [Stretch])] = [], cur: [Float] = [], map: [Stretch] = []
        for s in found {
            let a = max(0, Int(s.startSample)), b = min(pcm.count, Int(s.endSample))
            guard b > a else { continue }
            if !cur.isEmpty && cur.count + (b - a) > target { out.append((cur, map)); cur = []; map = [] }
            if !cur.isEmpty { cur += [Float](repeating: 0, count: gap) }
            map.append((cur.count, a, b - a))
            cur += pcm[a..<b]
        }
        if !cur.isEmpty { out.append((cur, map)) }
        return out
    }
}

private extension Character {
    var isCyrillic: Bool { unicodeScalars.first.map { (0x0400...0x04FF).contains($0.value) } ?? false }
}

// In words wherever an error is shown: «noModel» was all an alert said of a model deleted under a dictation.
enum Failure: LocalizedError, CustomStringConvertible {
    case noModel, stopped, noSound
    var description: String {
        switch self {
        case .noModel: return "No model is loaded."
        case .stopped: return "Stopped before the end."
        case .noSound: return "Can’t read sound from this file."
        }
    }
    var errorDescription: String? { description }
}

// One subtitle: seconds from the start of the file, and its text.
struct Cue { let start: Double, end: Double, text: String }

// SubRip, the subtitle format every player and editor reads: a number, «00:01:02,500 --> 00:01:05,000», the text, a blank line.
func srt(_ cues: [Cue]) -> String {
    func time(_ t: Double) -> String {
        let ms = Int((max(t, 0) * 1000).rounded())
        return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000)
    }
    return cues.enumerated().map { "\($0.offset + 1)\n\(time($0.element.start)) --> \(time($0.element.end))\n\($0.element.text)\n" }
        .joined(separator: "\n")
}

private let letterRun = try! NSRegularExpression(pattern: #"(\p{L})\1{11,}"#)
private let glued = try! NSRegularExpression(pattern: #"[\p{Cyrillic}&&\p{Ll}]{3,}[\p{Latin}&&\p{Ll}]{2,}(?!\p{L})"#)
// Each script with the languages (Whisper's codes) that write in it.
private let foreignScripts: [(Set<String>, NSRegularExpression)] = [
    (["zh", "yue", "ja"], #"\p{Han}"#), (["ja"], #"[\p{Hiragana}\p{Katakana}]"#), (["ko"], #"\p{Hangul}"#), (["th"], #"\p{Thai}"#),
    (["ar", "fa", "ur", "ps", "sd", "ug"], #"\p{Arabic}"#), (["he", "yi"], #"\p{Hebrew}"#),
    (["hi", "mr", "ne", "sa"], #"\p{Devanagari}"#),
].map { ($0.0, try! NSRegularExpression(pattern: $0.1)) }

private let repeats = try! NSRegularExpression(pattern: #"(?<!\w)((?:\w+[,.!?…]?\s+){0,4}\w+)(?:[,.!?…]?\s+\1(?!\w)){3,}"#,
                                               options: .caseInsensitive)

// Whisper learned from film subtitles to write their credits where the sound runs out: over noise, and as the last words
// of a piece of speech. Seen on other people's voice messages and once in his own dictation, always at the end of a piece:
// «Субтитры сделал DimaTorzok», «Продолжение следует...». Only lines nobody says are listed (subtitle credits in several
// languages, and «Продолжение следует», which closes a Russian series and never a dictation), and only at a piece's end.
// The words of a credit are everyday words too («Вчера я субтитры сделал и отправил», «invoice the team at Amara.org»), so
// a line counts as one only with a credit's own shape: its capital, and after it nothing but the maker's name.
private let credits = try! NSRegularExpression(pattern: [
    // «Субтитры сделал DimaTorzok», «Редактор субтитров А.Семкин Корректор А.Егорова», «Untertitel von Stephanie Geiges»
    #"(?:^|(?<=[\s,;:]))(?:Субтит(?:ры|ри)\s+(?:сделал|создавал|подогнал|делал|подготовил|зробив|створив)|Редактор\s+субтитров"#,
    // in German every noun has its capital: «Mir gefallen die Untertitel von Netflix.» is speech, so after a mark or at the start
    #"|(?<![^\s.!?…,;:]\s)Untertitel(?:ung)?\s+von|Sous-titr(?:es|age)\s+(?:réalisés\s+par|par|ST'?))"#,
    #"(?![\p{L}])(?:\s*(?:\p{Lu}[\p{L}\p{N}.'’-]*|\d+|&))*[.!…]*\s*$"#,
    // the broadcasters' own, whatever follows to the end of the sentence
    #"|(?:^|(?<=[\s,;:]))(?:Untertitel(?:ung)?\s+(?:im\s+Auftrag\s+des\s+ZDF|des\s+ZDF|der\s+Amara)|Sous-titrage\s+(?:ST'|Société))(?:[^.!?…]|\.org)*[.!…]*\s*$"#,
    // a sentence naming the subtitle maker beside the word for subtitles, in any language; no comma in it
    #"|(?:^|(?<=[.!?…]\s))(?=[^!?…,]*(?i:subt|sottot|legend|napis|субтит|untertit|sous-titr|ondertit|titul|altyaz|字幕|자막|ترجمة))(?:[^.!?…,]|\.org)*?(?:Amara\.org|DimaTorzok)(?:[^.!?…]|\.org)*[.!…]*\s*$"#,
    // the series ending, only as a sentence of its own with its capital
    #"|(?:^|(?<=[.!?…]\s))Продолжение следует[.!…]*\s*$"#,
].joined())

// The series ending also comes in the middle of a piece, with its capital and its dots, after a comma, a space or a word:
// «повторяем, да, Продолжение следует... Повтори круг» (3 times in the author's dictations, 2026-11-10). On 33 160 outputs
// of every model and test set this catches those 3 and nothing else; a person writing the words has no capital or no dots.
private let midCredit = try! NSRegularExpression(pattern: #"(?<=[,\s\p{L}])\s*Продолжение следует(?:\.\.\.|…)\s*"#)

func dropCredits(_ piece: String) -> String {
    let middle = midCredit.stringByReplacingMatches(in: piece, range: NSRange(piece.startIndex..., in: piece), withTemplate: " ")
    var s = credits.stringByReplacingMatches(in: middle, range: NSRange(middle.startIndex..., in: middle), withTemplate: "")
        .trimmingCharacters(in: .whitespaces)
    // «...тренироваться, Субтитры сделал...»: the comma before the credit closed nothing; the speech ended there.
    if s.count < piece.count, let last = s.last, ",;:".contains(last) { s = s.dropLast() + "." }
    return s
}

// Filler sounds only, never words: «э-э-э», «ммм», «uh». Some models write them down faithfully. Each spelling here is a
// sound in every language the models know; «um» is a word in German and Portuguese («um 5 Uhr», «um carro»), so it goes
// only from English, and «мм» stays, since it is also «5 мм». Measured 2026-11-09: on 320 parliament speeches in eight
// languages and on everyday voice messages neither Whisper nor Parakeet wrote any filler; Qwen writes «А-а», «ам».
private let filler = try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}-])(?:"#
    + #"э+(?:-э+)*|эм+|м-м+(?:-м+)*|м{3,}|хм+|гм+|е-е+(?:-е+)*|е{3,}"#            // ru, uk
    + #"|uh+|uhm+|umm+|ehm+|ahm+|hmm+|äh+m*|öh+m*|euh+|yyy+|eee+"#                  // en, de, fr, pl, it, es, nl
    + #")(?![\p{L}\p{N}-])[,.…]?"#, options: .caseInsensitive)
private let englishFiller = try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}-])um+(?![\p{L}\p{N}-])[,.…]?"#, options: .caseInsensitive)

// A model's text goes straight into another app (pasted, a Shortcuts result, a .txt). Nothing a voice says is a control
// character: a newline, an escape or a direction change is the model's artefact, and pasted into a terminal a newline or
// an escape sequence (one that ends bracketed paste) could run a command. They become a space; Unicode's format
// characters that reorder text (bidi embedding, override, isolate) are dropped. Same rule as the synced dictionary.
func printable(_ text: String) -> String {
    var out = String.UnicodeScalarView()
    for u in text.unicodeScalars {
        switch u.value {
        case 0..<0x20, 0x7F...0x9F: out.append(" ")
        case 0x202A...0x202E, 0x2066...0x2069, 0x200E, 0x200F, 0x061C: continue
        default: out.append(u)
        }
    }
    return String(out)
}

/// The same for a text of several lines: its lines and tabs stay.
func printableLines(_ text: String) -> String {
    var out = String.UnicodeScalarView(), text = text, was: UInt32 = 0
    text.makeContiguousUTF8()
    for u in text.unicodeScalars {
        switch u.value {
        case 10 where was == 13: break   // a Windows line end is one
        case 9, 10: out.append(u)
        case 13: out.append("\n")
        case 0..<0x20, 0x7F...0x9F: out.append(" ")
        case 0x202A...0x202E, 0x2066...0x2069, 0x200E, 0x200F, 0x061C: break
        default: out.append(u)
        }
        was = u.value
    }
    return String(out)
}

func clean(_ text: String, language: String? = nil) -> String {
    var s = printable(text).replacingOccurrences(of: "\u{FFFD}", with: "")   // what no rerun mended (garbled)
    for pattern in language == "en" ? [filler, englishFiller] : [filler] {
        // From the end, so the ranges before stay valid. A filler that closed a sentence leaves its full stop
        // («толщиной, м-м-м.» > «толщиной.»); one that opened a sentence hands its capital on («Ммм, да.» > «Да.»).
        for m in pattern.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed() {
            guard let r = Range(m.range, in: s) else { continue }
            // Letters, not sounds: an abbreviation in capitals («МММ», «UM») and the initial of a name («Э. М. Ремарк»).
            let letters = s[r].filter(\.isLetter)
            if letters.count > 1, letters.allSatisfy(\.isUppercase) { continue }
            if letters == "Э", s[r].last == ".", s[r.upperBound...].drop(while: { $0 == " " }).first?.isUppercase == true { continue }
            let found = s[r], before = s[..<r.lowerBound].trimmingCharacters(in: .whitespaces)
            let opened = before.isEmpty || ".?!…".contains(before.last!), capital = found.first?.isUppercase == true
            s.replaceSubrange(r, with: !opened && found.last.map { ".…".contains($0) } == true ? String(found.last!) : "")
            if opened && capital, let next = s[r.lowerBound...].firstIndex(where: { $0.isLetter }), s[next].isLowercase {
                s.replaceSubrange(next...next, with: s[next].uppercased())
            }
        }
    }
    // French writes a space before ? and !.
    let marks = language == "fr" ? ",.…" : ",.?!…"
    for (a, b) in [("  +", " "), (" ([\(marks)])(?![\\p{L}\\p{N}])", "$1"), (",([,.?!…])", "$1"), (", ([?!])", " $1"), ("^(?:[ ,…]|\\.(?![\\p{L}\\p{N}]))+", ""), (" +$", "")] {
        s = s.replacingOccurrences(of: a, with: b, options: .regularExpression)
    }
    return s
}

