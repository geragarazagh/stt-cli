---
name: stt-cli
description: "Sets up and drives STT's CLI edition (offline Mac dictation with no window) via stt-cli: transcribes audio or video files, toggles dictation, sets the model, language, keys and switches, keeps the dictionary and history, Open at Login, silent updates. Use when installing, configuring or inspecting STT CLI, transcribing local media, fixing recurring dictation mishearings, or searching past dictations."
license: MIT
compatibility: "Apple silicon Mac with STT's CLI edition installed (brew install geragarazagh/tap/stt-cli)."
---

# STT (CLI edition)

STT turns speech into text on the Mac: a key starts recording, the same key stops it, and the text is pasted where the cursor is. The CLI edition has no window: every setting is a `stt-cli` command, updates install themselves, and the system shows it as «STT» with its icon. The windowed STT (`brew install geragarazagh/tap/stt`) is the same app with windows; only one of the two is installed at a time.

## Locate the CLI

```sh
stt-cli --help
```

If it is missing, install with `brew install geragarazagh/tap/stt-cli`. If `--help` lacks `status`, `model` and `login`, this is the windowed STT's smaller command line. Never invent a transcript.

## Set it up once

```sh
stt-cli start               # runs in the background, nothing on screen
stt-cli models              # what there is: name, size, downloaded, in use; the first hears best
stt-cli model NAME          # downloads it if needed and uses it; macOS then asks for Microphone and Accessibility
stt-cli login on            # Open at Login; shows as «STT» in System Settings > General > Login Items
stt-cli status              # everything below, plus permissions and the last problem
```

Grants: System Settings > Privacy & Security > Microphone (recording) and Accessibility (the default key ⌥⌘Space and pasting). Without Accessibility the text stays on the clipboard. What the windowed app showed in an alert (no microphone, a failed recognition, a dictation cut off by a crash) is `lastProblem` in `stt-cli status` (the ones before it: `earlierProblems`), a cancelled dictation (`cancel-key`) is neither pasted nor copied: it is in `history deleted` with its sound and, once read, its text (with `keep never` nothing is kept), and a press that recorded nothing, or five seconds and more of speech that gave no text, is heard as the alert sound. `lastDictation` says when and where the last text went: pasted, given to Ambo, or waiting on the clipboard because another app had come to the front. `next`, there only when something is missing (a key of its own in `--json`), is what still stands before the key works.

## Settings

- `stt-cli models [--json]`; `stt-cli model [NAME]` (downloads first if needed, waits, ^C cancels); `stt-cli model cancel`; `stt-cli model delete NAME`.
- `stt-cli language [CODE|auto]`, `stt-cli language --list` (the model's languages; some detect the language themselves).
- `stt-cli key [KEY]`, `stt-cli cancel-key [KEY]`: for example `opt+cmd+space`, `cmd+esc`, `ctrl+f5`; the key needs ⌘, ⌥ or ⌃ (F-keys alone are fine; the cancel key may be plain `esc`).
- `stt-cli paste-text|copy-text|pause-media|mute-sound [on|off]`.
- `stt-cli keep [never|1-day|7-days|30-days|1-year|forever] [--yes]`: how long history is kept; a choice that deletes recordings says how many and needs `--yes`.
- `stt-cli start`, `stt-cli stop`, `stt-cli login on|off`, `stt-cli update` (also checks daily by itself), `stt-cli --version`.

Settings change only through the running app (start it first); never `defaults write`. Language and dictionary sync between the person's Macs through iCloud; `keep` is each Mac's own.

## Transcribe and dictate

```sh
stt-cli path/to/audio.m4a                 # text to stdout, with the model, language and dictionary set
stt-cli --srt path/to/video.mp4 > video.srt
stt-cli --toggle                          # starts or stops a recording, as the key does
stt-cli record start                      # or stop, cancel: never the other of the two; a cancelled dictation, its text still being made included, goes to Recently Deleted
```

## Dictionary

```sh
stt-cli --list-words; stt-cli --list-pairs
stt-cli --add-word "Cloudflare"; stt-cli --add-pair "вордпресс" "WordPress"
stt-cli --remove-word "OldTerm"; stt-cli --remove-pair "oldheard"
stt-cli restore-words; stt-cli restore-pairs   # bring back removed built-in entries
```

- Words feed the model's prompt: keep the personal list short (about 10-30 frequent names). A model that takes no words uses replacements only.
- Replacements run after recognition on every model and match Russian and Ukrainian case endings on Cyrillic heard forms.
- Never add a heard form that is also an ordinary word (`тему`, `сигнал`). Check `--list-pairs` before adding.

## History

```sh
stt-cli history 20 [--search QUERY] [--json]   # as --history, each line with its ID first
stt-cli last                                   # the last dictation's text
stt-cli history deleted [--json]               # Recently Deleted, erased after 30 days
stt-cli history delete ID...                   # to Recently Deleted (an id or its first 8+ characters)
stt-cli history recover ID...
stt-cli history erase ID... | history erase --all --yes   # forever, from Recently Deleted only
stt-cli history text ID "new text"
stt-cli history again ID [MODEL]    # transcribe the kept audio again
```

## Storage and source

- Models: `~/Library/Application Support/STT/models/`; history: `~/Library/Application Support/STT/History/` (`History.sqlite`, `<uuid>.m4a`); settings: `defaults read com.geragaraza.stt` (read only).
- Source: `https://github.com/geragarazagh/stt-cli`; read `AGENTS.md`, edit, `./build` (needs full Xcode for a signed build).
