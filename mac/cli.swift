// The command line of STT's CLI edition, the only way to set it: there is no window. The app's own binary, run under the name
// stt-cli (a symlink to STT.app/Contents/MacOS/STT; the cask links it so), or as STT with these arguments.
//
// The windowed STT's commands (github.com/geragarazagh/stt, 0.11+), the same here with the same output:
//   stt-cli FILE...                              each file's text to standard output, with the model, language and dictionary set in the app
//   stt-cli --srt FILE...                        the same as subtitles (SubRip)
//   stt-cli --toggle                             starts or stops a recording in the running app, as its key does
//   stt-cli --add-word WORD | --remove-word WORD | --add-pair HEARD WRITTEN | --remove-pair HEARD    the dictionary
//   stt-cli --list-words [--json] | --list-pairs [--json]
//   stt-cli --history [N] [--search Q] [--json]  recent dictations from History.sqlite
//   stt-cli --status [--json]                    active model, language, running state, dictionary and history counts
//   stt-cli --version
//
// The windows' controls, as commands (the CLI edition only; nothing the windows did not do):
//   status [--json]                    --status plus every setting, Open at Login and what the running app knows
//   login on|off, start, stop, update  Open at Login, Quit, Check for Updates… (as HoldQ's CLI edition)
//   model [NAME | cancel | delete NAME], models [--json], language [CODE | auto | --list]
//   key [KEY], cancel-key [KEY]        the Recording and Cancel Recording key buttons
//   paste-text | copy-text | insert-copied | pause-media | mute-sound [on|off]
//   record start | stop | cancel       the two keys, for a script
//   keep [never|1-day|7-days|30-days|1-year|forever] [--yes]      the History menu
//   restore-words, restore-pairs       the Dictionary window's two Restore buttons
//   history [N] [--search Q] [--json], history deleted [N] [--json], history delete|recover|erase ID..., history erase --all,
//   history text ID TEXT, history again ID [MODEL]       the main window's list, Recently Deleted and actions
// Settings go through the running app (the control socket below), as the dictionary commands do: the app holds them in
// memory, and only it sends the synced ones to iCloud with their time. Reading needs no running app.
//
// Why stt-cli and not stt: a plain `stt` is taken on many Macs by speech tools of its own (the author's own Mac among them),
// and Homebrew has an unrelated «sttr».
//
// Files are read and transcribed in this process, with the rights of whoever ran it, never through the app: a program that
// can't read a file can't get its text this way. --toggle does go through the app, since the recording and the paste
// belong to it; the app then records with its own microphone permission. So it asks two things first (security pass
// 2026-11-10): the caller must be this same signed binary (the app checks the code signature of the other end of the
// socket, so posting a notification or writing to the socket from elsewhere does nothing), and the program that ran it
// must hold the microphone permission itself (macOS answers that for the responsible program, Terminal for a person
// typing): a program the person never allowed the microphone can't record through STT.
// The dictionary commands (2026-11-15, for agents that keep a person's dictionary) also go through the app and not into the
// settings file: the running app would not see a `defaults write` until it relaunched, and the edit must reach its other
// devices through iCloud with its time (store.swift), which only the signed app can do. The same signature check holds;
// no microphone check, since a word in a list records nothing. Any program of the person's could already write the
// settings file itself, so the socket gives none of them more than they had; the app checks every word as it checks a
// value from iCloud.
// Both hold only while someone else is the responsible program. Launched as an app (`open -n -a STT --args …`), as a launchd
// job, or with responsibility disclaimed, this process answers for itself and would read files and use the microphone with
// the app's own permissions (security pass 2026-11-10, both hunters): every command-line mode refuses to run then.

import AppKit
import AVFoundation
import CryptoKit
import Security
import ServiceManagement

let cliName = "stt-cli"

// Resolve the enclosing .app bundle even when invoked through a symlink (/opt/homebrew/bin/stt-cli -> STT.app/Contents/MacOS/STT).
// Without this, Bundle.main points to /opt/homebrew/bin, bundleIdentifier is nil, and UserDefaults.standard reads the wrong domain.
let cliAppBundle: Bundle = {
    // executableURL, not argv[0]: run by name from PATH (the Homebrew symlink) argv[0] is the bare name, and the bundle
    // three levels above it is the current folder's, not the app's (measured 2026-11-23: version 0, settings unread).
    let real = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
    let appURL = real.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return Bundle(url: appURL) ?? .main
}()

// Run from inside the bundle the process is the app itself: a suite named after its own id is refused (nil, and a
// console line «will not work» on every run), and .standard is that domain already. Through a symlink Bundle.main has
// no id, so the suite is what reaches the app's settings.
private var cliDefaults: UserDefaults {
    guard let id = cliAppBundle.bundleIdentifier, id != Bundle.main.bundleIdentifier else { return .standard }
    return UserDefaults(suiteName: id) ?? .standard
}

// The app's socket: in the user's own Darwin temp folder (0700, per user, via confstr so a shell or agent harness that
// overrides TMPDIR still finds the running GUI app's socket), named by the bundle so a test build has its own.
var controlPath: String {
    var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
    let dir = confstr(_CS_DARWIN_USER_TEMP_DIR, &buf, buf.count) > 0 ? String(cString: buf) : NSTemporaryDirectory()
    let base = dir.hasSuffix("/") ? dir : dir + "/"
    return base + (cliAppBundle.bundleIdentifier ?? "com.geragaraza.stt") + ".sock"
}

private func unixAddress(_ path: String) -> sockaddr_un {
    var a = sockaddr_un()
    a.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8.prefix(MemoryLayout.size(ofValue: a.sun_path) - 1))
    withUnsafeMutableBytes(of: &a.sun_path) { dst in for (i, b) in bytes.enumerated() { dst[i] = b } }
    return a
}

// True when macOS counts this process as its own responsible program (its permissions are STT's own). The lookup is libsystem's
// responsibility_get_pid_responsible_for_pid, unexported in headers but present since macOS 10.14; without it, a parent of
// launchd (a launch by LaunchServices or launchd) counts as the same.
func answersForItself() -> Bool {
    typealias Lookup = @convention(c) (pid_t) -> pid_t
    let me = getpid()
    if let f = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") {   // RTLD_DEFAULT
        let r = unsafeBitCast(f, to: Lookup.self)(me)
        if r > 0 { return r == me }
    }
    return getppid() == 1
}

private func fail(_ s: String) -> Never { FileHandle.standardError.write((s + "\n").data(using: .utf8)!); exit(1) }

