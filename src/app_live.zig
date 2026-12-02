//! Words while they are spoken: every so often during a take, the last of
//! what the microphone has heard is transcribed (the model takes a fraction
//! of a second) and its words shown under the indicator. Only shown: what
//! is pasted is the whole take, transcribed once when the key comes up.
//! Free functions over `Live` (app.zig).
const std = @import("std");
const nanoui = @import("nanoui");
const audio = @import("audio_mac.zig");
const text = @import("text.zig");
const Live = @import("app.zig").Live;

/// Set on the number of a transcription that is only for showing.
pub const bit: u64 = 1 << 62;
/// How often, at most; and how much of the take's end is looked at, so that a
/// long take costs no more than a short one.
const every_ms = 600;
const window = audio.sample_rate * 20;
const least = audio.sample_rate * 8 / 10;

/// A take is on: look at it until it ends.
pub fn begin(l: *Live) void {
    clear(l);
    if (l.live_running) return;
    l.live_running = true;
    nanoui.App.after(every_ms, l, tickC);
}

fn tickC(ctx: ?*anyopaque) callconv(.c) void {
    const l: *Live = @ptrCast(@alignCast(ctx.?));
    if (l.machine.phase != .recording) {
        l.live_running = false;
        return;
    }
    // One at a time, and not ahead of a transcription someone is waiting for.
    if (l.settings.live and l.engine.pending.load(.acquire) == 0) {
        if (l.mic.snapshot(window)) |heard| {
            if (heard.len >= least) l.engine.transcribe(bit | l.take, heard) else l.gpa.free(heard);
        } else |_| {}
    }
    nanoui.App.after(every_ms, l, tickC);
}

/// An answer from the engine. True when it was one of these.
pub fn wrote(l: *Live, id: u64, words: []const u8, failed: bool) bool {
    if (id & bit == 0 or id >> 63 != 0) return false;
    if (failed or id != bit | l.take or l.machine.phase != .recording) return true;
    const tidy = text.tidy(l.gpa, words) catch return true;
    if (l.smoke) std.debug.print("smoke: so far: \"{s}\"\n", .{tidy});
    l.gpa.free(l.live_text);
    l.live_text = tidy;
    l.hud.live = tidy;
    if (l.hud_window) |w| w.redraw();
    return true;
}

/// The take is over, or another begins: nothing to show.
pub fn clear(l: *Live) void {
    l.hud.live = "";
    l.gpa.free(l.live_text);
    l.live_text = &.{};
}
