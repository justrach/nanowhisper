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

- **Dictation.** Hold ⌥ (Option, alone) and speak; let go and the words are pasted. Double-tap ⌥ to talk hands-free until the next press. Settings has Hold only, Tap, and any recorded key instead. Escape cancels a take. A take under 300 ms, or one of silence, is dropped quietly, and ⌥ pressed on the way to another key (⌥←, ⌥-click) never starts one you would notice.
- **First words kept.** The microphone stays ready between takes (switchable), so a take begins 450 ms before its key. A Bluetooth headset's microphone is passed over for the Mac's own.
- **Paste.** The words go on the clipboard and ⌘V is pressed for you (Accessibility permission); what you had copied is put back half a second later. A dictation right after another, with nothing typed in between, reads on from it. ⌥⇧V pastes the last dictation again.
- **Output steps.** Replacements (`nano ui => nanoui`, `um =>`: whole words, any capitals, the longest match winning), then No final period and Lowercase if switched on.
- **Indicator.** A small pill at the top or bottom of the screen: a wave that swells with your voice while it listens, a ripple while it writes. It never takes the keys or a click. The Mac's sound can be muted for the length of a take.
- **History.** Dictations kept for 7 days by default (off, a day, a month, for good), searched as you type, with what the model first wrote and how long it took.
- **Meetings.** Off until switched on in Settings. Start recording on the Meetings page as a call begins: your side is heard from the microphone, the other side from what the Mac plays (a Core Audio process tap, macOS 14.2 and later; the system asks once for leave to record its sound). Each side is cut at its pauses (in the middle of a 400 ms one once a piece is 10 s long, a 300 ms one after 18 s, never more than 120 s) and written by the same model as it goes, as turns marked You and Them with their times. The page is a card per meeting: while one records, its turns run down a rail that ends in a wave of whoever is heard now, and each turn fades in as it is written; kept, it opens with who spoke when across the call, you above the line and them below. With nothing recording the page is one button, beside whether each side can be heard, and all meetings are cards with their length and that same chart. With no call to hand, Play a sample meeting has the Mac's own voices speak a short one, which is cut and written exactly as a real call is (nothing is recorded for it, and nothing sounds); `nanowhisper --sample-meeting` opens the app on it. A meeting is a folder, `~/Library/Application Support/nanowhisper/meetings/<id>/`, holding `manifest.json` and `transcript.jsonl` (a turn a line: `start_ms`, `end_ms`, `speaker`, `text`); the audio is not kept. Dictation goes on working meanwhile.
- **Model.** NVIDIA's Parakeet Unified English, downloaded once (698 MB) as the published file, checked against its SHA-256, and converted on the Mac into the checkpoint nanoattention maps. An 11 s take is written in about 70 ms on an M4 Pro.
- **Command line and MCP.** `nanowhisper transcribe clip.wav`, `nanowhisper history [--grep TEXT] [--json]`, `nanowhisper meetings list` and `meetings show ID` (`--json` for either), and `nanowhisper mcp`: a Model Context Protocol server on stdio that reads the history file and the meetings folder and runs the model without the app. Its tools: `list_dictations`, `search_dictations`, `get_dictation`, `transcribe_file`, and for meetings `list_meetings`, `search_transcripts` and `get_transcript` (a time range, one speaker, and long transcripts a page at a time with a cursor).

```json
{ "mcpServers": { "nanowhisper": { "command": "/path/to/nanowhisper", "args": ["mcp"] } } }
```

Until Accessibility is given, ⌥ alone cannot be watched: ⌃⌥Space dictates meanwhile, and the words wait on the clipboard.

## Layout

```
src/main.zig          the app, or a command; cli.zig, the commands
src/app.zig           the controller: key → microphone → model → tidy → paste → history
src/dictation.zig     what the key does, as a machine fed presses
src/engine.zig        the model's thread; parakeet.zig, its backend (nanoattention)
src/models.zig        the catalog, the download, the conversion
src/audio_mac.zig     the microphone (AudioQueue, 16 kHz mono), its pre-roll, the mute
src/hotkey_mac.zig    system-wide keys with their release (Carbon)
src/tap_mac.zig       a modifier held alone as the key (a listen-only event tap)
src/meeting.zig       a meeting being recorded: its streams cut at pauses, transcribed, written as turns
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
src/tests*.zig        the tests
```

Every file is at most 600 lines; native code is called through `nanoui.objc` and `extern` declarations.

## Not yet

- Annotate, per-app modes, vocabulary biasing, live text while speaking, pausing media, the local HTTP API and control of the running app from the command line.
- For meetings: starting by itself when a call does, summaries and chapters, telling apart the voices on the other side, keeping the audio, renaming a meeting, and cancelling your own echo (without headphones the microphone hears the other side too, and writes it under You as well).
- Takes longer than 123 s in one go (a dictation; a meeting is cut into pieces).
- Only text is put back on the clipboard after a paste.
- macOS only; an ad-hoc signed bundle asks for its permissions again after each rebuild.

## License

MIT: see [LICENSE](LICENSE). The Parakeet model is NVIDIA's, under the NVIDIA Open Model License, and is downloaded, not shipped here.
