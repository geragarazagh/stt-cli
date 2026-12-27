// Dictation for Ambo (github.com/geragarazagh/ambo), the author's window to language models: STT records and recognises,
// Ambo shows it. One connection on STT's own control socket (cli.swift) that stays open, JSON lines both ways, taken only
// from Ambo as its author signed it.
//
// Two ways in, one result:
// - The Mac's microphone. With Ambo in front and a chat's field ready (`takes`), STT's key starts a dictation that goes to
//   Ambo instead of being pasted; Ambo's microphone button is the same start and stop. So both are one thing, and Ambo
//   shows a recording whichever began it. In any other app the key gives plain text, as always. A recording follows the
//   person: where it is ended is where the words go (entry.swift, finishByKey).
// - Sound from the person's iPhone, which Ambo passes on as it comes (16 kHz mono, 16-bit), so a long dictation is mostly
//   read by the time it ends.
// Everything else STT does with a dictation (Copy Text, Mute, Pause Media, the cancel key, the history, Shortcuts) it does here too.
// The result is the text as STT would paste it, and the same text marked for a model to read (marks.swift).
//
// Ambo > STT  {"do":"takes","on":true,"copies":4321}: `copies`: it takes what was copied as files (copied.swift), a text of more
//             characters than that too; without it (an older Ambo) all of it stands in the words, as in any app.
//             {"do":"pasted","count":812}: what the clipboard held at that number was put into Ambo's field by hand.  {"do":"start"} {"do":"stop"} {"do":"cancel"}
//             {"do":"added","at":12.3,"take":7}: a file was added to the message at this second of the recording with that number (the
//             one `recording` gave); `marked` has [+1] there, [+2] for the next. Without `take` (an older Ambo), of the one shown
//             {"do":"sound","id":"…","from":0,"data":"base64"}  {"do":"end","id":"…","added":[12.3]}  {"do":"drop","id":"…"}
// STT > Ambo  {"is":"ready","model":true}  {"is":"recording","seconds":0.1,"take":7}  {"is":"reading"}  {"is":"cancelled"}
//             `take`, on `recording`, `text` and `failed` of this Mac's microphone: which recording it is. Said again of the same one on
//             the same connection (the text of the one before came under it), its files said with `take` still count: Ambo keeps them.
//             A connection made anew knows of no files, and the numbers of an STT started again begin at 1: Ambo says its files once more
//             {"is":"level","level":0.4,"at":12,"levels":[0.3,0.4]}: how loud each 50 ms was, from number 12 on
//             {"is":"cancelled","elsewhere":true}: ended by the key in another app, the text is pasted there
//             {"is":"text","id":"…","text":"…","marked":"…","recording":"history id",
//              "marks":1,"copied":[{"path":"/…/a.png"},{"path":"/…/x.txt","made":"text"}]}: files copied while the person spoke, the first of
//             them marked [+2] in `marked` when `marks`, the files Ambo itself named, is 1; `made` (text or picture): written down for
//             Ambo, which moves it away. `copied` comes with `failed` too, and with the `cancelled` of the windowed edition when the microphone gave nothing.
//             {"is":"failed","id":"…","why":"…"}
//             {"is":"more","id":"…","from":n}: sound from sample n is wanted (a connection made anew, a gap)
// `id` is only on what came from a phone.
//
// The same file in both editions of STT (geragarazagh/stt and stt-cli), as shared/marks.swift and shared/engine.swift: change both.

import AppKit
import AVFoundation
import Security

/// The model that reads a dictation for Ambo a second time (marks.swift): the one place that names it. Used only when the
/// person has it; the first reading is always the model chosen in STT.
let secondModelID = "parakeet-ultra"

/// The only app this connection is for, by its maker's signature. A build of Ambo from source is signed otherwise and is refused.
let amboRequirement = #"anchor apple generic and certificate leaf[subject.OU] = "4PWXU4KC48" and (identifier "com.geragaraza.ambo" or identifier "com.geragaraza.ambo.test")"#

/// Sound coming from a phone, until it is read.
private final class Coming {
    var samples: [Float] = []
    var last = Date()   // when some came
    var readTo = 0, lookedAt = 0, looking = false
    var secondTo = 0, secondLooking = false
    let number: Int
    init(number: Int) { self.number = number }
}

