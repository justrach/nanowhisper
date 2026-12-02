<img src="assets/icon-512.png" width="96" alt="nanowhisper's icon: a voice's wave ending in a text caret">

# nanowhisper

Local voice dictation for the Mac: hold a key, speak, and the words are pasted where your cursor is. The window is drawn by [nanoui](https://github.com/justrach/nanoui); the speech model is NVIDIA's Parakeet Unified English, run by [nanoattention](https://github.com/justrach/nanoattention)'s Metal kernels inside the app. After the model's download nothing leaves the Mac.

```sh
zig build run                       # the app: a window, a menu bar icon, the keys
zig build app                       # zig-out/Nanowhisper.app
zig build test                      # logic and views, offscreen
zig-out/bin/nanowhisper transcribe clip.wav
```

Zig 0.17.0 and an Apple Silicon Mac. nanoui and nanoattention are fetched by the build (`build.zig.zon`).

## What it does

- **Dictation.** Hold ⌥ (Option, alone) and speak; let go and the words are pasted. Double-tap ⌥ to talk hands-free until the next press. A take held for ten seconds is offered the same in the indicator: tap ⇧ with ⌥ still down (any time after the first second), let go, and press ⌥ again to finish. Settings has Hold only, Tap, and any recorded key instead. Escape cancels a take. A take under 300 ms, or one of silence, is dropped quietly, and ⌥ pressed on the way to another key (⌥←, ⌥-click) never starts one you would notice.
- **First words kept.** The microphone stays ready between takes (switchable), so a take begins 450 ms before its key. A Bluetooth headset's microphone is passed over for the Mac's own.
- **Paste.** The words go on the clipboard and ⌘V is pressed for you (Accessibility permission); what you had copied is put back half a second later. A dictation right after another, with nothing typed in between, reads on from it. ⌥⇧V pastes the last dictation again.
- **Output steps.** Replacements (`nano ui => nanoui`, `um =>`: whole words, any capitals, the longest match winning), then No final period and Lowercase if switched on.
- **Tidying.** Off until switched on in Settings, once its model is downloaded on the Models page (LFM3 1.7B, 0.95 GB, run by nanoattention's language engine). A small language model on the Mac takes the ums, stutters and false starts out of a dictation and fixes its punctuation before it is pasted: "um so i think we should uh move the the meeting to thursday" is pasted as "So I think we should move the meeting to Thursday." It is shown a pattern rather than asked, and its reply is only used when it is the same words tidied (about as many of them, hardly one that was not said): a dictated question is not answered, an instruction not carried out. It takes 0.1 to 0.4 s on an M4 Pro; after 1.5 s, or with a reply that is anything else, the words go out as heard. History keeps what the speech model wrote beside what was pasted, and the words your replacements write are passed on as yours to spell.
- **Indicator.** A small pill at the bottom of the screen (or the top): a wave that swells with your voice while it listens, a ripple while it writes. Under it, the words as far as they have been heard: every half second or so the last 20 s of the take are transcribed for showing (switchable; what is pasted is still the whole take, written once when the key comes up). It never takes the keys or a click. The Mac's sound can be muted for the length of a take.
- **History.** Dictations kept for 7 days by default (off, a day, a month, for good), searched as you type, with what the model first wrote and how long it took.
- **Meetings.** Off until switched on in Settings. Start recording on the Meetings page as a call begins: your side is heard from the microphone, the other side from what the Mac plays (a Core Audio process tap, macOS 14.2 and later; the system asks once for leave to record its sound). Each side is cut at its pauses (in the middle of a 500 ms one once a piece is 4 s long, a 300 ms one after 8 s, never more than 12 s) and written by the same model as it goes, as turns marked You and Them with their times. The page is a card per meeting: while one records, its turns run down a rail that ends in a wave of whoever is heard now, and each turn fades in as it is written; kept, it opens with who spoke when across the call, you above the line and them below. With nothing recording the page is one button, beside whether each side can be heard, and all meetings are cards with their length and that same chart. With no call to hand, Play a sample meeting has the Mac's own voices speak a short one, which is cut and written exactly as a real call is (nothing is recorded for it, nothing sounds, and it is spoken once and kept, so it starts at once after the first time); `nanowhisper --sample-meeting` opens the app on it. A meeting is a folder, `~/Library/Application Support/nanowhisper/meetings/<id>/`, holding `manifest.json` and `transcript.jsonl` (a turn a line: `start_ms`, `end_ms`, `speaker`, `text`, and `voice` where their voices were told apart); the audio is not kept. Dictation goes on working meanwhile. Without headphones the microphone hears the other side out of the speakers: the two sides' loudness is compared 20 ms at a time, a stretch of the microphone that is the other side alone is not written, and a sentence of theirs that still comes out among your words is taken out. What you say while they are speaking is lost then (the model cannot write two voices at once); with headphones nothing is.
- **Whose voice.** Off until switched on in Settings (under Meetings), once its model is downloaded on the Models page (CAM++ from 3D-Speaker, 27 MB, Apache-2.0, run by nanoattention's voice network on the CPU). The other side of a call is one stream with everyone in it; with this on, each piece of it is listened to a second and a half at a time, cut where the voice changes, and each part written as Speaker 1, Speaker 2 and so on, in the order they were first heard. A stretch joins the voice it is most like, begins a new one when it is like none, and is left as Them when it is neither, or is under half a second: no name is better than the wrong one. A voice is a number within one meeting. Nothing of it is kept, and no one is recognised from one meeting to the next. What it cannot do: two people speaking at once are one voice or none, a word or two ("Me too.") between other people's sentences goes to a neighbour, and two voices much alike may be written as one. On a made-up call of four of the Mac's voices, 16 of 18 lines were written under the right speaker (one of them less its first word, which went to the speaker before), one was left as Them, and one two-word line went to the next speaker. It has not yet been measured on a recorded call of real people.
- **Model.** NVIDIA's Parakeet Unified English, downloaded once (698 MB) as the published file, checked against its SHA-256, and converted on the Mac into the checkpoint nanoattention maps. An 11 s take is written in about 70 ms on an M4 Pro.
- **The window by keyboard.** Escape backs out of what is open (a dictation's detail, a search, a meeting) and, with nothing open, puts the window away; ⌘1 to ⌘6 are the pages, ⌘F searches History, ⌘, is Settings, ⌘W puts the window away, and ↑ ↓ go through History's dictations.
- **Command line and MCP.** `nanowhisper transcribe clip.wav`, `nanowhisper history [--grep TEXT] [--json]`, `nanowhisper meetings list` and `meetings show ID` (`--json` for either), and `nanowhisper mcp`: a Model Context Protocol server on stdio that reads the history file and the meetings folder and runs the model without the app. Its tools: `list_dictations`, `search_dictations`, `get_dictation`, `transcribe_file`, and for meetings `list_meetings`, `search_transcripts` and `get_transcript` (a time range, one speaker, and long transcripts a page at a time with a cursor).

```json
{ "mcpServers": { "nanowhisper": { "command": "/path/to/nanowhisper", "args": ["mcp"] } } }
```

Until Accessibility is given, ⌥ alone cannot be watched: ⌃⌥Space dictates meanwhile, and the words wait on the clipboard.

## Layout

```
src/main.zig          the app, or a command; cli.zig, the commands
src/app.zig           the controller: key → microphone → model; app_deliver.zig: → tidy → paste → history
src/cleanup.zig       the clean-up model: its pattern, what is accepted of its reply, its thread
src/app_live.zig      the words shown while they are spoken
src/dictation.zig     what the key does, as a machine fed presses
src/engine.zig        the model's thread; parakeet.zig, its backend (nanoattention)
src/models.zig        the catalog, the download, the conversion
src/audio_mac.zig     the microphone (AudioQueue, 16 kHz mono), its pre-roll, the mute
src/hotkey_mac.zig    system-wide keys with their release (Carbon)
src/tap_mac.zig       a modifier held alone as the key (a listen-only event tap)
src/meeting.zig       a meeting being recorded: its streams cut, your voice told from theirs, turns written
src/meeting_cut.zig   cutting a stream at its pauses; meeting_echo.zig, whose voice the microphone heard
src/meeting_words.zig a sentence of theirs among your words; meeting_probe.zig, recording and replaying streams
src/meeting_voices.zig whose voice each stretch of the other side is: cut where it changes, grouped by person
src/meeting_store.zig meetings on disk: a manifest and a transcript each; list, read, search
src/meeting_sample.zig
                      a sample call in the Mac's voices, played into a meeting to show the page at work
src/meeting_audio_mac.zig
                      a meeting's two streams: the Mac's sound (a process tap) and the microphone
src/resample.zig      a device's rate made the model's 16 kHz
src/app_meeting.zig   the app's side of a meeting; app_model.zig, of the model
src/mcp.zig           the MCP server; mcp_meetings.zig, its meeting tools
src/system_mac.zig    permissions, and the ⌘V
src/hud.zig           the indicator; windows_mac.zig, its window
src/text.zig          tidying and replacements
src/palette.zig       the window's colors: Codegraff Light and Dark, as the Harness app has them
src/history.zig       past dictations, a JSON line each
src/settings.zig      what is remembered between launches
src/view*.zig         the window: Home, History, Meetings (view_meeting_card.zig, one meeting), Words, Models, Settings
src/view_keys.zig     the window by keyboard
src/tests*.zig        the tests
```

Every file is at most 600 lines; native code is called through `nanoui.objc` and `extern` declarations.

## Not yet

- Annotate, per-app modes, vocabulary biasing, pausing media, the local HTTP API and control of the running app from the command line.
- For meetings: starting by itself when a call does, summaries and chapters, telling apart the voices on the other side, keeping the audio, renaming a meeting, and writing what you say while the other side is speaking when you have no headphones on.
- Takes longer than 123 s in one go (a dictation; a meeting is cut into pieces).
- Only text is put back on the clipboard after a paste.
- macOS only; an ad-hoc signed bundle asks for its permissions again after each rebuild.

## License

MIT: see [LICENSE](LICENSE). The Parakeet model is NVIDIA's, under the NVIDIA Open Model License, and is downloaded, not shipped here.
