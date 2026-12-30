<picture><source media="(prefers-color-scheme: dark)" srcset="docs/icon-github-dark.png"><img src="docs/icon-github.png" width="128" alt="STT icon"></picture>

# STT CLI

Dictation for Mac without a window, set from the command line by a person or an agent: a local model turns speech into text at the cursor.

Apple silicon.

## Install

```sh
brew install geragarazagh/tap/stt-cli
stt-cli start
stt-cli models
stt-cli model NAME
stt-cli login on
```

Or download [`STT.dmg`](https://github.com/geragarazagh/stt-cli/releases/latest/download/STT.dmg); the command is then `/Applications/STT.app/Contents/MacOS/STT`.

Dictations are kept with their sound for 30 days (`stt-cli keep`), then erased. The dictionary follows you between your Macs through iCloud.

## Commands

```text
Usage: stt-cli [--srt] FILE...                              prints the text of each audio or video file
       stt-cli --toggle                                     starts or stops a recording in STT
       stt-cli record start | stop | cancel                as the recording key and the cancel key do
       stt-cli --add-word WORD                              adds a name or term to STT's dictionary, spelled as it should be written
       stt-cli --remove-word WORD                           removes a word from STT's dictionary
       stt-cli --add-pair HEARD WRITTEN                     adds a replacement: what the model writes, and what to write instead
       stt-cli --remove-pair HEARD                          removes a replacement from STT's dictionary
       stt-cli --list-words [--json]                        prints every word in the dictionary
       stt-cli --list-pairs [--json]                        prints every replacement pair (heard<Tab>written)
       stt-cli --history [N] [--search QUERY] [--json]      prints recent dictations (default 20)
       stt-cli --status [--json]                            prints the active model, language, running state and counts
       stt-cli --version                                    prints the app version
       stt-cli status [--json]                             prints the above and every setting, Open at Login, permissions
       stt-cli login on|off                                turns Open at Login on or off
       stt-cli start | stop                                starts STT in the background / quits it
       stt-cli update                                      checks for an update now and installs it silently
       stt-cli models [--json]                             lists the models: size, downloaded, in use
       stt-cli model [NAME]                                prints the model, or uses NAME (downloading it first if needed)
       stt-cli model cancel | model delete NAME            cancels a download / deletes a downloaded model
       stt-cli language [CODE|auto|--list]                 prints, sets or lists the language
       stt-cli key [KEY] | cancel-key [KEY]                prints or sets the recording / cancel key (opt+cmd+space, cmd+esc)
       stt-cli paste-text|copy-text [on|off]               after recognition: paste into the app in front / leave on the clipboard
       stt-cli insert-copied [on|off]                      what is copied while recording stands in the text where it was copied
       (a file as its path; in Ambo files, pictures and long texts are attached)
       stt-cli pause-media|mute-sound [on|off]             while recording: pause what plays / mute the sound
       stt-cli keep [never|1-day|7-days|30-days|1-year|forever] [--yes]   prints or sets how long history is kept
       stt-cli restore-words | restore-pairs               brings back removed built-in words / replacements
       stt-cli history [N] [--search QUERY] [--json]       as --history, each line with its ID
       stt-cli history deleted [N] [--json]                prints Recently Deleted (erased forever after 30 days)
       stt-cli last                                        prints the last dictation's text
       stt-cli history delete|recover|erase ID...          to Recently Deleted / back / forever (from Recently Deleted)
       stt-cli history erase --all [--yes]                 empties Recently Deleted
       stt-cli history text ID TEXT                        replaces a recording's text
       stt-cli history again ID [MODEL]                    transcribes a recording again (with another downloaded model)
```

The same app with its window: [STT](https://github.com/geragarazagh/stt).