@MainActor final class AmboLink {
    /// The most one message may be: two minutes of sound in base64; and of one dictation: three hours.
    private static let mostLine = 6_000_000, mostSamples = 3 * 3600 * 16000

    private let fd: Int32
    let pid: pid_t
    private var source: DispatchSourceRead?
    private var out: DispatchQueue
    private var buffer = Data()
    private var coming: [String: Coming] = [:]
    private(set) var takes = false
    private(set) var longText: Int?   // `copies`
    /// When files were added to the message during the recording shown there, in seconds of it.
    fileprivate(set) var added: [Double] = []
    fileprivate var addedTo: Int?   // the recording they were said to be of; nil: an Ambo that says none
    unowned let app: App
    var closed: () -> Void = {}
    var isOpen: Bool { source != nil }

    init(fd: Int32, pid: pid_t, app: App) {
        self.fd = fd; self.pid = pid; self.app = app
        out = DispatchQueue(label: "ambo.out")
        // Written from its own queue: a stopped Ambo must not hold STT's main thread. After 5 s of not reading it is gone.
        var t = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &t, socklen_t(MemoryLayout<timeval>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let s = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        s.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.readable() } }
        let q = out
        s.setCancelHandler { q.async { Darwin.close(fd) } }   // after what is still being written
        s.resume()
        source = s
        ready()
    }

    /// Sound from a phone is still coming: an update waits for it.
    // A phone that went silent for a minute is not waited for.
    var receiving: Bool { coming.values.contains { $0.last.timeIntervalSinceNow > -60 } }

    /// What was copied, as this Ambo takes it.
    func over(_ copies: [Copied]) -> (files: [Copied], said: [[String: Any]], texts: [Copied]) {
        guard isOpen, let longText else { return ([], [], copies) }
        return handed(copies, longText: longText)
    }

    func ready() { say(["is": "ready", "model": app.current != nil]) }

    func close() {
        guard let s = source else { return }
        source = nil
        s.cancel()
        for c in coming.values { app.forget(c.number) }
        coming = [:]
        closed()
    }

    func say(_ d: [String: Any]) {
        guard source != nil, var line = try? JSONSerialization.data(withJSONObject: d) else { return }
        line.append(10)
        let fd = self.fd, bytes = line
        out.async { [weak self] in
            var at = 0
            let end = Date().addingTimeInterval(5)
            while at < bytes.count {
                let n = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + at, bytes.count - at) }
                if n > 0 { at += n; continue }
                if n < 0, errno == EAGAIN || errno == EINTR, Date() < end {
                    var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&p, 1, 500)
                    continue
                }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.close() } }
                return
            }
        }
    }

    private func readable() {
        var chunk = [UInt8](repeating: 0, count: 256 * 1024)
        let n = read(fd, &chunk, chunk.count)
        if n < 0, errno == EAGAIN || errno == EINTR { return }
        guard n > 0 else { close(); return }
        buffer.append(contentsOf: chunk[0..<n])
        while let end = buffer.firstIndex(of: 10) {
            let line = buffer[buffer.startIndex..<end]
            if let d = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] { take(d) }
            guard source != nil else { return }
            buffer = Data(buffer[(end + 1)...])
        }
        if buffer.count > Self.mostLine { close() }
    }

    private func take(_ d: [String: Any]) {
        let id = d["id"] as? String ?? ""
        switch d["do"] as? String {
        case "takes":
            takes = d["on"] as? Bool ?? false
            longText = d["copies"] as? Int
            // Begun in another app, and the person has come to Ambo: it shows there.
            if takes, app.recording, app.link == nil { app.follow(into: self) }
        case "start": if let why = app.startForAmbo(self) { say(["is": "failed", "why": why]) }
        case "stop": if app.recording, app.link === self { app.finish() }
        case "added":
            guard app.recording, app.link === self, added.count < 1000, let at = d["at"] as? Double else { return }
            let take = d["take"] as? Int
            guard take == nil || take == app.recordingNumber else { return }   // of one that has ended
            addedTo = take
            added.append(at)
        case "cancel": if app.recording, app.link === self { app.cancel() }
        case "pasted": if let n = d["count"] as? Int { app.copied.leave(n) }
        case "sound":
            guard !id.isEmpty, id.count <= 64, let from = d["from"] as? Int, let data = (d["data"] as? String).flatMap({ Data(base64Encoded: $0) }) else { return }
            guard app.current != nil else { say(["is": "failed", "id": id, "why": "no model"]); return }
            let c = coming[id] ?? { let c = Coming(number: app.nextNumber()); coming[id] = c; app.readySecond(); return c }()
            // The longest there is: what follows is passed over, not asked for.
            if c.samples.count >= Self.mostSamples { c.last = Date(); return }
            // Sound sent twice is passed over, a gap is asked for: what is read is always whole.
            guard from <= c.samples.count, from >= 0 else { say(["is": "more", "id": id, "from": c.samples.count]); return }
            let new = Self.samples(data), known = c.samples.count - from
            guard new.count > known else { return }
            c.samples.append(contentsOf: new[known...].prefix(Self.mostSamples - c.samples.count)); c.last = Date()
            app.readAhead(c.samples, c.number, from: c.readTo, looked: c.lookedAt, looking: c.looking, second: false) { c.looking = true; c.lookedAt = $0 } then: { c.readTo = $0; c.looking = false }
            app.readAhead(c.samples, c.number, from: c.secondTo, looked: c.secondTo, looking: c.secondLooking, second: true) { _ in c.secondLooking = true } then: { c.secondTo = $0; c.secondLooking = false }
        case "end":
            guard !id.isEmpty else { return }
            let count = d["count"] as? Int ?? 0
            // Past the longest there is nothing more to ask for: what is here is the dictation. Asked for again and again, it never
            // ended, and every later one of that phone waited behind it.
            guard let c = coming[id], c.samples.count >= min(count, Self.mostSamples) else { say(["is": "more", "id": id, "from": coming[id]?.samples.count ?? 0]); return }
            coming[id] = nil
            say(["is": "reading", "id": id])
            app.transcribe(c.samples, recording: c.number, for: self, id: id, added: (d["added"] as? [Double] ?? []).prefix(1000).map { $0 })
        case "drop":
            if let c = coming.removeValue(forKey: id) { app.forget(c.number) }
        default: break   // from a newer Ambo
        }
    }

    private static func samples(_ d: Data) -> [Float] {
        d.withUnsafeBytes { raw in (0..<raw.count / 2).map { Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) / 32768 } }
    }
}

