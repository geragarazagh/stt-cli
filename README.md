<picture><source media="(prefers-color-scheme: dark)" srcset="docs/icon-github-dark.png"><img src="docs/icon-github.png" width="128" alt="STT icon"></picture>

# STT CLI

Dictation for Mac, with no window. Press a key, speak, and the text appears where the cursor is; a local model recognizes it on the Mac. Set once in a terminal; updates install themselves.

Apple silicon. The same app with a window: [STT](https://github.com/geragarazagh/stt).

## Install

```sh
brew install geragarazagh/tap/stt-cli
stt-cli start
stt-cli model whisper
stt-cli login on
```

`stt-cli --help` lists every command.