// Called first in main: true when this run is the command line. A run under another name with no arguments prints the usage
// instead of starting a second copy of the app.
@MainActor func runCommandLine(_ args: [String]) -> Bool {
    let named = URL(fileURLWithPath: args[0]).lastPathComponent != (cliAppBundle.object(forInfoDictionaryKey: "CFBundleExecutable") as? String ?? "STT")
    let rest = Array(args.dropFirst())
    let usage = """
    Usage: \(cliName) [--srt] FILE...                              prints the text of each audio or video file
           \(cliName) --toggle                                     starts or stops a recording in STT
           \(cliName) record start | stop | cancel                as the recording key and the cancel key do
           \(cliName) --add-word WORD                              adds a name or term to STT's dictionary, spelled as it should be written
           \(cliName) --remove-word WORD                           removes a word from STT's dictionary
           \(cliName) --add-pair HEARD WRITTEN                     adds a replacement: what the model writes, and what to write instead
           \(cliName) --remove-pair HEARD                          removes a replacement from STT's dictionary
           \(cliName) --list-words [--json]                        prints every word in the dictionary
           \(cliName) --list-pairs [--json]                        prints every replacement pair (heard<Tab>written)
           \(cliName) --history [N] [--search QUERY] [--json]      prints recent dictations (default 20)
           \(cliName) --status [--json]                            prints the active model, language, running state and counts
           \(cliName) --version                                    prints the app version
           \(cliName) status [--json]                             prints the above and every setting, Open at Login, permissions
           \(cliName) login on|off                                turns Open at Login on or off
           \(cliName) start | stop                                starts STT in the background / quits it
           \(cliName) update                                      checks for an update now and installs it silently
           \(cliName) models [--json]                             lists the models: size, downloaded, in use
           \(cliName) model [NAME]                                prints the model, or uses NAME (downloading it first if needed)
           \(cliName) model cancel | model delete NAME            cancels a download / deletes a downloaded model
           \(cliName) language [CODE|auto|--list]                 prints, sets or lists the language
           \(cliName) key [KEY] | cancel-key [KEY]                prints or sets the recording / cancel key (opt+cmd+space, cmd+esc)
           \(cliName) paste-text|copy-text [on|off]               after recognition: paste into the app in front / leave on the clipboard
           \(cliName) insert-copied [on|off]                      what is copied while recording stands in the text where it was copied
           \(cliName) pause-media|mute-sound [on|off]             while recording: pause what plays / mute the sound
           \(cliName) keep [never|1-day|7-days|30-days|1-year|forever] [--yes]   prints or sets how long history is kept
           \(cliName) restore-words | restore-pairs               brings back removed built-in words / replacements
           \(cliName) history [N] [--search QUERY] [--json]       as --history, each line with its ID
           \(cliName) history deleted [N] [--json]                prints Recently Deleted (erased forever after 30 days)
           \(cliName) last                                        prints the last dictation's text
           \(cliName) history delete|recover|erase ID...          to Recently Deleted / back / forever (from Recently Deleted)
           \(cliName) history erase --all [--yes]                 empties Recently Deleted
           \(cliName) history text ID TEXT                        replaces a recording's text
           \(cliName) history again ID [MODEL]                    transcribes a recording again (with another downloaded model)
    """
    // Which mode, if any; the app itself (no arguments, or its own --login, --background, --pasteboard) goes on.
    var run: (() -> Never)?
    switch rest.first {
    case "--toggle", "toggle": run = rest.count == 1 ? { toggle() } : { fail(usage) }
    case "--add-word": run = rest.count == 2 ? { ask(["add-word", rest[1]]) } : { fail(usage) }
    case "--remove-word": run = rest.count == 2 ? { ask(["remove-word", rest[1]]) } : { fail(usage) }
    case "--add-pair": run = rest.count == 3 ? { ask(["add-pair", rest[1], rest[2]]) } : { fail(usage) }
    case "--remove-pair": run = rest.count == 2 ? { ask(["remove-pair", rest[1]]) } : { fail(usage) }
    case "--list-words": run = { listWords(Array(rest.dropFirst()), usage: usage) }
    case "--list-pairs": run = { listPairs(Array(rest.dropFirst()), usage: usage) }
    case "--history": run = { listHistory(Array(rest.dropFirst()), usage: usage) }
    case "--status": run = { printStatus(Array(rest.dropFirst()), usage: usage) }
    case "--version", "-V":
        let v = cliAppBundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let n = cliAppBundle.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "STT"
        print("\(n) \(v)"); exit(0)
    case "--srt": run = { transcribeFromCommandLine(rest) }
    case let c? where newCommands.contains(c): run = { newCommand(c, Array(rest.dropFirst()), usage: usage) }
    case "--help", "-h": print(usage); exit(0)
    // Under its own name too when a terminal runs it (the README's way without Homebrew): a second copy started there, showed nothing
    // and took the running one's socket.
    case nil: if named || !answersForItself() { print(usage); exit(0) }
    case let a? where !a.hasPrefix("-"):
        // Under its own name STT takes a file only when it exists, so nothing a system passes at launch is read as one.
        if named || !answersForItself() || FileManager.default.fileExists(atPath: a) { run = { transcribeFromCommandLine(rest) } }
    // An unknown --word under its own name too (2026-11-15: `STT --version` started a second copy, which showed its window and
    // took the running app's socket over). The app's own: --login, --background, --pasteboard; macOS's are one dash (-psn_…).
    case let a?: if named || a.hasPrefix("--") && !["--login", "--background", "--pasteboard"].contains(a) { fail(usage) }
    }
    guard let run else { return false }
    if answersForItself() {
        fail("\(cliName) runs from a terminal or a script. Started as an app or a launchd job it would act with STT’s own permissions.")
    }
    run()
    return false
}

private func printJSON(_ obj: Any) -> Never {
    guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
          let text = String(data: data, encoding: .utf8) else { fail("Could not encode JSON.") }
    print(text)
    exit(0)
}

@MainActor private func listWords(_ args: [String], usage: String) -> Never {
    let json = args == ["--json"]
    guard args.isEmpty || json else { fail(usage) }
    let raw = cliDefaults.stringArray(forKey: Words.wordsKey) ?? presetWords
    let list = raw.map(printable)
    if json { printJSON(list) }
    for w in list { print(w) }
    exit(0)
}

@MainActor private func listPairs(_ args: [String], usage: String) -> Never {
    let json = args == ["--json"]
    guard args.isEmpty || json else { fail(usage) }
    let pairs: [(heard: String, written: String)]
    if let stored = cliDefaults.array(forKey: Words.replacementsKey) as? [[String]] {
        pairs = stored.compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil }
    } else {
        pairs = presetPairs
    }
    let rows = pairs.map { (heard: printable($0.heard), written: printable($0.written)) }
    if json { printJSON(rows.map { [$0.heard, $0.written] }) }
    for r in rows { print("\(r.heard)\t\(r.written)") }
    exit(0)
}

