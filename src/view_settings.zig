//! Settings: the keys, how they behave, the language, the indicator, how
//! long history is kept, and whether meetings can be recorded. And Words:
//! what to write another way.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const kit = nanoui.kit;
const view = @import("view.zig");
const State = view.State;
const settings_mod = @import("settings.zig");
const shortcut = @import("shortcut.zig");
const Slot = @import("hotkey_mac.zig").Slot;
const Mode = @import("dictation.zig").Mode;
const models = @import("models.zig");

pub fn draw(s: *State, c: *ui.Context) void {
    const body = view.page(c, "Settings", "");
    defer body.end();
    const st = s.settings;

    {
        const box = view.card(c);
        defer box.end();
        key(s, c, .dictate, "Dictation shortcut", if (s.shortcut_fallback)
            "Holding ⌥ alone needs Accessibility (below). Until then ⌃⌥Space dictates."
        else
            "From any app.");
        ui.divider(c);
        {
            const line = view.row(c, "Shortcut mode", st.mode.about());
            defer line.end();
            var chosen: ?usize = @backingInt(st.mode);
            if (kit.select(c, "mode", &Mode.labels, &chosen, .{ .width = 190 })) {
                st.setMode(@fromBackingInt(@intCast(chosen orelse 0)));
                s.host.do(.settings_changed);
            }
        }
        ui.divider(c);
        key(s, c, .paste_last, "Paste last dictation", "Puts the last one in again, wherever the cursor is.");
    }

    {
        const box = view.card(c);
        defer box.end();
        if (flag(c, "Keep the microphone ready", "A take then begins just before the key, so a first word isn't cut off. The Mac's microphone light stays on.", st.mic_ready)) |on| {
            st.setFlag("mic_ready", on);
            s.host.do(.settings_changed);
        }
        ui.divider(c);
        {
            const line = view.row(c, "While dictating", "What happens to the Mac's sound during a take.");
            defer line.end();
            var chosen: ?usize = @backingInt(st.while_dictating);
            if (kit.select(c, "while-dictating", &settings_mod.WhileDictating.labels, &chosen, .{ .width = 140 })) st.setWhileDictating(@fromBackingInt(@intCast(chosen orelse 0)));
        }
        ui.divider(c);
        {
            const line = view.row(c, "Indicator", "Shows while you dictate, at the top or the bottom of the screen.");
            defer line.end();
            var i: usize = @backingInt(st.hud);
            if (ui.segmented(c, &settings_mod.Hud.labels, &i)) st.setHud(@fromBackingInt(@intCast(i)));
        }
        ui.divider(c);
        if (flag(c, "Show words as I speak", "Under the indicator, as far as they have been heard. What is pasted is still the whole take, written once you let go.", st.live)) |on| st.setFlag("live", on);
        ui.divider(c);
        if (flag(c, "Sounds", "A tick as it starts listening, another as it stops.", st.sounds)) |on| st.setSounds(on);
    }

    {
        const box = view.card(c);
        defer box.end();
        if (flag(c, "Join dictations", "One right after another, with nothing typed in between, reads on from it: a space, and a capital only after a full stop.", st.join)) |on| st.setFlag("join", on);
        ui.divider(c);
        if (s.library.installed(models.catalog[models.cleanup].id)) {
            if (flag(c, "Tidy what I say", "A small language model on this Mac takes out the ums and false starts and fixes the punctuation before the words are pasted. It adds a fraction of a second; if it is slow, or changes more than that, the words go out as heard.", st.cleanup)) |on| {
                st.setFlag("cleanup", on);
                s.host.do(.settings_changed);
            }
        } else {
            const line = view.row(c, "Tidy what I say", "A small language model on this Mac takes out the ums and false starts and fixes the punctuation. It needs its model first (0.95 GB, on the Models page).");
            defer line.end();
            if (kit.button(c, "Models", .{ .size = .sm, .variant = .ghost }).clicked) s.page = .models;
        }
        ui.divider(c);
        if (flag(c, "No final period", "Leaves off the last full stop; ? and ! stay.", st.no_final_period)) |on| st.setFlag("no_final_period", on);
        ui.divider(c);
        if (flag(c, "Lowercase", "Writes everything in small letters.", st.lowercase)) |on| st.setFlag("lowercase", on);
        ui.divider(c);
        if (flag(c, "Give the clipboard back", "After pasting, what you had copied is on the clipboard again.", st.restore_clipboard)) |on| st.setRestoreClipboard(on);
        ui.divider(c);
        {
            const line = view.row(c, "Keep history for", "Dictations older than this are deleted.");
            defer line.end();
            var chosen: ?usize = @backingInt(st.retention);
            if (kit.select(c, "retention", &settings_mod.Retention.labels, &chosen, .{ .width = 130 })) st.setRetention(@fromBackingInt(@intCast(chosen orelse 2)));
        }
    }

    {
        const box = view.card(c);
        defer box.end();
        if (flag(c, "Meetings", "Record a call from the Meetings page: your side from the microphone, the other side from what the Mac plays, both written on this Mac. Off, nothing of the kind is ever heard.", st.meetings)) |on| {
            st.setFlag("meetings", on);
            s.host.do(.settings_changed);
        }
        if (st.meetings) {
            ui.divider(c);
            if (s.library.installed(models.catalog[models.voices].id)) {
                if (flag(c, "Tell their voices apart", "The people on the other side are written as Speaker 1, Speaker 2 and so on, by the sound of their voices. A voice is only a number within one meeting: none is kept, and none is given a name.", st.speakers)) |on| {
                    st.setFlag("speakers", on);
                    s.host.do(.settings_changed);
                }
            } else {
                const line = view.row(c, "Tell their voices apart", "The people on the other side are written as Speaker 1, Speaker 2 and so on. It needs its model first (27 MB, on the Models page).");
                defer line.end();
                if (kit.button(c, "Models", .{ .size = .sm, .variant = .ghost }).clicked) s.page = .models;
            }
        }
    }

    {
        const box = view.card(c);
        defer box.end();
        if (flag(c, "Open at login", "nanowhisper is there when the Mac starts.", s.login)) |on| s.host.do(.{ .open_at_login = on });
        ui.divider(c);
        if (flag(c, "Show in the Dock", "Off, it lives in the menu bar alone.", st.dock_icon)) |on| {
            st.setFlag("dock_icon", on);
            s.host.do(.settings_changed);
        }
    }

    {
        const box = view.card(c);
        defer box.end();
        {
            const line = view.row(c, "Microphone", switch (s.microphone) {
                .granted => "Allowed.",
                .denied => "Turned off for nanowhisper in System Settings.",
                .unknown => "Not asked yet.",
            });
            defer line.end();
            if (s.microphone == .granted) allowed(c) else if (kit.button(c, if (s.microphone == .denied) "Open Settings" else "Allow", .{ .size = .sm }).clicked) s.host.do(.ask_microphone);
        }
        ui.divider(c);
        {
            const line = view.row(c, "Accessibility", if (s.accessibility) "Allowed: nanowhisper pastes for you, and can watch ⌥ held alone." else "Needed to paste for you and to dictate with ⌥ alone.");
            defer line.end();
            if (s.accessibility) allowed(c) else if (kit.button(c, "Allow", .{ .size = .sm }).clicked) s.host.do(.ask_accessibility);
        }
    }
}

