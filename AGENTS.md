# AGENTS.md — STT (CLI edition)

Offline macOS dictation in plain Swift (AppKit, Core Data, `transcribe.cpp`) with no window: a hot key records, the text lands in the app in front, and every setting is a `stt-cli` command; Sparkle updates install silently. The windowed STT is a separate repo (geragarazagh/stt); this one is a copy of its source with the windows cut out (History, Settings, Dictionary, Files windows and the menu bar). The function code (`shared/`, the recorder, key tap and delivery in `mac/entry.swift`, `mac/media.swift`, `mac/call.swift`) is the same: a fix there goes into both. No Xcode project; `./build` compiles directly with `swiftc`.

## Architecture

- `shared/` — as in the windowed STT: engine (VAD, transcribe.cpp, prompt, filters, `printable()`), dictionary, iCloud store, history (Core Data), models, Shortcuts intents.
- `shared/unfinished.swift` — the sound of the dictation being said, on disk until its text is in the history; what a crash left goes to Recently Deleted at the next launch.
- `mac/entry.swift` — `App` delegate: `AVAudioEngine` recorder, session `CGEventTap` hot key, delivery (Paste Text / Copy Text / `borrowClipboard`), model download and load, and `command(_:)`, which applies what `stt-cli` sends (settings, models, history). What the windowed app showed in an alert goes to `report()` (`mac/keys.swift`): stderr and the last problem `stt-cli status` prints.
- `mac/call.swift` — calls: `inCall()` (another process using the microphone and output at once, macOS 14.2+), `SystemAudio` (a Core Audio process tap of all output except STT, «System Audio Recording Only»), mixed with the microphone; no voice processing in STT, and in a call STT neither mutes nor pauses anything. The recorder restarts when a call reconfigures the microphone.
- `mac/order.swift` — `RecordingOrder`: which recording ⌘Esc cancels when Pixlift records too (the one started last); start time and cancel key on the `com.geragaraza.recording.changed` distributed notification. The same file is Pixlift's `order.swift`, in both repos of each: change all four.
- `mac/keys.swift` — recording and cancel keys (`Keys`, Carbon hot keys: a fallback until Accessibility, and beside the tap where Secure Input leaves it deaf), key names and `parseShortcut`, the window's key checks.
- Open at Login (`mac/cli.swift`): a launchd job running the app with `KeepAlive {Crashed}` (restarted after a crash, not after a clean quit) and `joinLoginJob()`, which keeps the running copy the job's own (any other launch exits and a small shell kickstarts the job once it is gone, `kickstartAfterExit()`: a job copy started beside a LaunchServices copy never gets Apple events); `login on`/`off` quit the running copy cleanly first, after a dictation ends, since unregistering kills the job's copy by signal.
- `mac/ambo.swift`, `shared/marks.swift` — dictation for Ambo (geragarazagh/ambo), taken only from its author's signature over the control socket: with Ambo in front the key is its microphone button, sound from a phone comes through it, the answer is the text and the text marked for a model. The same files in both editions of STT, with `shared/engine.swift`: change both.
- `mac/cli.swift` — `stt-cli`: the windowed edition's flags (`FILE`, `--srt`, `--toggle`, dictionary, `--list-*`, `--history`, `--status`, `--version`, same output) plus the windows' controls as commands (`status`, `login`, `start`, `stop`, `update`, `models`, `model`, `language`, `key`, `cancel-key`, the five switches, `keep`, `restore-words`, `restore-pairs`, `history …`); the `Control` per-user `0600` Unix socket with `LOCAL_PEERTOKEN` designated-requirement check and a 1 s read deadline.
- `mac/updates.swift` — Sparkle 2.10.1 with a user driver that shows nothing: automatic download, installed through `updater(_:willInstallUpdateOnQuit:immediateInstallationBlock:)` once STT is idle (no recording, recognition, download or model load); `stt-cli update` asks the running app over a distributed notification with an id (requests without one are not answered; replies carry it) and prints its own replies.

## Build & Test

- `./build` — ad-hoc signed `STT.app` (`-target arm64-apple-macos13.0`, LSUIElement). Full Xcode for Shortcuts metadata and `Assets.car` (required when `SIGN_ID` is set); a CLT-only ad hoc build was not tried. `VERSION=… FEED=… ./build` only for a local update test.
- `TEST=1 ./build` — isolated `STT Test.app` (`com.geragaraza.stt.test`): own defaults, socket, folder. Delete it before a release (`signing/release` takes the first `*.app`). Started from an agent's shell it crashes on the microphone request at model load (TCC: the responsible program lacks the usage string); test the settings and history commands with no model chosen, or start it with `open`.
- `tests/unfinished`, `tests/socket-deadline`, `tests/synced-dictionary` — unit tests (need no app).
- `tests/marks`, `tests/ambo RECORDING`, `tests/ambo-mac RECORDING.wav` — the marks (no app); a phone's and the Mac's dictation for Ambo on the running test copy, which takes the recording for its microphone (`TESTCOPY`, compiled only with `TEST=1`). They need `SIGN_ID` and must not run at the same time.
- Release: `~/.local/share/signing/release .` (Developer ID, notarised DMG, `appcast.xml` for `releases/latest/download/appcast.xml` of this repo). `STT.provisionprofile` (out of git) must lie beside `build` for the iCloud entitlement.

## Invariants

- **No window, ever**: no NSWindow, NSAlert or menu code; with no command it runs in the background; unknown `--flags` exit 1; a file opened with it is refused into the last problem (files go through `stt-cli FILE`). macOS's own permission dialogs are the only thing on screen.
- **Same bundle id as the windowed STT** (`com.geragaraza.stt`): settings, models, history, iCloud store and permissions carry over; the two are alternatives (cask `conflicts_with`), never installed together.
- **Settings never written for Sparkle**: automatic updates come from Info.plist only, so the windowed edition, sharing the defaults domain, stays asking.
- **Settings change through the running app**, never by `defaults write`: the app holds them in memory and only it sends synced keys to iCloud with their time.
- **Security**: every CLI mode but `--help` and `--version` refuses when it is its own responsible program (`answersForItself()`); the socket takes only this signed binary; every string to stdout or the pasteboard passes `printable()`.
- **Offline**: network only for a model the person asked for (SHA-256 verified), Sparkle and, in signed builds, iCloud key-value sync of the synced settings.
- **Not in /Applications**: installed where Spotlight does not index apps (Homebrew's Caskroom, `~/.local`), shown in Login Items by its name and icon.