@MainActor private func listHistory(_ args: [String], usage: String, ids: Bool = false) -> Never {
    var limit = 20, query: String? = nil, json = false
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--json": json = true; i += 1
        case "--search":
            guard i + 1 < args.count else { fail(usage) }
            query = args[i + 1]; i += 2
        default:
            guard let n = Int(args[i]), n > 0, i == 0 else { fail(usage) }
            limit = n; i += 1
        }
    }
    var rows = History.shared.all()
    if let q = query, !q.isEmpty {
        rows = rows.filter { ($0.text ?? "").localizedCaseInsensitiveContains(q) }
    }
    let slice = Array(rows.prefix(limit))
    let fmt = ISO8601DateFormatter()
    if json {
        let out: [[String: Any]] = slice.map { r in
            var d: [String: Any] = [
                "id": r.id?.uuidString ?? "",
                "created": r.created.map { fmt.string(from: $0) } ?? "",
                "duration": NSDecimalNumber(value: Int((r.duration * 10).rounded())).dividing(by: NSDecimalNumber(value: 10)),
                "model": printable(r.model ?? ""),
                "text": printable(r.text ?? ""),
            ]
            if let lang = r.language { d["language"] = printable(lang) }
            if let audio = r.audioURL?.path { d["audio"] = audio }
            return d
        }
        printJSON(out)
    }
    for r in slice {
        let ts = r.created.map { fmt.string(from: $0) } ?? ""
        let dur = String(format: "%.1fs", r.duration)
        let text = printable(r.text ?? "").replacingOccurrences(of: "\n", with: " ")
        // `history` begins with what its delete, text and again take; --history keeps the windowed edition's lines.
        print((ids ? "\(r.id?.uuidString.prefix(8) ?? "")\t" : "") + "\(ts)\t\(dur)\t\(text)")
    }
    exit(0)
}

private func isRunning() -> Bool {
    guard let id = cliAppBundle.bundleIdentifier else { return false }
    return NSRunningApplication.runningApplications(withBundleIdentifier: id).contains { $0.processIdentifier != getpid() }
}

@MainActor private func printStatus(_ args: [String], usage: String) -> Never {
    let json = args == ["--json"]
    guard args.isEmpty || json else { fail(usage) }
    let version = cliAppBundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    let activeId = cliDefaults.string(forKey: "model")
    let active = models.first { $0.id == activeId && $0.isHere }?.id
    let downloaded = models.filter(\.isHere).map(\.id)
    let language = cliDefaults.string(forKey: "language") ?? "auto"
    let keep = Keep(cliDefaults.string(forKey: Keep.key)).string
    let running = isRunning()
    let wordCount = (cliDefaults.stringArray(forKey: Words.wordsKey) ?? presetWords).count
    let pairCount = (cliDefaults.array(forKey: Words.replacementsKey) as? [[String]])?.filter { $0.count == 2 }.count ?? presetPairs.count
    let historyCount = History.shared.all().count
    if json {
        printJSON([
            "version": version,
            "running": running,
            "model": active as Any,
            "downloadedModels": downloaded,
            "language": language,
            "historyKeep": keep,
            "words": wordCount,
            "pairs": pairCount,
            "historyCount": historyCount,
            "modelsDir": modelsFolder.path,
            "historyDir": historyFolder.path,
        ])
    }
    print("version: \(version)")
    print("running: \(running ? "yes" : "no")")
    print("model: \(active ?? "none")")
    print("downloaded: \(downloaded.isEmpty ? "none" : downloaded.joined(separator: ", "))")
    print("language: \(language)")
    print("historyKeep: \(keep)")
    print("dictionary: \(wordCount) words, \(pairCount) pairs")
    print("history: \(historyCount) recordings")
    exit(0)
}

// An engine in this process with the language and the dictionary as the app has them.
@MainActor private func cliEngine(_ m: ASRModel) -> Engine {
    let e = Engine()
    do { try e.load(path: m.path.path, vadPath: cliAppBundle.path(forResource: "silero-vad-v6.2-F32", ofType: "gguf")) } catch { fail("\(m.title): \(error)") }
    let all = cliDefaults.stringArray(forKey: Words.wordsKey) ?? presetWords, preset = Set(presetWords.map { $0.lowercased() })
    e.ownWords = all.filter { !preset.contains($0.lowercased()) }
    e.builtIn = all.filter { preset.contains($0.lowercased()) }
    if let stored = cliDefaults.array(forKey: Words.replacementsKey) as? [[String]] {
        e.pairs = stored.compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil }
    } else {
        e.pairs = presetPairs
    }
    if let code = cliDefaults.string(forKey: "language"), m.languages.contains(code) { e.forced = code }
    return e
}

@MainActor private func transcribeFromCommandLine(_ rest: [String]) -> Never {
    let subtitles = rest.contains("--srt")   // before the files or after them
    let paths = rest.filter { $0 != "--srt" }
    guard !paths.isEmpty else { fail("No file given.") }
    // Before the model is loaded: a mistyped command («stauts») is read as a file too.
    guard paths.contains(where: { FileManager.default.fileExists(atPath: $0) }) else {
        fail(paths.map { "\(printable($0)): No such file" }.joined(separator: "\n") + "\nCommands: \(cliName) --help")
    }
    guard let m = models.first(where: { $0.id == cliDefaults.string(forKey: "model") && $0.isHere }) ?? models.first(where: { $0.isHere })
    else { fail("No model: choose one of \(cliName) models") }
    let e = cliEngine(m)
    var failed = false
    let watched = isatty(STDERR_FILENO) == 1
    func clear() { if watched { FileHandle.standardError.write(Data("\r\u{1B}[K".utf8)) } }
    for (i, path) in paths.enumerated() {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            failed = true; FileHandle.standardError.write("\(printable(path)): No such file or no permission to read it\n".data(using: .utf8)!); continue
        }
        do {
            // To a person at a terminal, on standard error: a long film is minutes of nothing.
            let r = try e.transcribeTimed(try readMedia(url)) { done in
                if watched { FileHandle.standardError.write(Data("\r\(Int(done * 100))%\u{1B}[K".utf8)) }
                return true
            }
            clear()
            // An empty line and success would pass for a text.
            guard !r.text.isEmpty else { failed = true; FileHandle.standardError.write(Data("\(printable(path)): No speech found\n".utf8)); continue }
            if paths.count > 1 { print((i > 0 ? "\n" : "") + "==> \(printable(path)) <==") }
            print(subtitles ? srt(r.cues) : paragraphs(r.text, r.cues))
            fflush(stdout)   // in order with the errors on standard error
        } catch Failure.noSound {
            clear()
            failed = true; FileHandle.standardError.write("\(printable(path)): Can’t read sound from this file\n".data(using: .utf8)!)
        } catch {
            clear()
            failed = true; FileHandle.standardError.write("\(printable(path)): \(error.localizedDescription)\n".data(using: .utf8)!)
        }
    }
    e.release()
    exit(failed ? 1 : 0)
}

private func toggle() -> Never {
    needMicrophone()
    send("toggle\n")
}

// record start | stop | cancel. Starting and stopping ask what --toggle asks (above); cancelling records nothing and gives nothing out.
private func record(_ what: String) -> Never {
    if what != "cancel" { needMicrophone() }
    // A start straight after a stop: the third of a second in which that recording ends is waited out.
    let line = String(decoding: (try? JSONSerialization.data(withJSONObject: ["record", what])) ?? Data(), as: UTF8.self) + "\n"
    var text = request(line)
    for _ in 0..<20 where text == stillEnding { usleep(100_000); text = request(line) }
    answered(text)
}

let stillEnding = "The last recording is still ending: try again."