/// An on/off setting's row: the new value when it was switched.
fn flag(c: *ui.Context, title: []const u8, about: []const u8, value: bool) ?bool {
    ui.key(c, title);
    const line = view.row(c, title, about);
    defer line.end();
    var on = value;
    return if (ui.toggle(c, "", &on)) on else null;
}

fn allowed(c: *ui.Context) void {
    ui.icon(c, "checkmark.circle.fill", .{ .size = 16, .color = c.theme.success });
}

/// A shortcut's row: the keys as they read, and the button that records
/// new ones. While recording, the next key pressed in this window is it.
fn key(s: *State, c: *ui.Context, slot: Slot, title: []const u8, about: []const u8) void {
    const th = c.theme;
    const recording = s.recording == slot;
    ui.key(c, title);
    const line = view.row(c, title, if (recording and s.refused) "That key can't be used on its own: hold ⌘, ⌥ or ⌃ with it." else about);
    defer line.end();
    if (recording) {
        ui.text(c, "Press the keys…", .{ .size = 12.5, .color = th.accent });
        if (kit.button(c, "Cancel", .{ .variant = .ghost, .size = .sm }).clicked) stopRecording(s);
        return;
    }
    const current = if (slot == .dictate) s.settings.shortcut else s.settings.paste_last;
    kit.kbd(c, c.print("{f}", .{current}));
    if (slot == .dictate and !current.alone() and kit.button(c, "Use ⌥ alone", .{ .variant = .ghost, .size = .sm }).clicked) {
        s.settings.setShortcut(.dictate);
        s.host.do(.shortcuts_changed);
    }
    if (kit.button(c, "Record", .{ .size = .sm }).clicked) {
        s.recording = slot;
        s.refused = false;
        s.host.do(.{ .record = slot });
    }
}

fn stopRecording(s: *State) void {
    s.recording = null;
    s.refused = false;
    s.host.do(.{ .record = null });
}

/// A key was pressed while one was being recorded.
pub fn took(s: *State, r: shortcut.Recorded) void {
    const slot = s.recording orelse return;
    switch (r) {
        .unusable => s.refused = true,
        .cancel => stopRecording(s),
        .key => |k| {
            // The two can't share keys: the one being set wins nothing.
            const other = if (slot == .dictate) s.settings.paste_last else s.settings.shortcut;
            if (k.eql(other)) {
                s.refused = false;
                s.toaster.push(.{ .status = .warning, .title = "Already in use", .message = "The other shortcut has those keys.", .duration = 3 });
                return;
            }
            if (slot == .dictate) s.settings.setShortcut(k) else s.settings.setPasteLast(k);
            stopRecording(s);
            s.host.do(.shortcuts_changed);
        },
    }
}

pub fn words(s: *State, c: *ui.Context) void {
    const body = view.page(c, "Words", "Fix what it keeps getting wrong: names, terms, words you never want written.");
    defer body.end();
    if (!s.words_loaded) {
        s.replacements.set(s.settings.replacements);
        s.words_loaded = true;
    }
    {
        const section = ui.div(c).column().wFull().gap(8);
        defer section.end();
        heading(c, "Replacements", "One a line: what is heard, an arrow, what to write. Nothing after the arrow drops the words.");
        if (ui.textArea(c, &s.replacements, .{ .placeholder = "nano ui => nanoui\num =>", .min_lines = 8, .max_lines = 16, .submit_on_return = false, .bare = false }).changed)
            s.settings.setReplacements(s.replacements.text());
    }
}

fn heading(c: *ui.Context, title: []const u8, about: []const u8) void {
    ui.text(c, title, .{ .size = 13, .weight = .semibold });
    ui.text(c, about, .{ .size = 12, .color = c.theme.muted, .wrap = true });
}
