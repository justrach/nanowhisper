//! From the speech model's words to the cursor: tidied, the user's
//! replacements made, tidied again by the clean-up model when that is on
//! (and quick enough: after `patience_ms` the words go out as they are),
//! pasted, and kept. Free functions over `Live` (app.zig).
const std = @import("std");
const nanoui = @import("nanoui");
const text = @import("text.zig");
const system = @import("system_mac.zig");
const log = @import("log.zig");
const model_side = @import("app_model.zig");
const cleanup = @import("cleanup.zig");
const Live = @import("app.zig").Live;

/// How long the clean-up model may take over a dictation.
pub const patience_ms = 1500;

/// Words with the clean-up model: what the speech model wrote, and what
/// goes out if the wait is too long.
pub const Waiting = struct { id: u64, tidy: []u8, words: []u8, since_ms: i64 };

/// The speech model's words for the take just written.
pub fn deliver(l: *Live, raw: []const u8) void {
    const tidy = text.tidy(l.gpa, raw) catch return l.hideHud();
    const list = text.parseReplacements(l.gpa, l.settings.replacements) catch &.{};
    defer l.gpa.free(list);
    const words = text.replace(l.gpa, tidy, list) catch {
        l.gpa.free(tidy);
        return l.hideHud();
    };
    if (words.len > 0 and l.settings.cleanup and l.waiting == null and l.cleaner.status.load(.acquire) == .ready) {
        // The words the user gave as replacements are theirs to spell.
        const glossary = cleanup.glossaryOf(l.gpa, l.settings.replacements) catch &.{};
        defer l.gpa.free(glossary);
        l.cleaner.ask(l.take, words, glossary);
        l.waiting = .{ .id = l.take, .tidy = tidy, .words = words, .since_ms = l.nowMs() };
        nanoui.App.after(patience_ms, l, lateC);
        return;
    }
    defer l.gpa.free(tidy);
    defer l.gpa.free(words);
    finish(l, tidy, words);
}

/// From the cleaner's thread: hop to the main one.
pub fn cleanerWoke(ctx: *anyopaque) void {
    _ = nanoui.App.onMain(ctx, cleanedC);
}

fn cleanedC(ctx: ?*anyopaque) callconv(.c) void {
    const l: *Live = @ptrCast(@alignCast(ctx.?));
    while (l.cleaner.take()) |r| {
        defer if (r.text) |x| l.gpa.free(x);
        const w = l.waiting orelse continue;
        if (w.id != r.id) continue;
        l.waiting = null;
        defer l.gpa.free(w.tidy);
        defer l.gpa.free(w.words);
        log.line("take {d} tidied in {d:.2} s: {s}", .{ r.id, r.seconds, if (r.text != null) "used" else "not used" });
        finish(l, w.tidy, r.text orelse w.words);
    }
    l.sync();
}

/// The clean-up model has had its time: the words go out without it.
fn lateC(ctx: ?*anyopaque) callconv(.c) void {
    const l: *Live = @ptrCast(@alignCast(ctx.?));
    const w = l.waiting orelse return;
    if (l.nowMs() - w.since_ms < patience_ms - 50) return; // a later take's wait
    l.waiting = null;
    defer l.gpa.free(w.tidy);
    defer l.gpa.free(w.words);
    l.cleaner.abandon();
    log.line("take {d}: the clean-up model took too long", .{w.id});
    finish(l, w.tidy, w.words);
    l.sync();
}

/// `words` put where the cursor is, and kept; `tidy` is what the speech
/// model wrote, for History when the two differ.
fn finish(l: *Live, tidy: []const u8, words: []u8) void {
    if (words.len == 0) return l.hideHud();
    // The output steps: after the replacements and the clean-up.
    if (l.settings.lowercase) text.lowercase(words);
    const said = if (l.settings.no_final_period) text.withoutFinalPeriod(words) else words;
    if (said.len == 0) return l.hideHud();

    // Right after another dictation, with nothing typed since: it reads on.
    const follows = l.settings.join and l.untouched and l.tap.running() and !l.from_button and l.last_text.len > 0;
    const out = if (follows) text.joined(l.gpa, l.last_text, said) catch return l.hideHud() else l.gpa.dupe(u8, said) catch return l.hideHud();
    defer l.gpa.free(out);
    const pasted = paste(l, out, !l.from_button);
    log.line("paste: pressed {}, joined {}", .{ pasted, follows });
    if (pasted) {
        l.untouched = true;
        l.pasted_ms = l.nowMs();
    }
    if (l.gpa.dupe(u8, said)) |copy| {
        l.gpa.free(l.last_text);
        l.last_text = copy;
    } else |_| {}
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

/// NANOWHISPER_SMOKE_SAY (main.zig): these words, as if the speech model had
/// just written them, with the clean-up model on. Nothing is pasted in a
/// smoke run; the log and the history say what came of them.
pub var smoke_say: []const u8 = "";

pub fn smokeSayC(ctx: ?*anyopaque) callconv(.c) void {
    const l: *Live = @ptrCast(@alignCast(ctx.?));
    std.debug.print("smoke: saying \"{s}\" (clean-up model {s})\n", .{ smoke_say, @tagName(l.cleaner.status.load(.acquire)) });
    l.take += 1;
    l.released_ms = l.nowMs();
    deliver(l, smoke_say);
}

/// ⌥⇧V: the last dictation again.
pub fn pasteLast(l: *Live) void {
    const words = if (l.history.last()) |e| e.text else l.last_text;
    if (words.len == 0) return nanoui.shell.beep();
    if (!paste(l, words, true)) l.note("Copied: ⌘V to paste", false);
}