private func needMicrophone() {
    switch microphoneAccess() {
    case .authorized: break
    case .notDetermined:
        let done = DispatchSemaphore(value: 0)
        var granted = false
        AVCaptureDevice.requestAccess(for: .audio) { granted = $0; done.signal() }
        if done.wait(timeout: .now() + 120) == .timedOut || !granted { fail("No access to the microphone for the program that ran \(cliName).") }
    default: fail("No access to the microphone for the program that ran \(cliName). It is given in System Settings > Privacy & Security > Microphone.")
    }
}

// What one command may weigh: a recording's text for `history text` and `history again` (a long dictation is tens of KB;
// the windowed STT's 4 KB was for one word). The app reads it within its 1 s deadline all the same.
let commandLimit = 1024 * 1024

// A command for the running app, as one line of JSON: the words may hold any character but a newline, and the app refuses those.
private func ask(_ command: [String]) -> Never {
    guard let data = try? JSONSerialization.data(withJSONObject: command), data.count < commandLimit else { fail("Too long.") }
    send(String(decoding: data, as: UTF8.self) + "\n", edit: true)
}

// The answer: "ok", or "ok " and what was done (printed), or an error (printed on standard error, exit 1).
private func send(_ line: String, edit: Bool = false) -> Never {
    answered(request(line))
}
private func answered(_ text: String?) -> Never {
    // An agent starts it without a window: stt-cli start
    guard let text else { fail("STT is not running.") }
    if text == "ok" { exit(0) }
    if text.hasPrefix("ok ") { print(text.dropFirst(3)); exit(0) }
    fail(text.isEmpty ? "STT did not answer." : text)
}

// One line to the running app and its answer, through printable() like any text STT hands on (engine.swift): the answer
// repeats the word it was given, and goes to a terminal or an agent's log. nil: STT is not running.
func request(_ line: String) -> String? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { fail("socket: \(String(cString: strerror(errno)))") }
    var quiet: Int32 = 1   // refused before a long text is read, the write would end this command without a word
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &quiet, socklen_t(MemoryLayout<Int32>.size))
    var a = unixAddress(controlPath)
    let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } } == 0
    guard ok else { close(fd); return nil }
    _ = line.withCString { write(fd, $0, strlen($0)) }
    let answer = readSocket(fd, limit: commandLimit, seconds: 10, toNewline: false)
    close(fd)
    return printable(String(decoding: answer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
}

// BEGIN readSocket (tests/socket-deadline compiles this block on its own)
// Reads up to `limit` bytes, to the end of the stream or (toNewline) the first newline, within `seconds` IN ALL: a timeout
// per read alone (SO_RCVTIMEO, what this was before security pass 4) lets a sender that trickles a byte a little under
// the timeout hold the reader as long as it likes, and on the app's side the reader is the main thread with the key tap.
func readSocket(_ fd: Int32, limit: Int, seconds: Double, toNewline: Bool) -> Data {
    let end = DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1e9)
    var data = Data(), buf = [UInt8](repeating: 0, count: 1024)
    while data.count < limit, !(toNewline && data.last == 10) {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < end else { break }
        let left = end - now
        // Never 0 and 0: that timeval means no timeout at all.
        var t = timeval(tv_sec: Int(left / 1_000_000_000), tv_usec: Int32(max(1, (left % 1_000_000_000) / 1000)))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &t, socklen_t(MemoryLayout<timeval>.size))
        let n = read(fd, &buf, min(buf.count, limit - data.count))
        if n <= 0 { break }
        data.append(contentsOf: buf[0..<n])
    }
    return data
}
// END readSocket

// The app's side: one command per connection, taken only from this same binary, signed as the app is.
@MainActor final class Control {
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private var requirement: SecRequirement?
    private var inode: ino_t = 0
    var ambo: ((Int32, pid_t) -> Void)?   // Ambo's connection, which stays open (ambo.swift); the closure owns it
    var toggle: () -> String = { "ok" }   // the answer: "ok" or an error to print
    var edit: ([String]) -> String = { _ in "Unknown command." }   // a dictionary command: "ok …" or an error

    func start() {
        var me: SecCode?, staticMe: SecStaticCode?, req: SecRequirement?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me, SecCodeCopyStaticCode(me, [], &staticMe) == errSecSuccess, let staticMe,
              SecCodeCopyDesignatedRequirement(staticMe, [], &req) == errSecSuccess else { return }
        requirement = req
        let path = controlPath
        unlink(path)   // a socket left by a crash; a second copy of the same app takes it over
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var a = unixAddress(path)
        let bound = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } } == 0
        var st = stat()
        // Inherited by every accepted socket: on one whose other end is already gone it can no longer be set, and the answer
        // would end the app with SIGPIPE.
        var quiet: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &quiet, socklen_t(MemoryLayout<Int32>.size))
        guard bound, chmod(path, 0o600) == 0, listen(fd, 4) == 0, lstat(path, &st) == 0 else { close(fd); fd = -1; unlink(path); return }
        inode = st.st_ino
        let s = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        s.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.accept() } }
        s.resume()
        source = s
    }

    func stop() {
        source?.cancel(); source = nil
        // Only our own socket: another copy of the app may have taken the path over since.
        var st = stat()
        if fd >= 0 { close(fd); fd = -1; if lstat(controlPath, &st) == 0, st.st_ino == inode { unlink(controlPath) } }
    }

    private func accept() {
        let c = Darwin.accept(fd, nil, nil)
        guard c >= 0 else { return }
        var kept = false
        defer { if !kept { close(c) } }
        // Prevent SIGPIPE from killing the running app if a peer disconnects before reading the reply.
        var noSigPipe: Int32 = 1
        setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        // The peer is checked before anything is read, so a stranger can't hold the main thread (and the key tap on it).
        if let ambo, let pid = peer(c), signed(c, amboCode) {
            kept = true
            ambo(c, pid)
            return
        }
        guard signed(c, requirement) else { _ = "Refused: not \(cliName).\n".withCString { write(c, $0, strlen($0)) }; return }
        // One line, at most commandLimit, read within a second in all, so a slow sender holds nothing for long.
        let line = readSocket(c, limit: commandLimit, seconds: 1, toNewline: true)
        let reply: String
        if line == Data("toggle\n".utf8) { reply = toggle() }
        else if line.last == 10, let words = (try? JSONSerialization.jsonObject(with: line)) as? [String], !words.isEmpty { reply = edit(words) }
        else { reply = "Unknown command." }
        _ = (reply + "\n").withCString { write(c, $0, strlen($0)) }
    }

    // The other end must be this app's own code: its audit token, checked against the app's designated requirement (or Ambo's).
    private lazy var amboCode: SecRequirement? = {
        var r: SecRequirement?
        return SecRequirementCreateWithString(amboRequirement as CFString, [], &r) == errSecSuccess ? r : nil
    }()

    private func peer(_ c: Int32) -> pid_t? {
        var pid: pid_t = 0, size = socklen_t(MemoryLayout<pid_t>.size)
        return getsockopt(c, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 && pid > 0 ? pid : nil
    }

    private func signed(_ c: Int32, _ requirement: SecRequirement?) -> Bool {
        var token = audit_token_t(), size = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(c, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0, let requirement else { return false }
        let data = withUnsafeBytes(of: &token) { Data($0) }
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: data] as CFDictionary, [], &code) == errSecSuccess, let code else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }
}

