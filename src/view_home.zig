//! Home: how to dictate, whether everything it needs is in place (and a
//! button for each thing that is not), and the last thing dictated.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const kit = nanoui.kit;
const view = @import("view.zig");
const State = view.State;
const models = @import("models.zig");

pub fn draw(s: *State, c: *ui.Context) void {
    const body = view.page(c, "Dictate anywhere", "");
    defer body.end();
    how(s, c);
    if (!s.ready()) setup(s, c);
    last(s, c);
}

/// The key and what it does, with the take's state beside it.
fn how(s: *State, c: *ui.Context) void {
    const th = c.theme;
    const box = view.card(c);
    defer box.end();
    const line = ui.div(c).row().wFull().p(18).gap(14).itemsCenter();
    defer line.end();
    {
        const dot = ui.div(c).size(40, 40).roundedFull().center().bg(switch (s.phase) {
            .idle => th.surface_hover,
            .recording => th.danger.alpha(0.16),
            .transcribing => th.accent.alpha(0.16),
        });
        defer dot.end();
        ui.icon(c, if (s.phase == .transcribing) "text.cursor" else "mic.fill", .{ .size = 17, .color = switch (s.phase) {
            .idle => th.muted,
            .recording => th.danger,
            .transcribing => th.accent,
        } });
    }
    {
        const words = ui.div(c).column().grow().gap(5);
        defer words.end();
        {
            const keys = ui.div(c).row().gap(6).itemsCenter();
            defer keys.end();
            const tap = s.settings.mode == .tap;
            ui.text(c, if (tap) "Press" else "Hold", .{ .size = 15, .weight = .semibold });
            kit.kbd(c, c.print("{f}", .{if (s.shortcut_fallback) @import("shortcut.zig").Choice.fallback else s.settings.shortcut}));
            ui.text(c, if (tap) "then speak" else "and speak", .{ .size = 15, .weight = .semibold });
        }
        ui.text(c, switch (s.phase) {
            .idle => switch (s.settings.mode) {
                .hold_or_double => "Let go and the words are pasted where your cursor is. Double-tap to talk hands-free.",
                .hold => "Let go and the words are pasted where your cursor is.",
                .tap => "Press it again and the words are pasted where your cursor is.",
            },
            .recording => "Listening…",
            .transcribing => "Writing…",
        }, .{ .size = 12.5, .color = th.muted, .wrap = true });
    }
    const label = if (s.phase == .recording) "Stop" else "Try it";
    if (kit.button(c, label, .{ .variant = if (s.phase == .recording) .danger else .default, .icon = "mic", .disabled = s.phase == .transcribing or !s.hasModel() }).clicked)
        s.host.do(.dictate);
}

/// What is still missing, each with the button that fixes it.
fn setup(s: *State, c: *ui.Context) void {
    const section = ui.div(c).column().wFull().gap(8);
    defer section.end();
    ui.text(c, "Finish setting up", .{ .size = 13, .weight = .semibold, .color = c.theme.muted });
    const box = view.card(c);
    defer box.end();

    {
        const done = s.hasModel() and s.model != .failed;
        const downloading = s.library.phase.load(.acquire) == .running;
        const line = step(c, done, "Speech model", if (s.model == .failed)
            "The model's file could not be loaded. Choose another."
        else if (downloading)
            "Downloading. It is used as soon as it is here."
        else
            c.print("Downloaded once ({d} MB), then nothing leaves this Mac.", .{models.catalog[models.recommended].mb}));
        defer line.end();
        if (!done) {
            if (downloading) {
                kit.spinner(c, .{ .size = 16 });
            } else if (kit.button(c, "Download", .{ .variant = .primary }).clicked) s.host.do(.{ .download = models.recommended });
            if (kit.button(c, "Choose…", .{ .variant = .ghost }).clicked) s.page = .models;
        }
    }
    ui.divider(c);
    {
        const done = s.microphone == .granted;
        const line = step(c, done, "Microphone", if (s.microphone == .denied)
            "Turned off for nanowhisper in System Settings. Switch it on there."
        else
            "Transcribed on this Mac; nothing heard is kept or sent anywhere.");
        defer line.end();
        if (!done and kit.button(c, if (s.microphone == .denied) "Open Settings" else "Allow", .{ .variant = .primary }).clicked)
            s.host.do(.ask_microphone);
    }
    ui.divider(c);
    {
        const line = step(c, s.accessibility, "Paste for you", "Accessibility lets nanowhisper press ⌘V where your cursor is. Without it the words wait on the clipboard.");
        defer line.end();
        if (!s.accessibility and kit.button(c, "Allow", .{ .variant = .primary }).clicked) s.host.do(.ask_accessibility);
    }
}

fn step(c: *ui.Context, done: bool, title: []const u8, about: []const u8) ui.Div {
    const th = c.theme;
    ui.key(c, title);
    const line = ui.div(c).row().wFull().px(16).py(12).gap(12).itemsCenter();
    ui.icon(c, if (done) "checkmark.circle.fill" else "circle", .{ .size = 16, .frame = 18, .color = if (done) th.success else th.muted });
    const words = ui.div(c).column().grow().gap(2);
    defer words.end();
    ui.text(c, title, .{ .size = 13, .weight = .medium });
    ui.text(c, about, .{ .size = 12, .color = th.muted, .wrap = true });
    return line;
}

/// The newest dictation, to copy again.
fn last(s: *State, c: *ui.Context) void {
    const th = c.theme;
    const section = ui.div(c).column().wFull().gap(8);
    defer section.end();
    ui.text(c, "Last dictation", .{ .size = 13, .weight = .semibold, .color = th.muted });
    const e = s.history.last() orelse {
        const box = view.card(c);
        defer box.end();
        const pad = ui.div(c).column().wFull().py(8);
        defer pad.end();
        kit.empty(c, .{ .icon = "waveform", .title = "Nothing yet", .description = "What you dictate shows here, and in History." });
        return;
    };
    const box = view.card(c);
    defer box.end();
    const pad = ui.div(c).column().wFull().p(16).gap(10);
    defer pad.end();
    ui.text(c, e.text, .{ .size = 14, .wrap = true, .leading = 1.35, .max_lines = 8 });
    const foot = ui.div(c).row().wFull().itemsCenter().gap(8);
    defer foot.end();
    ui.text(c, view.ago(c, s.now, e.at), .{ .size = 12, .color = th.muted });
    ui.spacer(c);
    if (kit.button(c, "Copy", .{ .variant = .ghost, .size = .sm, .icon = "doc.on.doc" }).clicked) {
        s.host.do(.{ .copy = e.text });
        s.toaster.push(.{ .status = .success, .title = "Copied", .duration = 1.6 });
    }
}
