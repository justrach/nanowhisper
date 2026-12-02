//! The app around the window: the keys it holds system-wide, the
//! microphone, the model's thread, the paste, the indicator and the menu
//! bar icon, and the one path a dictation takes through them:
//!
//!   key down → microphone → key up → model → tidy → paste → history
//!
//! Everything here runs on the main thread; the microphone's and the
//! model's threads only wake it.
const std = @import("std");
const nanoui = @import("nanoui");
const audio = @import("audio_mac.zig");
const dictation = @import("dictation.zig");
const engine_mod = @import("engine.zig");
const hotkey = @import("hotkey_mac.zig");
const hud_mod = @import("hud.zig");
const models = @import("models.zig");
const system = @import("system_mac.zig");
const text = @import("text.zig");
const view = @import("view.zig");
const settings_page = @import("view_settings.zig");
const History = @import("history.zig").History;
const KeyRecorder = @import("recorder_mac.zig").Recorder;
const Settings = @import("settings.zig").Settings;
const Parakeet = @import("parakeet.zig").Parakeet;
const windows = @import("windows_mac.zig");
const tap_mod = @import("tap_mac.zig");
const model_side = @import("app_model.zig");
const meeting_side = @import("app_meeting.zig");
const log = @import("log.zig");
const Choice = @import("shortcut.zig").Choice;

/// A take is announced (its sound, the indicator, Escape taken) only once
/// it has lasted this long: a modifier pressed on the way to another key
/// starts and drops a take without a flicker.
const announce_ms = 150;

/// Kept recording after the key comes up: the last word is often still
/// being said, and the microphone's buffers trail the voice.
const tail_ms = 200;