// MARK: the CLI edition's commands: the windows' controls


let newCommands: Set<String> = ["status", "login", "start", "stop", "update", "models", "model", "language", "key", "cancel-key",
                                "paste-text", "copy-text", "insert-copied", "pause-media", "mute-sound", "keep", "restore-words",
                                "restore-pairs", "history", "last", "record"]

// Distributed notifications between stt-cli update and the running app (updates.swift answers them).
let sttUpdateRequest = Notification.Name("com.geragaraza.stt.cli.update")
let sttUpdateReply = Notification.Name("com.geragaraza.stt.cli.update.reply")

private var cliID: String { cliAppBundle.bundleIdentifier ?? "com.geragaraza.stt" }
private var cliVersion: String { cliAppBundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }
private var loginService: SMAppService { SMAppService.agent(plistName: "\(cliID).login.plist") }

// A command for the running app; its "ok …" answer printed. Not running: said with the way to start it.
private func say(_ command: [String]) -> Never {
    guard let data = try? JSONSerialization.data(withJSONObject: command), data.count < commandLimit else { fail("Too long.") }
    guard let text = request(String(decoding: data, as: UTF8.self) + "\n") else { fail("STT is not running: \(cliName) start") }
    if text == "ok" { exit(0) }
    if text.hasPrefix("ok ") { print(text.dropFirst(3)); exit(0) }
    fail(text.isEmpty ? "STT did not answer." : text)
}

// The running app's own state (permissions, a recording, a download, the last problem), or nil when it is not running.
private func appState() -> [String: Any]? {
    guard let data = try? JSONSerialization.data(withJSONObject: ["state"]),
          let text = request(String(decoding: data, as: UTF8.self) + "\n"), text.hasPrefix("ok ") else { return nil }
    return (try? JSONSerialization.jsonObject(with: Data(text.dropFirst(3).utf8))) as? [String: Any]
}

private func others() -> [NSRunningApplication] {
    NSRunningApplication.runningApplications(withBundleIdentifier: cliID).filter { $0.processIdentifier != getpid() }
}

// The windowed STT has the same bundle id and answers none of these commands: it was reported as «did not start».
private func otherEdition() -> String? {
    guard let u = others().first?.bundleURL, u.standardizedFileURL != cliAppBundle.bundleURL.standardizedFileURL else { return nil }
    return "Another STT is running, \(printable(u.path)): only one of the two editions works at a time. Quit it first."
}

// What still stands between the person and a first dictation, one thing at a time; nil: nothing.
private func missing(_ state: [String: Any]?) -> String? {
    guard let state else { return nil }
    if !models.contains(where: { $0.id == cliDefaults.string(forKey: "model") && $0.isHere }) {
        return state["downloading"] != nil ? nil : "choose a model: \(cliName) models, then \(cliName) model NAME"
    }
    if state["microphone"] as? String == "denied" { return "allow STT in System Settings > Privacy & Security > Microphone" }
    if state["accessibility"] as? Bool == false {
        return "allow STT in System Settings > Privacy & Security > Accessibility: "
            + (storedKey("key", "mods", defaultShortcut) == defaultShortcut ? "the key \(title(defaultShortcut)) does not work before that, and nothing is pasted" : "nothing is pasted before that")
    }
    return nil
}

// `open -g`: started by LaunchServices like a double-click, so it is a normal app process, not a child of this one.
private func openApp() {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = ["-g", cliAppBundle.bundlePath, "--args", "--background"]
    try? p.run()
    p.waitUntilExit()
}

// Open at Login is a launchd agent (Contents/Library/LaunchAgents/<id>.login.plist in the bundle) that runs this binary
// with --background and KeepAlive {Crashed = true}, Apple's standard way to keep a background app alive: launchd starts it
// again within seconds after a crash (SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGTRAP), and only then; a clean quit (`stop`,
// Sparkle's install), a Force Quit (SIGKILL) and a logout's SIGTERM leave it down (measured on HoldQ 2026-12-09).
// launchd watches only what it started itself, so while the job is registered
// the running copy must be the job's own:
// - a copy started any other way (`open`, a double-click, Sparkle's relaunch after an update) exits and has launchd start
//   the job once it is gone; `launchctl kickstart` without -k does nothing when the job already runs, so there is one copy
//   either way. Not while it still runs: a job copy started beside a LaunchServices copy never gets Apple events
//   (measured on Pixlift and STT 2026-12-09: a second `open` failed with -600, `stop` could quit it only by force);
// - the job's copy quits any other copy still running (an unwatched one started before `login on`).
private var jobLabel: String { "\(cliID).login" }
private var isJob: Bool { ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == jobLabel }

// Asks launchd to start the login job; false when the job is not loaded (Open at Login off, waiting for approval, or
// launchd refused it), and the caller then runs or starts an unwatched copy, as with Open at Login off.
private func kickstartJob() -> Bool { launchctl(["kickstart", "gui/\(getuid())/\(jobLabel)"]) }

private func launchctl(_ args: [String]) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0
}

// The same, for a copy that is not the job's: a small shell waits for this process to end, then kickstarts the job, so
// the two copies never overlap (see above). False when the job is not loaded.
private func kickstartAfterExit() -> Bool {
    let target = "gui/\(getuid())/\(jobLabel)"
    guard launchctl(["print", target]) else { return false }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.1; done; exec /bin/launchctl kickstart \"$2\"",
                   "sh", String(getpid()), target]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return false }
    return true
}

// Called when the binary runs as the app (no command): settles which copy runs, as above.
@MainActor func joinLoginJob() {
    if isJob {
        // Open at Login switched on in System Settings while a copy started by hand runs: the job starts at once, and the person may be in
        // the middle of a sentence. A copy that does not answer is not waited for.
        _ = wait(600) { appState()?["busy"] as? Bool != true }
        let old = others()
        old.forEach { $0.terminate() }
        if !wait(130, { old.allSatisfy(\.isTerminated) }) { old.forEach { $0.forceTerminate() } }
    } else if loginService.status == .enabled, kickstartAfterExit() {
        exit(0)
    } else if !others().isEmpty {
        exit(0)   // a second copy (`open -n`, another folder) took the socket over, and with its end the first answered no command
    }
}

// `login on` and `login off` quit the running copy (below); a quit mid-dictation would lose its words, so they wait for
// it to end, as a silent update does.
@MainActor private func quitForLogin(_ leftAs: String) {
    guard !others().isEmpty else { return }
    if appState()?["busy"] as? Bool != false {   // no answer counts as busy too
        print("Waiting for STT to finish…")
        guard wait(600, { appState()?["busy"] as? Bool == false }) else { fail("STT is still busy; Open at Login left \(leftAs).") }
    }
    others().forEach { $0.terminate() }
    guard wait(130, { others().isEmpty }) else { fail("STT did not quit; Open at Login left \(leftAs).") }
}

// Runs the main run loop until `done` or the time is up; true when done.
@MainActor private func wait(_ seconds: Double, _ done: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if done() { return true }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }
    return done()
}