/// A word some dictionary of macOS has, in the three languages of the doubts so far; nil where macOS has none for it.
/// A new checker's tag each time is not needed: nothing is learned or ignored.
@MainActor func spelled(_ w: String) -> Bool? {
    let c = NSSpellChecker.shared, latin = w.unicodeScalars.contains { $0.isASCII }
    let have = c.availableLanguages, langs = (latin ? ["en"] : ["ru", "uk"]).filter { l in have.contains { $0.hasPrefix(l) } }
    guard !langs.isEmpty else { return nil }
    return langs.contains { l in
        c.checkSpelling(of: w, startingAt: 0, language: have.first { $0.hasPrefix(l) }, wrap: false, inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
    }
}

extension App {
    /// The Ambo in front whose chat is ready to take a dictation: the key is its microphone button then.
    var takingAmbo: AmboLink? {
        guard let a = ambo, a.takes, NSWorkspace.shared.frontmostApplication?.processIdentifier == a.pid else { return nil }
        return a
    }

    func connected(_ fd: Int32, pid: pid_t) {
        // One Ambo at a time, the last one: a second copy is a test's or the one that replaced it.
        ambo?.close()
        let l = AmboLink(fd: fd, pid: pid, app: self)
        l.closed = { [weak self, weak l] in
            guard let self, self.ambo === l else { return }
            self.ambo = nil
            // Ambo quit, was updated or crashed under a dictation: the person goes on speaking. Ambo back shows it again
            // (`takes`); ended by the key before that, the text is pasted.
            guard self.recording, self.link === l else { return }
            self.link = nil
            self.forgetSecond(self.recordingNumber)
            self.leftTimes += 1
            self.leftAlone(self.recordingNumber, self.leftTimes)
        }
        ambo = l
    }

    // Nobody shows this recording any more. After a minute in which nothing was said it ends, or a microphone would stay open
    // unseen: heard, and with what was said before in the history, since a low voice in a loud room may pass for silence. While somebody speaks it goes on, for ten minutes: a television in the
    // room speaks too.
    // `time`: which leaving this is, for Ambo may have come back and gone again since.
    private func leftAlone(_ n: Int, _ time: Int, minutes: Int = 1) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) {
            guard self.recording, self.recordingNumber == n, self.leftTimes == time, self.link == nil else { return }
            if !self.recorder.spoken(inLast: 60) { self.finish(byItself: L("The recording was ended: Ambo quit, and nobody spoke for a minute")) }
            else if minutes >= 10 { self.finish(byItself: L("The recording was ended: Ambo quit 10 minutes ago")) }
            else { self.leftAlone(n, time, minutes: minutes + 1) }
        }
    }

    /// Ambo's own button. nil: recording.
    func startForAmbo(_ l: AmboLink) -> String? {
        if recording || stopping { return "busy" }
        guard current != nil else { return "no model" }
        guard microphoneAccess() == .authorized else {
            pressed()   // asks for it, or says it in an alert or in `status`
            guard alerts else { return "no microphone" }
            l.say(["is": "cancelled"])   // one alert is enough
            return nil
        }
        pressed(for: l)
        return recording ? nil : "not recording"
    }

    func nextNumber() -> Int { numbers += 1; return numbers }

    // MARK: a recording shown in Ambo

    // Ambo shows the recording: that it runs, since when, and how loud every 50 ms of it was. `level` alone is what an
    // older Ambo reads.
    func tellRecording(_ l: AmboLink) {
        // An Ambo that names no recording forgets its files at `recording`, whichever it is: the numbers agree.
        if l.addedTo != recordingNumber { l.added = []; l.addedTo = nil }
        l.say(["is": "recording", "seconds": Date().timeIntervalSince(startedAt), "take": recordingNumber])
        amboTimer?.invalidate()
        var said = 0
        let t = Timer(timeInterval: 0.05, repeats: true) { [weak self, weak l] t in
            MainActor.assumeIsolated {
                guard let self, let l, self.recording, self.link === l else { t.invalidate(); return }
                let more = self.recorder.levels(from: said)
                guard let last = more.last else { return }
                l.say(["is": "level", "level": Self.short(last), "at": said, "levels": more.map(Self.short)])
                said += more.count
            }
        }
        RunLoop.main.add(t, forMode: .common)
        amboTimer = t
    }
    private static func short(_ x: Float) -> Double { (Double(x) * 100).rounded() / 100 }

    // The words go where the person is when they end it, as a paste does: begun in Ambo and ended in Safari, they are
    // pasted there; begun in Safari and ended in Ambo, they are Ambo's.
    func finishByKey() {
        if let a = takingAmbo { if link !== a { follow(into: a) } }
        else if let l = link {
            link = nil
            l.say(["is": "cancelled", "elsewhere": true])
            forgetSecond(recordingNumber)
        }
        finish()
    }
    // The recording is Ambo's no more: no second reading of it, and that model may go.
    private func forgetSecond(_ n: Int) {
        let second = self.second
        second.queue.async { second.forgetAhead(n) }
        secondDone()
    }
    // A recording that runs goes on as Ambo's: its chat shows it from here.
    func follow(into l: AmboLink) {
        link = l
        readySecond()
        tellRecording(l)
    }

    // MARK: the second reading

    private var secondHere: ASRModel? { models.first { $0.id == secondModelID && $0.isHere && $0.id != current?.id } }

    /// Loaded when a dictation for Ambo begins (0.7 s, long before it is needed), let go ten minutes after the last one: it
    /// takes 0.7 GB, and a person may not dictate to Ambo for days.
    func readySecond() {
        secondIdle?.cancel()
        guard let m = secondHere, !secondLoaded else { return }
        secondLoaded = true
        let second = self.second
        second.queue.async {
            do { try second.load(path: m.path.path) } catch { DispatchQueue.main.async { self.secondLoaded = false } }
        }
    }

    func secondDone() {
        secondIdle?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.secondLoaded else { return }
            self.secondLoaded = false
            let second = self.second
            second.queue.async { second.unload() }
        }
        secondIdle = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 600, execute: w)
    }

    func forget(_ number: Int) {
        for e in [engine, second] { e.queue.async { e.forgetAhead(number) } }
        secondDone()
    }

    /// What is settled of a dictation still coming in is read now (engine.swift, readAhead): asked on every new sound, it
    /// looks when there is more than a piece of it, at most every 5 s of sound.
    func readAhead(_ all: [Float], _ number: Int, from: Int, looked: Int, looking: Bool, second isSecond: Bool,
                   begun: (Int) -> Void, then: @escaping (Int) -> Void) {
        guard !looking, !isSecond || secondLoaded, all.count - from >= max(30 * 16000, looked - from + 5 * 16000) else { return }
        begun(all.count)
        let e = isSecond ? second : engine, more = Array(all[from...])
        e.aheadOfFiles {
            let next = e.readAhead(number, from: from, more)
            DispatchQueue.main.async { then(next) }
        }
    }

    /// The end of a dictation for Ambo: both readings side by side, then one answer. A second reading that fails costs only
    /// the marks. Kept in the history with its sound, as any dictation: Ambo keeps no sound of its own.
    func transcribe(_ pcm: [Float], recording number: Int, for l: AmboLink, id: String?, added: [Double] = [], copies: [Copied] = [], saved: Unfinished? = nil, waiters: [(String) -> Void] = [], landing: Landing? = nil) {
        readingBegan()
        let files = id == nil ? l.added : added
        let first = engine, second = self.second, two = secondLoaded, m = current, model = m?.id ?? "", language = UserDefaults.standard.string(forKey: "language")
        // The cancel key after the end of it (entry.swift, Landing). An older one than the last shown there gets an empty text: Ambo takes
        // «cancelled» for the one it shows.
        landing?.takeBack = { [weak landing] in
            guard let landing else { return }
            self.handOut("", to: waiters)
            l.say(number == self.recordingNumber ? ["is": "cancelled"] : ["is": "text", "take": number, "text": "", "marked": ""])
            self.takenBack(landing, pcm, m, language, saved: saved)
        }
        let group = DispatchGroup()
        nonisolated(unsafe) var text = "", words: [TimedWord] = [], seconds: [TimedWord] = [], by: String?, pairs: [(heard: String, written: String)] = [], failure: Error?   // each written by one queue before the group ends
        group.enter()
        first.aheadOfFiles {
            defer { group.leave() }
            do { text = try first.transcribeSurely(pcm, recording: number, model: m?.path.path); words = first.words; pairs = first.pairs; by = first.path } catch { failure = error }
        }
        if two {
            second.queue.async(group: group) { if (try? second.transcribe(pcm, recording: number)) != nil { seconds = second.words } }
        }
        group.notify(queue: .main) { [self] in
            secondDone()
            guard landed(landing) else { readTakenBack(landing, text: failure == nil ? text : nil, by: by, m); return }
            var d: [String: Any] = id.map { ["id": $0] } ?? ["take": number]
            // Ambo gone meanwhile: the words go to the clipboard, as in any app.
            let over = l.over(copies)
            if !over.said.isEmpty { d["copied"] = over.said; d["marks"] = files.count }
            if let failure {
                notRead(pcm, m, language, saved: saved, failure)
                readingEnded(nil)
                d["is"] = "failed"; d["why"] = "\(failure)"
            } else {
                // Said at this Mac; what a phone said stays off its clipboard. Ambo gone meanwhile: the clipboard is the one
                // place left where the person finds it at once, whatever Copy Text says.
                let said = text, timed = seconds.isEmpty ? words : seconds
                text = inserted(over.texts, in: said, words: timed)
                if id == nil {
                    copyOut(text, always: !l.isOpen)
                    if !l.isOpen, !text.isEmpty { waits() }
                }
                d["is"] = "text"; d["text"] = text
                // A second reading that failed costs the doubts alone: the first one's times still say where the files were added.
                d["marked"] = inserted(over.texts, afterFiles: files.count + over.files.count, tagged: l.longText != nil,
                                       inMarked: marked(said, second: timed, doubts: !seconds.isEmpty, added: files + placed(over.files + over.texts, timed), known: spelled) { replace($0, pairs) })
                // Speech that came back as nothing is not thrown away with it (entry.swift, transcribe).
                let lost = text.isEmpty && pcm.count >= 5 * 16000 && !noSpeech(pcm, m, language)
                History.shared.add(text: text, samples: pcm, model: models.first { $0.path.path == by }?.id ?? model, language: language) { r in
                    if r != nil || text.isEmpty && !lost || History.shared.keep == .never { saved?.discard() }
                    else { self.notKept(copy: saved != nil) }
                    self.readingEnded(r)
                }
            }
            handOut(text, to: waiters)
            l.say(d)
            // Another one begun before this text was there: Ambo takes a text for the end of what it shows, and showed no microphone.
            if id == nil, recording, link === l { tellRecording(l) }
        }
    }
}