pub const Live = struct {
    app: *nanoui.App,
    gpa: std.mem.Allocator,
    io: std.Io,
    settings: Settings,
    history: History,
    library: models.Library,
    parakeet: Parakeet,
    engine: engine_mod.Engine,
    mic: audio.Recorder = .{},
    machine: dictation.Machine = .{},
    state: view.State,
    hud: hud_mod.Hud = .{},
    keys: KeyRecorder = .{},
    /// Watches Option held alone, and whether anything was typed or
    /// clicked since the last paste (tap_mac.zig).
    tap: tap_mod.Tap = .{},
    mute: audio.Mute = .{},
    /// The take whose start was announced.
    announced: u64 = 0,
    /// Nothing has been typed or clicked since the last paste: the next
    /// dictation reads on from it.
    untouched: bool = false,
    pasted_ms: i64 = 0,
    window: ?*nanoui.Window = null,
    hud_window: ?*nanoui.Window = null,
    tray: ?*nanoui.Tray = null,
    /// The take being heard or written: its number, its length, when the
    /// key came up, and whether the window's own button began it (its
    /// words are not pasted into the window that asked).
    take: u64 = 0,
    take_seconds: f32 = 0,
    released_ms: i64 = 0,
    from_button: bool = false,
    /// The last words written, for Paste Last when history keeps nothing. Owned.
    last_text: []u8 = &.{},
    /// What was on the clipboard before a paste, to give back. Owned.
    held_clipboard: ?[]u8 = null,
    clipboard_count: isize = 0,
    /// Each change of the indicator takes a number: a timer set to hide
    /// an earlier one finds a later one showing and leaves it.
    hud_ticket: u32 = 0,
    meetings: meeting_side.Meetings = .{},

    /// A headless smoke run (NANOWHISPER_SMOKE): the clipboard is left alone.
    smoke: bool = false,

    /// A take through the window's button, for the smoke run: step 0
    /// starts it, step 1 ends it.
    pub fn smokeStep(ctx: ?*anyopaque) callconv(.c) void {
        const l: *Live = @ptrCast(@alignCast(ctx.?));
        std.debug.print("smoke: dictate (phase {s}, indicator {s})\n", .{ @tagName(l.machine.phase), @tagName(l.hud.show) });
        hostDo(l, .dictate);
        std.debug.print("smoke: now phase {s}, indicator {s}, {d:.2} s heard\n", .{ @tagName(l.machine.phase), @tagName(l.hud.show), l.mic.seconds() });
    }

    /// Sets everything up in place: the engine's thread and the view keep
    /// pointers into `l`.
    pub fn init(l: *Live, app: *nanoui.App, store: nanoui.kv.Store, data_dir: []const u8, version: []const u8) !void {
        const gpa = app.gpa;
        l.* = .{
            .app = app,
            .gpa = gpa,
            .io = app.io,
            .settings = Settings.load(gpa, store),
            .history = undefined,
            .library = try models.Library.init(gpa, app.io, data_dir),
            .parakeet = .{ .gpa = gpa, .io = app.io },
            .engine = undefined,
            .state = undefined,
        };
        const history_path = try std.fs.path.join(gpa, &.{ data_dir, "history.jsonl" });
        defer gpa.free(history_path);
        l.history = History.open(gpa, app.io, history_path, l.now(), l.settings.retention.seconds());
        l.engine = .{ .gpa = gpa, .io = app.io, .backend = l.parakeet.backend(), .notify = .{ .ctx = l, .func = engineWoke } };
        l.state = view.State.init(gpa, &l.settings, &l.history, &l.library);
        l.state.host = .{ .ctx = l, .func = hostDo };
        l.state.version = version;
        l.state.now = l.now();
        l.library.notify = .{ .ctx = l, .func = model_side.downloadEnded };
        l.mic.gpa = gpa;
        l.mic.wake = .{ .ctx = l, .func = meterMoved };
        l.hud.recorder = &l.mic;
        l.machine.mode = l.settings.mode;
        // The catalog's model, if it is already here and none was chosen.
        if (l.settings.model.len == 0 and l.library.installed(models.catalog[models.recommended].id))
            l.settings.setModel(models.catalog[models.recommended].id);
        try meeting_side.init(l, data_dir);
        try l.engine.start();
    }

    pub fn deinit(l: *Live) void {
        l.keys.stop();
        l.tap.stop();
        l.mute.end();
        l.mic.deinit();
        meeting_side.deinit(l);
        l.engine.stop();
        l.library.deinit();
        l.state.deinit();
        l.history.deinit();
        l.settings.deinit();
        l.gpa.free(l.last_text);
        if (l.held_clipboard) |c| l.gpa.free(c);
    }

    /// What only a real run does: the keys, the menu bar, the indicator,
    /// the model. A headless run (a snapshot, a script) stops before it.
    pub fn goLive(l: *Live) void {
        log.line("going live: shortcut {f}, mode {s}, mic ready {}, model \"{s}\"", .{ l.settings.shortcut, @tagName(l.settings.mode), l.settings.mic_ready, l.settings.model });
        hotkey.listen(.{ .ctx = l, .func = onKey });
        if (!l.settings.dock_icon) system.setDockIcon(l.app, false);
        l.state.accessibility = system.accessibility();
        l.registerKeys();
        l.hud_window = windows.makeHud(l.app, &l.hud) catch null;
        l.tray = l.app.newTray(.{ .symbol = "waveform", .tooltip = "nanowhisper", .menu = &.{
            .{ .label = "Open nanowhisper", .click = .of(l, menuOpen) },
            .{ .label = "Paste Last Dictation", .click = .of(l, menuPasteLast) },
            .separator,
            .{ .label = "Quit nanowhisper", .role = .quit },
        } }) catch null;
        l.refreshPermissions();
        l.applySettings();
        model_side.load(l);
        log.line("live: microphone {s}, accessibility {}, tap {}, indicator window {}, menu bar icon {}", .{ @tagName(l.state.microphone), l.state.accessibility, l.tap.running(), l.hud_window != null, l.tray != null });
    }

    /// What Settings switches that the system has to be told about.
    fn applySettings(l: *Live) void {
        l.machine.mode = l.settings.mode;
        // Ready only once allowed: before that the system would ask at launch.
        l.mic.setWarm(l.settings.mic_ready and l.state.microphone == .granted);
        system.setDockIcon(l.app, l.settings.dock_icon);
        l.state.login = system.opensAtLogin();
    }

    // ----- time -----

    fn now(l: *Live) i64 {
        return std.Io.Clock.real.now(l.io).toSeconds();
    }

    fn nowMs(l: *Live) i64 {
        return std.Io.Clock.awake.now(l.io).toMilliseconds();
    }

    // ----- keys -----

    /// Takes the keys Settings names. Option alone is watched by the event
    /// tap, which the system allows only with Accessibility: until then
    /// the fallback combination stands in.
    fn registerKeys(l: *Live) void {
        const p = l.settings.paste_last;
        hotkey.register(.paste_last, p.code, p.mods) catch {};
        // The tap also tells whether anything was typed since a paste.
        const tapping = l.state.accessibility and l.tap.start(.{ .ctx = l, .event = tapped, .touched = touched, .now_ms = tapNow });
        var key = l.settings.shortcut;
        l.state.shortcut_fallback = key.alone() and !tapping;
        log.line("keys: {f}, tap {}", .{ key, tapping });
        if (key.alone()) {
            if (tapping) return hotkey.unregister(.dictate);
            key = Choice.fallback;
        }
        hotkey.register(.dictate, key.code, key.mods) catch l.state.toaster.push(.{ .status = .warning, .title = "Shortcut unavailable", .message = "macOS keeps those keys. Record another in Settings.", .duration = 6 });
    }

    fn tapNow(ctx: *anyopaque) i64 {
        const l: *Live = @ptrCast(@alignCast(ctx));
        return l.nowMs();
    }

    /// Option went down alone, came up, or turned out to be part of a chord.
    fn tapped(ctx: *anyopaque, e: tap_mod.Event) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        if (!l.settings.shortcut.alone()) return;
        if (e == .chord) log.line("option: chord", .{});
        switch (e) {
            .none => {},
            .down => onKey(l, .dictate, true),
            .up => onKey(l, .dictate, false),
            // Option on its way to another key: not a take. A locked,
            // hands-free take is typed alongside and stays.
            .chord => if (l.machine.phase == .recording and !l.machine.locked) l.act(l.machine.cancel()),
        }
    }

    /// A key or a click reached some app: the next dictation starts afresh.
    /// (The paste's own ⌘V passes through here too, just after it.)
    fn touched(ctx: *anyopaque) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        if (l.nowMs() - l.pasted_ms > 200) l.untouched = false;
    }

    fn onKey(ctx: *anyopaque, slot: hotkey.Slot, down: bool) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        log.line("key {s} {s} (phase {s})", .{ @tagName(slot), if (down) "down" else "up", @tagName(l.machine.phase) });
        switch (slot) {
            .dictate => {
                l.machine.mode = l.settings.mode;
                l.from_button = false;
                l.act(l.machine.key(down, l.nowMs()));
            },
            .paste_last => if (down) l.pasteLast(),
            .cancel => if (down) l.act(l.machine.cancel()),
        }
    }

    fn keyRecorded(ctx: *anyopaque, r: @import("shortcut.zig").Recorded) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        settings_page.took(&l.state, r);
        l.redraw();
    }

    // ----- a take -----

    fn act(l: *Live, action: dictation.Action) void {
        switch (action) {
            .none => {},
            .start => l.begin(),
            // The tail first: the machine already counts the take as ending.
            .finish => nanoui.App.after(tail_ms, l, finishC),
            .discard => l.discard(),
        }
        l.sync();
    }

    fn begin(l: *Live) void {
        l.refreshPermissions();
        if (!l.state.hasModel()) {
            l.machine.failed();
            l.state.page = .models;
            l.note("Choose a model first", true);
            return l.showWindow();
        }
        l.mic.start() catch {
            l.machine.failed();
            return l.note("No microphone", true);
        };
        l.take += 1;
        // The window's button means it; a key may be on its way elsewhere.
        if (l.from_button) l.announce() else nanoui.App.after(announce_ms, l, announceC);
        // The longest take: ended for you rather than lost.
        nanoui.App.after(audio.max_samples / audio.sample_rate * 1000, l, fullC);
    }

    fn announceC(ctx: ?*anyopaque) callconv(.c) void {
        const l: *Live = @ptrCast(@alignCast(ctx.?));
        if (l.machine.phase == .recording and l.announced != l.take) l.announce();
    }

    /// The take is on: say so, and take what a take takes.
    fn announce(l: *Live) void {
        l.announced = l.take;
        log.line("take {d} announced", .{l.take});
        hotkey.register(.cancel, 53, 0) catch {};
        l.sound("Tink");
        if (l.settings.while_dictating == .mute) l.mute.begin();
        l.showHud(.listening);
        if (l.tray) |t| t.setSymbol("waveform.circle.fill");
    }

    fn fullC(ctx: ?*anyopaque) callconv(.c) void {
        const l: *Live = @ptrCast(@alignCast(ctx.?));
        if (l.mic.seconds() < audio.max_samples / audio.sample_rate - 1) return; // a later take's
        l.act(l.machine.full(l.nowMs()));
    }

    fn endRecording(l: *Live) []f32 {
        hotkey.unregister(.cancel);
        l.mute.end();
        if (l.tray) |t| t.setSymbol("waveform");
        return l.mic.stop();
    }

    fn discard(l: *Live) void {
        const heard = l.endRecording();
        if (heard.len > 0) l.gpa.free(heard);
        l.hideHud();
    }

    fn finishC(ctx: ?*anyopaque) callconv(.c) void {
        const l: *Live = @ptrCast(@alignCast(ctx.?));
        l.finish();
        l.sync();
    }

    fn finish(l: *Live) void {
        if (l.machine.phase != .transcribing) return;
        const heard = l.endRecording();
        log.line("take {d} ended: {d} samples, speech {}", .{ l.take, heard.len, heard.len > 0 and dictation.heard(heard) });
        if (l.announced == l.take) l.sound("Pop");
        if (heard.len == 0 or !dictation.heard(heard)) {
            // Silence is let go quietly: no words, no complaint.
            if (heard.len > 0) l.gpa.free(heard);
            l.machine.done();
            return l.hideHud();
        }
        l.take_seconds = @as(f32, @floatFromInt(heard.len)) / audio.sample_rate;
        l.released_ms = l.nowMs();
        l.engine.transcribe(l.take, heard);
        l.showHud(.writing);
    }

    fn engineWoke(ctx: *anyopaque) void {
        _ = nanoui.App.onMain(ctx, drainC);
    }

    fn drainC(ctx: ?*anyopaque) callconv(.c) void {
        const l: *Live = @ptrCast(@alignCast(ctx.?));
        while (l.engine.take()) |r| {
            defer l.gpa.free(r.text);
            if (meeting_side.wrote(l, r)) continue;
            l.machine.done();
            log.line("take {d} written: {d} characters, failed {}", .{ r.id, r.text.len, r.failed });
            if (r.failed) l.note("Couldn't write that", true) else l.deliver(r.text);
        }
        l.sync();
    }

    /// The model's words, tidied, put where the cursor is, and kept.
    fn deliver(l: *Live, raw: []const u8) void {
        const tidy = text.tidy(l.gpa, raw) catch return l.hideHud();
        defer l.gpa.free(tidy);
        const list = text.parseReplacements(l.gpa, l.settings.replacements) catch &.{};
        defer l.gpa.free(list);
        const words = text.replace(l.gpa, tidy, list) catch return l.hideHud();
        defer l.gpa.free(words);
        if (words.len == 0) return l.hideHud();
        // The output steps: after the replacements.
        if (l.settings.lowercase) text.lowercase(words);
        const said = if (l.settings.no_final_period) text.withoutFinalPeriod(words) else words;
        if (said.len == 0) return l.hideHud();

        // Right after another dictation, with nothing typed since: it reads on.
        const follows = l.settings.join and l.untouched and l.tap.running() and !l.from_button and l.last_text.len > 0;
        const out = if (follows) text.joined(l.gpa, l.last_text, said) catch return l.hideHud() else l.gpa.dupe(u8, said) catch return l.hideHud();
        defer l.gpa.free(out);
        const pasted = l.paste(out, !l.from_button);
        log.line("paste: pressed {}, joined {}", .{ pasted, follows });
        if (pasted) {
            l.untouched = true;
            l.pasted_ms = l.nowMs();
        }
        l.keepLast(said);
        const ms: u32 = @intCast(std.math.clamp(l.nowMs() - l.released_ms, 0, std.math.maxInt(u32)));
        l.history.add(.{
            .text = said,
            .raw = if (std.mem.eql(u8, tidy, said)) "" else tidy,
            .seconds = l.take_seconds,
            .ms = ms,
            .model = model_side.name(l),
        }, l.now(), l.settings.retention.seconds());
        if (pasted) l.hideHud() else l.note("Copied: ⌘V to paste", false);
    }

    fn keepLast(l: *Live, words: []const u8) void {
        const copy = l.gpa.dupe(u8, words) catch return;
        l.gpa.free(l.last_text);
        l.last_text = copy;
    }

    // ----- paste -----

    /// Puts `words` on the clipboard and, when allowed and wanted, presses
    /// ⌘V. True when they were pasted, false when they only wait there.
    fn paste(l: *Live, words: []const u8, press: bool) bool {
        const can_press = press and system.accessibility();
        if (can_press and l.settings.restore_clipboard and l.held_clipboard == null)
            l.held_clipboard = nanoui.clipboard.readText(l.gpa) catch null;
        if (l.smoke) return false;
        nanoui.clipboard.writeText(words);
        l.clipboard_count = nanoui.clipboard.changeCount();
        if (!can_press) return false;
        system.pressPaste();
        // Long enough for the app to have read it; then the old clipboard.
        if (l.held_clipboard != null) nanoui.App.after(500, l, restoreC);
        return true;
    }

    fn restoreC(ctx: ?*anyopaque) callconv(.c) void {
        const l: *Live = @ptrCast(@alignCast(ctx.?));
        const held = l.held_clipboard orelse return;
        l.held_clipboard = null;
        defer l.gpa.free(held);
        // Something else was copied meanwhile: that is the clipboard now.
        if (nanoui.clipboard.changeCount() != l.clipboard_count) return;
        nanoui.clipboard.writeText(held);
    }

    fn pasteLast(l: *Live) void {
        const words = if (l.history.last()) |e| e.text else l.last_text;
        if (words.len == 0) return nanoui.shell.beep();
        if (!l.paste(words, true)) l.note("Copied: ⌘V to paste", false);
    }

    // ----- what the view asks -----

    fn hostDo(ctx: ?*anyopaque, action: view.Action) void {
        const l: *Live = @ptrCast(@alignCast(ctx.?));
        log.line("view asks: {s}", .{@tagName(action)});
        switch (action) {
            .record => |slot| if (slot != null) {
                // Given back while recording: pressed, they are the new key, not a command.
                hotkey.unregister(.dictate);
                hotkey.unregister(.paste_last);
                l.keys.start(.{ .ctx = l, .func = keyRecorded });
            } else {
                l.keys.stop();
                l.registerKeys();
            },
            .shortcuts_changed => l.registerKeys(),
            .settings_changed => l.applySettings(),
            .open_at_login => |on| {
                if (!system.setOpensAtLogin(on)) l.state.toaster.push(.{ .status = .warning, .title = "Couldn't change that", .message = "Opening at login needs nanowhisper running as an app (zig build app).", .duration = 6 });
                l.state.login = system.opensAtLogin();
            },
            .ask_microphone => if (system.microphone() == .denied) system.openMicrophoneSettings() else system.askMicrophone(.{ .ctx = l, .func = answered }),
            .ask_accessibility => system.askAccessibility(),
            .download => |i| _ = l.library.download(i),
            .cancel_download => l.library.cancel(),
            .use_model => |id| {
                l.settings.setModel(id);
                model_side.load(l);
            },
            // Once this event is done: a panel must not open mid-frame.
            .choose_model_file => nanoui.App.soon(l, model_side.chooseFileC),
            .copy => |words| nanoui.clipboard.writeText(words),
            .meeting => meeting_side.toggle(l),
            .sample_meeting => meeting_side.playSample(l),
            .dictate => {
                l.from_button = true;
                // The button taps, whatever the key's mode.
                const ms = l.nowMs();
                l.act(if (l.machine.phase == .recording) l.machine.full(ms) else l.machine.key(true, ms));
            },
        }
        l.sync();
    }

    fn answered(ctx: *anyopaque) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        l.sync();
    }

    // ----- the window, the indicator, the menu -----

    /// The view's copy of what the app knows, and a frame to show it.
    pub fn sync(l: *Live) void {
        l.state.phase = l.machine.phase;
        l.state.model = l.engine.status.load(.acquire);
        l.state.now = l.now();
        l.refreshPermissions();
        l.redraw();
    }

    pub fn refreshPermissions(l: *Live) void {
        const had_mic = l.state.microphone == .granted;
        const had_access = l.state.accessibility;
        l.state.microphone = switch (system.microphone()) {
            .unknown => .unknown,
            .denied => .denied,
            .granted => .granted,
        };
        l.state.accessibility = system.accessibility();
        // Newly allowed: what was waiting on it starts.
        if (!had_mic and l.state.microphone == .granted) l.mic.setWarm(l.settings.mic_ready);
        if (!had_access and l.state.accessibility and l.hud_window != null) l.registerKeys();
    }

    /// The app came forward: a permission may have been given meanwhile.
    pub fn activated(ctx: ?*anyopaque, active: bool) void {
        const l: *Live = @ptrCast(@alignCast(ctx.?));
        log.line("app {s}; window on this desktop {}", .{ if (active) "active" else "inactive", windows.here(l.window) });
        if (active) l.sync();
    }

    pub fn redraw(l: *Live) void {
        if (l.window) |w| if (w.isVisible()) w.redraw();
    }

    pub fn showWindow(l: *Live) void {
        if (l.window) |w| w.focus();
        l.sync();
    }

    pub fn reopened(ctx: ?*anyopaque) void {
        const l: *Live = @ptrCast(@alignCast(ctx.?));
        l.showWindow();
    }

    /// The close button hides the window: the keys go on working.
    /// The app is quitting by its own doing (the menu, ⌘Q).
    pub fn terminating(_: ?*anyopaque) void {
        log.line("quitting (asked to)", .{});
    }

    pub fn shouldClose(ctx: *anyopaque, w: *nanoui.Window) bool {
        _ = ctx;
        log.line("window closed (hidden; still running)", .{});
        w.hide();
        return false;
    }

    fn menuOpen(l: *Live, _: *nanoui.menu.Item) void {
        l.showWindow();
    }

    fn menuPasteLast(l: *Live, _: *nanoui.menu.Item) void {
        // The menu closes first, and the app under it has the keys again.
        nanoui.App.after(150, l, struct {
            fn f(ctx: ?*anyopaque) callconv(.c) void {
                const live: *Live = @ptrCast(@alignCast(ctx.?));
                live.pasteLast();
            }
        }.f);
    }

    fn meterMoved(ctx: *anyopaque) void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        if (l.hud_window) |w| w.redrawFromAnyThread();
    }

    fn showHud(l: *Live, show: hud_mod.Show) void {
        l.hud_ticket +%= 1;
        l.hud.show = show;
        const w = l.hud_window orelse return;
        if (l.settings.hud == .off) return w.hide();
        windows.placeHud(w, l.settings.hud == .bottom);
        windows.showHud(w);
        w.redraw();
    }

    fn hideHud(l: *Live) void {
        l.hud_ticket +%= 1;
        l.hud.show = .hidden;
        if (l.hud_window) |w| w.hide();
    }

    /// A word on the indicator, gone again after a moment.
    fn note(l: *Live, words: []const u8, bad: bool) void {
        l.hud.note = words;
        l.hud.bad = bad;
        if (bad) l.sound("Basso");
        l.showHud(.note);
        nanoui.App.after(if (bad) 1600 else 1200, l, hideNoteC);
    }

    fn hideNoteC(ctx: ?*anyopaque) callconv(.c) void {
        const l: *Live = @ptrCast(@alignCast(ctx.?));
        // Only the note this timer was set for: a take begun since stays.
        if (l.hud.show == .note) l.hideHud();
    }

    fn sound(l: *Live, name: []const u8) void {
        if (l.settings.sounds) system.playSound(name);
    }
};