private func onOff(_ key: String, _ standard: Bool) -> Bool { cliDefaults.object(forKey: key) as? Bool ?? standard }

private func storedKey(_ k: String, _ m: String, _ standard: Shortcut) -> Shortcut {
    cliDefaults.object(forKey: k) == nil ? standard : Shortcut(key: cliDefaults.integer(forKey: k), mods: cliDefaults.integer(forKey: m))
}

// The History menu's scale (KeepMenu, shared/history.swift) by words a terminal takes.
let keepWords: [(word: String, keep: Keep)] = [("never", .never), ("1-day", .days(1)), ("7-days", .days(7)),
                                                       ("30-days", .days(30)), ("1-year", .days(365)), ("forever", .all)]
func keepWord(_ k: Keep) -> String {
    if let w = keepWords.first(where: { $0.keep == k })?.word { return w }
    if case .last(let n) = k { return "last-\(n)" }
    return k.string
}

@MainActor func newCommand(_ cmd: String, _ tail: [String], usage: String) -> Never {
    switch cmd {
    case "status":
        let json = tail == ["--json"]
        guard tail.isEmpty || json else { fail(usage) }
        fullStatus(json: json)
    case "login":
        guard tail.count == 1, let on = ["on": true, "off": false][tail[0]] else { fail(usage) }
        let ran = !others().isEmpty
        // Refused by macOS after the running copy was quit: it is started again, or the key would be dead.
        func back() { if ran && others().isEmpty { openApp() } }
        do {
            if on {
                if loginService.status == .requiresApproval {
                    fail("Open at Login waits for approval: System Settings > General > Login Items & Extensions, turn STT on.")
                }
                // The job starts its own copy at once (RunAtLoad). A copy already running is quit first so the two never
                // overlap: after an overlap LaunchServices answered every later `open` with error -600 (measured on
                // HoldQ 2026-12-09). Already on: nothing is quit, the job's copy is the running one.
                if loginService.status != .enabled { quitForLogin("off") }
                try loginService.register()
            } else if loginService.status != .notRegistered {
                // Removing the job makes launchd kill the copy it runs at once, by signal, with no quit path (measured on
                // HoldQ 2026-12-09). Open at Login off asks for no quit, so a running copy is quit cleanly first and
                // started again after, unwatched as any start with Open at Login off.
                let wasRunning = !others().isEmpty
                quitForLogin("on")
                try loginService.unregister()
                if wasRunning { openApp() }
            }
        } catch {
            back()
            fail("Open at Login could not be turned \(on ? "on" : "off"): \(error.localizedDescription)")
        }
        let now = loginService.status == .enabled
        if on && loginService.status == .requiresApproval {
            back()
            fail("Open at Login waits for approval: System Settings > General > Login Items & Extensions, turn STT on.")
        }
        guard now == on else { back(); fail("Open at Login is still \(now ? "on" : "off").") }
        print("openAtLogin: \(on ? "yes" : "no")"); exit(0)
    case "start":
        guard tail.isEmpty else { fail(usage) }
        if others().isEmpty && !(loginService.status == .enabled && kickstartJob()) { openApp() }
        guard wait(20, { !others().isEmpty && appState() != nil }) else { fail(otherEdition() ?? "STT did not start.") }   // it answers commands from then on
        print("running: yes")
        if let next = missing(appState()) { FileHandle.standardError.write(Data("Next: \(next)\n".utf8)) }
        exit(0)
    case "stop":
        guard tail.isEmpty else { fail(usage) }
        others().forEach { $0.terminate() }
        if !wait(2, { others().isEmpty }) { FileHandle.standardError.write(Data("Waiting for STT to quit; a dictation under way is finished first…\n".utf8)) }
        // A dictation whose text is being made is finished and pasted first (applicationShouldTerminate, two minutes at most).
        if !wait(130, { others().isEmpty }) { others().forEach { $0.forceTerminate() } }
        guard wait(5, { others().isEmpty }) else { fail("STT did not quit.") }
        print("running: no"); exit(0)
    case "update":
        guard tail.isEmpty else { fail(usage) }
        update()
    case "models":
        let json = tail == ["--json"]
        guard tail.isEmpty || json else { fail(usage) }
        let inUse = cliDefaults.string(forKey: "model")
        let rows = models.map { m -> [String: Any] in
            ["name": m.title.lowercased(), "id": m.id, "bytes": m.size, "downloaded": m.isHere, "inUse": m.id == inUse && m.isHere]
        }
        if json { printJSON(rows) }
        for m in models {
            print([m.title.lowercased(), sizeText(m.size), m.isHere ? "downloaded" : nil, m.id == inUse && m.isHere ? "in use" : nil]
                .compactMap { $0 }.joined(separator: "\t"))
        }
        exit(0)
    case "model":
        switch tail.count {
        case 0:
            let m = models.first { $0.id == cliDefaults.string(forKey: "model") && $0.isHere }
            print(m?.title.lowercased() ?? "none"); exit(0)
        case 1 where tail[0] == "cancel": say(["model-cancel"])
        case 1: useModel(tail[0])
        case 2 where tail[0] == "delete": say(["model-delete", tail[1]])
        default: fail(usage)
        }
    case "language":
        switch tail.first {
        case nil:
            print(cliDefaults.string(forKey: "language") ?? "auto"); exit(0)
        case "--list"?:
            guard tail.count == 1 else { fail(usage) }
            let m = models.first { $0.id == cliDefaults.string(forKey: "model") && $0.isHere }
            guard let m else { fail("No model: the languages depend on it. Choose one of \(cliName) models") }
            if m.languages.isEmpty { print("auto\t\(m.title) detects the language itself"); exit(0) }
            let en = Locale(identifier: "en")
            print("auto\tAutomatic")
            for code in m.languages {
                print("\(code)\t\(en.localizedString(forLanguageCode: code == "jw" ? "jv" : code) ?? code)")
            }
            exit(0)
        case let code? where tail.count == 1: say(["language", code])
        default: fail(usage)
        }
    case "key", "cancel-key":
        let cancel = cmd == "cancel-key"
        if tail.isEmpty {
            print(title(cancel ? storedKey("cancelKey", "cancelMods", defaultCancel) : storedKey("key", "mods", defaultShortcut))); exit(0)
        }
        // «opt+cmd+space» or «opt cmd space»: the words are one key.
        say([cmd, tail.joined(separator: "+")])
    case "record":
        guard tail.count == 1, ["start", "stop", "cancel"].contains(tail[0]) else { fail(usage) }
        record(tail[0])
    case "paste-text", "copy-text", "insert-copied", "pause-media", "mute-sound":
        guard let s = App.switches[cmd] else { fail(usage) }
        if tail.isEmpty { print(onOff(s.key, s.standard) ? "on" : "off"); exit(0) }
        guard tail.count == 1, ["on", "off"].contains(tail[0]) else { fail(usage) }
        say(["switch", cmd, tail[0]])
    case "keep":
        if tail.isEmpty { print(keepWord(Keep(cliDefaults.string(forKey: Keep.key)))); exit(0) }
        let yes = tail.contains("--yes"), words = tail.filter { $0 != "--yes" }
        guard words.count == 1, let k = keepWords.first(where: { $0.word == words[0] })?.keep else { fail(usage) }
        say(["keep", k.string, yes ? "yes" : "no"])
    case "restore-words", "restore-pairs":
        guard tail.isEmpty else { fail(usage) }
        say([cmd])
    case "history":
        historyCommand(tail, usage: usage)
    case "last":
        guard tail.isEmpty else { fail(usage) }
        // The text still being made is the last one: an older one was printed in its place, and passed for it in a script.
        var state = appState()
        if state?["transcribing"] as? Bool == true {
            guard wait(600, { state = appState(); return state?["transcribing"] as? Bool != true }) else { fail("The last dictation is still being read.") }
        }
        let r = History.shared.all().first { !($0.text ?? "").isEmpty }
        if state?["lastDictationLost"] as? Bool == true { fail("The text of the last dictation is not in the history: \(state?["lastDictation"] as? String ?? "")") }
        guard let r else { fail(Keep(cliDefaults.string(forKey: Keep.key)) == .never ? "Nothing is kept: \(cliName) keep is never." : "The history is empty.") }
        print(printableLines(r.text ?? "")); exit(0)
    default:
        fail(usage)
    }
}

