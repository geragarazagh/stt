# AGENTS.md — STT

Offline macOS speech-to-text app in plain Swift (AppKit, SwiftUI, Core Data, `transcribe.cpp`). No Xcode project; `./build` compiles everything directly with `swiftc`.

A windowless edition with the same function, every setting and history action a `stt-cli` command and silent updates, is a separate repo (geragarazagh/stt-cli, a copy of this source with the windows cut out); a fix in `shared/`, `mac/call.swift`, `mac/media.swift` or in the recorder, key tap or delivery of `mac/entry.swift` goes into both.

## Architecture

- `shared/engine.swift` — Silero VAD + `transcribe.cpp` inference, prompt token budgeting, stall/garbage re-decode, subtitle-credit & filler filters, `printable()`.
- `shared/paragraphs.swift` — a file's text in paragraphs, by pauses and length (never a dictation).
- `shared/silence.swift` — `SilenceWatch`: a microphone that gives nothing is said after 3 s of a recording (test: `tests/silent-microphone`).
- `shared/dictionary.swift` — built-in `presetWords` (24) and `presetPairs` (104), `Words` storage + `add`/`remove` validation (`Words.problem`), case-aware Cyrillic replacement engine `replace()`.
- `shared/store.swift` — `UserDefaults` + last-writer-wins `NSUbiquitousKeyValueStore` iCloud sync, a Mac's first meeting with the dictionary excepted: it adds to it (`language`, `words`, `replacements`, `dictionaryChanged`, `subtitles`; `historyKeep` stays on each Mac).
- `shared/history.swift` — Core Data `History.sqlite` + 16 kHz mono AAC `<uuid>.m4a` files in `~/Library/Application Support/STT/History/`.
- `shared/models.swift` — pinned GGUF models with addresses and SHA-256 (a superseded one stays listed while its file is on the Mac; retired ones are deleted at launch).
- `shared/intents.swift` — Shortcuts App Intents (Record, Start Recording, Stop Recording, Transcribe File).
- `shared/unfinished.swift` — the sound of the dictation being said, on disk until its text is in the history; what a crash left goes to Recently Deleted at the next launch.
- `mac/entry.swift` — `App` delegate, `AVAudioEngine` recorder (with `notBluetooth()`; restarted when a call reconfigures the microphone), session `CGEventTap` hot key, delivery (`Paste Text` / `Copy Text` / `borrowClipboard`), file queue.
- `mac/call.swift` — calls: `inCall()` (another process using the microphone and output at once, macOS 14.2+), `SystemAudio` (a Core Audio process tap of all output except STT, «System Audio Recording Only»), mixed with the microphone; no voice processing in STT, and in a call STT neither mutes nor pauses anything.
- `mac/order.swift` — `RecordingOrder`: which recording ⌘Esc cancels when Pixlift records too (the one started last); start time and cancel key on the `com.geragaraza.recording.changed` distributed notification. The same file is Pixlift's `order.swift`, in both repos of each: change all four.
- `App.Landing` (`mac/entry.swift`) — a dictation from the press that ends it until its text is given out: the cancel key still takes it back, into Recently Deleted (`cancelByKey`; test: `tests/cancel-late RECORDING.wav`, on a `TEST=1` build). `record start | stop | cancel` press the same two keys for a script.
- `mac/copied.swift` — what is copied while a dictation runs goes into its text at the place where it was copied; places by Parakeet's word times (`shared/marks.swift`). Where the dictation ends decides the form: in any app the text, or a file's path on its own line; in Ambo files, pictures and long texts are attached. What is pasted by hand (⌘V, seen by the key tap) into the app the words land in is not put in again. The same file in both editions; test: `tests/copied` (no app).
- `mac/ambo.swift`, `shared/marks.swift` — dictation for Ambo (geragarazagh/ambo), taken only from its author's signature over the control socket: with Ambo in front the key is its microphone button, sound from a phone comes through it, the answer is the text and the text marked for a model. The same files in both editions of STT, with `shared/engine.swift`: change both.
- `mac/cli.swift` — `stt-cli` CLI entry point + `Control` per-user `0600` Unix socket (`<bundle-id>.sock` in the user's Darwin temp folder, from `confstr`, not `$TMPDIR`) with `LOCAL_PEERTOKEN` designated-requirement verification and 1 s read deadline (`readSocket`).
- `mac/main-window.swift`, `mac/window.swift`, `mac/dictionary-window.swift`, `mac/files.swift` — History, Settings, Dictionary, and Files windows.
- `mac/icon.swift` — procedural 11-bar waveform icon generator.

## Build & Test

- `./build` — builds ad-hoc signed `STT.app` (Apple Silicon, `-target arm64-apple-macos13.0`). Needs full Xcode in `/Applications/Xcode.app` (or `XCODE_CONTENTS`): the SwiftUI windows use macros whose plugin ships only with Xcode, so Command Line Tools alone cannot build STT.
- `TEST=1 ./build` — builds isolated `STT Test.app` (`com.geragaraza.stt.test`) with its own defaults, socket, and history folder. Always delete `STT Test.app` before running a release script.
- `tests/unfinished` — unit test of `shared/unfinished.swift` and the history around it (needs no app).
- `tests/socket-deadline` — unit test for `readSocket` total-deadline enforcement (needs no app).
- `tests/synced-dictionary` — unit test for `Store.valid` / `Words.problem` validation (after `./build`, which fetches the engine).
- `tests/marks`, `tests/ambo RECORDING`, `tests/ambo-mac RECORDING.wav` — the marks (no app); a phone's and the Mac's dictation for Ambo on the running test copy, which takes the recording for its microphone (`TESTCOPY`, compiled only with `TEST=1`). They need `SIGN_ID` and must not run at the same time.

## Invariants

- **Security**: every CLI mode but `--help` and `--version` checks `answersForItself()` (`responsibility_get_pid_responsible_for_pid`) and refuses execution when launched as its own responsible app/launchd job. Live dictionary edits and `--toggle` go over the `0600` Unix socket verified by `LOCAL_PEERTOKEN`. Every string returned to stdout/pasteboard passes `printable()`.
- **Offline**: zero network calls except user-confirmed model downloads (SHA-256 verified), Sparkle and, in signed builds, iCloud key-value sync of the synced settings.
- **Vendor integrity**: `./build` verifies `treesha` of `vendor/CTranscribe.framework` and `vendor/Sparkle.framework` on every build.
- **English-only UI**: `CFBundleLocalizations = [en]`; `L()` returns its English key.
- **Customizing locally**: edit source, run `./build`, replace `/Applications/STT.app`. Note: changing from Developer ID to an ad-hoc signature makes macOS re-ask Microphone and Accessibility permissions (`tccutil reset All com.geragaraza.stt` if stuck).