// --status's lines, then every setting the windows had, Open at Login, and what only the running app knows.
@MainActor private func fullStatus(json: Bool) -> Never {
    let activeId = cliDefaults.string(forKey: "model")
    let active = models.first { $0.id == activeId && $0.isHere }?.id
    let downloaded = models.filter(\.isHere).map(\.id)
    let language = cliDefaults.string(forKey: "language") ?? "auto"
    let keep = Keep(cliDefaults.string(forKey: Keep.key))
    let state = appState()
    let wordCount = (cliDefaults.stringArray(forKey: Words.wordsKey) ?? presetWords).count
    let pairCount = (cliDefaults.array(forKey: Words.replacementsKey) as? [[String]])?.filter { $0.count == 2 }.count ?? presetPairs.count
    let historyCount = History.shared.all().count
    let key = title(storedKey("key", "mods", defaultShortcut)), cancel = title(storedKey("cancelKey", "cancelMods", defaultCancel))
    let switches = App.switches.keys.sorted().map { ($0, onOff(App.switches[$0]!.key, App.switches[$0]!.standard)) }
    let login = loginService.status == .enabled
    if json {
        var d: [String: Any] = [
            "version": cliVersion, "running": state != nil, "model": active as Any, "downloadedModels": downloaded,
            "language": language, "historyKeep": keep.string, "words": wordCount, "pairs": pairCount,
            "historyCount": historyCount, "modelsDir": modelsFolder.path, "historyDir": historyFolder.path,
            "key": key, "cancelKey": cancel, "keep": keepWord(keep), "openAtLogin": login,
        ]
        for (name, on) in switches { d[name] = on }
        if let state { d["app"] = state }
        if let problem = missing(state) ?? (state == nil ? otherEdition() : nil) { d["next"] = problem }
        printJSON(d)
    }
    if let problem = missing(state) ?? (state == nil ? otherEdition() : nil) { print("next: \(problem)") }
    print("version: \(cliVersion)")
    print("running: \(state != nil ? "yes" : "no")")
    print("model: \(active ?? "none")")
    print("downloaded: \(downloaded.isEmpty ? "none" : downloaded.joined(separator: ", "))")
    print("language: \(language)")
    print("historyKeep: \(keep.string)")
    print("dictionary: \(wordCount) words, \(pairCount) pairs")
    print("history: \(historyCount) recordings")
    print("key: \(key)")
    print("cancelKey: \(cancel)")
    for (name, on) in switches { print("\(name): \(on ? "on" : "off")") }
    print("openAtLogin: \(login ? "yes" : "no")")
    if let state {
        for k in state.keys.sorted() {
            let v = state[k]!
            // A real yes or no: a number of 0 or 1 (a download's progress) passes for a Bool too.
            let yesNo = CFGetTypeID(v as CFTypeRef) == CFBooleanGetTypeID()
            if let list = v as? [String] { print("\(k):"); list.forEach { print("  \(printable($0))") }; continue }
            print("\(k): " + (yesNo ? (v as? Bool == true ? "yes" : "no") : printable("\(v)")))
        }
    }
    exit(0)
}

// The model menu: a downloaded one is used at once; another downloads in the app first (as the window did), and the
// command waits for it, its progress on standard error. ^C cancels the download, as the window's Cancel.
@MainActor private func useModel(_ name: String) -> Never {
    guard let m = modelNamed(name) else { fail("No model «\(name)»: \(models.map { $0.title.lowercased() }.joined(separator: ", ")).") }
    let earlier = appState()?["lastProblemAt"] as? String
    guard let data = try? JSONSerialization.data(withJSONObject: ["model", m.id]),
          let text = request(String(decoding: data, as: UTF8.self) + "\n") else { fail("STT is not running: \(cliName) start") }
    guard text.hasPrefix("ok ") else { fail(text) }
    guard text.hasPrefix("ok downloading") else { print(text.dropFirst(3)); exit(0) }
    FileHandle.standardError.write(Data("Downloading \(m.title) (\(sizeText(m.size)))…\n".utf8))
    signal(SIGINT, SIG_IGN)
    let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    interrupt.setEventHandler {
        _ = request("[\"model-cancel\"]\n")
        FileHandle.standardError.write(Data("\nCancelled.\n".utf8))
        exit(130)
    }
    interrupt.resume()
    var shown = -10
    while true {
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        guard let s = appState() else { fail("STT quit during the download.") }
        if s["downloading"] as? String == m.id {
            let p = Int(((s["downloadProgress"] as? Double) ?? 0) * 100)
            if p / 10 != shown / 10 { FileHandle.standardError.write(Data("\(p)%\n".utf8)); shown = p }
            continue
        }
        if m.isHere && cliDefaults.string(forKey: "model") == m.id { print("model: \(m.title.lowercased())"); exit(0) }
        // A problem from before this download is not its own.
        fail((s["lastProblemAt"] as? String) == earlier ? "The download of \(m.title) stopped." : (s["lastProblem"] as? String) ?? "The download of \(m.title) stopped.")
    }
}

// The main window's list and Recently Deleted. Reading goes straight to History.sqlite as --history does; changes go
// through the running app, which owns the store while it runs.
@MainActor private func historyCommand(_ tail: [String], usage: String) -> Never {
    switch tail.first {
    case nil, "--json"?, "--search"?: listHistory(tail, usage: usage, ids: true)
    case let n? where Int(n) != nil: listHistory(tail, usage: usage, ids: true)
    case "deleted"?:
        var args = Array(tail.dropFirst()), limit = 1000
        let json = args.contains("--json"); args.removeAll { $0 == "--json" }
        if let n = args.first { guard args.count == 1, let v = Int(n), v > 0 else { fail(usage) }; limit = v }
        let fmt = ISO8601DateFormatter()
        let rows = Array(History.shared.trash().prefix(limit))
        if json {
            printJSON(rows.map { r -> [String: Any] in
                ["id": r.id?.uuidString ?? "", "created": r.created.map { fmt.string(from: $0) } ?? "",
                 "deleted": r.removed.map { fmt.string(from: $0) } ?? "", "daysLeft": History.daysLeft(r), "transcribed": !r.notTranscribed,
                 "duration": NSDecimalNumber(value: Int((r.duration * 10).rounded())).dividing(by: NSDecimalNumber(value: 10)),
                 "text": printable(r.text ?? ""), "audio": r.audioURL?.path as Any]
            })
        }
        for r in rows {
            print("\(r.id?.uuidString ?? "")\t\(r.created.map { fmt.string(from: $0) } ?? "")\t\(String(format: "%.1fs", r.duration))\t\(History.daysLeft(r)) days left\t\(r.notTranscribed ? "(not transcribed)" : printable(r.text ?? "").replacingOccurrences(of: "\n", with: " "))")
        }
        exit(0)
    case "delete"?, "recover"?:
        guard tail.count >= 2 else { fail(usage) }
        say(["history"] + tail)
    case "erase"?:
        if tail.contains("--all") {
            guard tail == ["erase", "--all"] || Set(tail) == ["erase", "--all", "--yes"] else { fail(usage) }
            // As `keep` does where the window asks: the number first.
            let n = History.shared.trash().count
            if n > 0 && !tail.contains("--yes") { fail("This deletes \(n) recordings forever: run again with --yes.") }
            say(["history", "erase-deleted", "all"])
        }
        guard tail.count >= 2, !tail.contains("--all") else { fail(usage) }
        say(["history"] + tail)
    case "text"?:
        guard tail.count == 3 else { fail(usage) }
        let (r, _) = one(tail[1])
        change(["history", "text", tail[1], tail[2]], from: r?.text)
    case "again"?:
        guard tail.count == 2 || tail.count == 3 else { fail(usage) }
        again(tail[1], tail.count == 3 ? tail[2] : nil)
    default:
        fail(usage)
    }
}

// Transcribe Again: with the model in use or another downloaded one, in this process (the app's own model stays loaded
// for the person's dictation); the app then puts the text and the model into the record.
@MainActor private func again(_ id: String, _ modelName: String?) -> Never {
    guard appState() != nil else { fail("STT is not running: \(cliName) start") }
    let (found, several) = one(id)
    guard let r = found else { fail(several ? "More than one recording starts with \(id)." : "No recording \(id).") }
    guard let audio = r.audioURL else { fail("Recording \(id) has no audio on this Mac.") }
    let m: ASRModel
    if let modelName {
        guard let x = modelNamed(modelName) else { fail("No model «\(modelName)».") }
        guard x.isHere else { fail("\(x.title) is not downloaded: \(cliName) model \(x.title.lowercased())") }
        m = x
    } else {
        guard let x = models.first(where: { $0.id == cliDefaults.string(forKey: "model") && $0.isHere }) else { fail("No model: choose one of \(cliName) models") }
        m = x
    }
    let was = r.text   // before the reading, which takes minutes
    let e = cliEngine(m)
    let text: String
    do { text = try e.transcribe(try readMedia(audio)) } catch { e.release(); fail("Transcription failed: \(error)") }
    e.release()
    guard !text.isEmpty else { fail("No speech found") }
    change(["history", "again", r.id?.uuidString ?? id, m.id, text, digest(was)], from: was)
}

// A text by its fingerprint, for the app to see that it is still the one the command read.
func digest(_ text: String?) -> String { SHA256.hash(data: Data((text ?? "").utf8)).map { String(format: "%02x", $0) }.joined() }

// Lines stay lines; each goes through printable.
private func printableLines(_ s: String) -> String { s.components(separatedBy: "\n").map(printable).joined(separator: "\n") }

@MainActor private func one(_ id: String) -> (Recording?, several: Bool) {
    let want = id.uppercased(), hits = (History.shared.all() + History.shared.trash()).filter { $0.id?.uuidString.hasPrefix(want) == true }
    return (want.count >= 8 && hits.count == 1 ? hits.first : nil, hits.count > 1)
}

// A text that takes another's place: the old one, perhaps corrected by hand, is nowhere else and is printed on standard error.
private func change(_ command: [String], from old: String?) -> Never {
    guard let data = try? JSONSerialization.data(withJSONObject: command), data.count < commandLimit else { fail("Too long.") }
    guard let text = request(String(decoding: data, as: UTF8.self) + "\n") else { fail("STT is not running: \(cliName) start") }
    guard text.hasPrefix("ok ") else { fail(text.isEmpty ? "STT did not answer." : text) }
    if let old, !old.isEmpty, !command.contains(old) { FileHandle.standardError.write(Data("Before: \(printableLines(old))\n".utf8)) }
    print(text.dropFirst(3)); exit(0)
}

// The running app owns its updater (one Sparkle per app, and the install replaces the bundle it runs from), so the check
// is asked of it; its replies are printed as they come. An installed update restarts STT by itself.
@MainActor private func update() -> Never {
    guard !others().isEmpty else { fail("STT is not running; start it first: \(cliName) start") }
    let before = cliVersion
    let center = DistributedNotificationCenter.default()
    var finished = false, heard = false, failed = false, installing: String?
    let request = ["id": UUID().uuidString]
    let token = center.addObserver(forName: sttUpdateReply, object: nil, queue: .main) { n in
        guard n.userInfo?["id"] as? String == request["id"] else { return }   // another command's replies
        let text = n.userInfo?["message"] as? String ?? ""
        let state = n.userInfo?["state"] as? String ?? ""
        MainActor.assumeIsolated {
            // A distributed notification anyone can post, so its text goes to stdout as every other string does: printable().
            print(printable(text))
            heard = true
            if state == "installing" { installing = n.userInfo?["version"] as? String }
            if state == "error" { failed = true }
            if state != "progress" { finished = true }
        }
    }
    // Sent again every second until the first reply: an app just started may not listen yet (HoldQ's CLI edition, measured
    // 2026-12-09). The id makes the repeats one request for the app, and the app answers only a request that carries one.
    var sent = Date.distantPast
    let answered = wait(180) {
        if !heard && Date().timeIntervalSince(sent) >= 1 {
            center.postNotificationName(sttUpdateRequest, object: nil, userInfo: request, deliverImmediately: true)
            sent = Date()
        }
        return finished
    }
    center.removeObserver(token)
    guard answered else { fail("No answer from STT in 3 minutes.") }
    if failed { exit(1) }
    guard let installing else { exit(0) }
    // The bundle on disk carries the new version and a new process runs from it. STT waits for a dictation to end first.
    let plist = cliAppBundle.bundleURL.appendingPathComponent("Contents/Info.plist")
    let updated = wait(300) {
        let v = (NSDictionary(contentsOf: plist)?["CFBundleShortVersionString"] as? String) ?? before
        return v != before && !others().isEmpty
    }
    guard updated else { fail("The update to \(installing) did not finish in 5 minutes.") }
    print("Updated to \(installing); running.")
    exit(0)
}
