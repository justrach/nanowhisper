//! The indicator: a small dark pill at the top (or bottom) of the screen
//! while a take is heard and written. While it listens, a row of bars
//! swells with the voice: one loudness, eased (quick to rise, slow to
//! fall), shaped into a wave that is tallest in the middle and never quite
//! still. While the words are written the bars settle into a ripple that
//! travels along them. Each bar eases to where it is going, so one state
//! flows into the next. A word or two says what went wrong. A take held
//! a long while is offered hands-free (Shift, with the key still down), and
//! a hands-free one says how it ends. Under the pill, the words as far as
//! they have been heard, when the app is transcribing as it goes.
//! It never takes the keys or a click: the app dictated into keeps both.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const audio = @import("audio_mac.zig");
const dictation = @import("dictation.zig");

pub const width = 520;
pub const height = 96;
/// The pill sits this far below the window's top, where it was when the
/// window was only as tall as the pill needed.
const pill_top = 15;
/// As many of the last characters heard as fit under the pill.
const live_chars = 64;

pub const Show = enum { hidden, listening, writing, note };

/// The pill's colors, the same in light and dark: it sits over anything.
const plate = ui.Color.hex(0x111114).alpha(0.94);
const rim = ui.Color.white.alpha(0.11);
const pearl = ui.Color.hex(0xDBD4C4);
const blue = ui.Color.hex(0xB3C7E6);
const coral = ui.Color.hex(0xFF614F);

const bar_count = 19;
const bar_w: f32 = 3;
const bar_gap: f32 = 2.5;
const bar_tall: f32 = 20;

pub const Hud = struct {
    show: Show = .hidden,
    /// What `note` says ("No speech", "Copied").
    note: []const u8 = "",
    /// A note about something that went wrong reads in coral.
    bad: bool = false,
    /// The meter's readings while listening; null draws a resting wave (tests).
    recorder: ?*audio.Recorder = null,
    /// The key's machine: whether the take is held or hands-free.
    machine: ?*const dictation.Machine = null,
    /// Shift can lock a held take (the key is a modifier watched alone).
    gesture: bool = false,
    /// The words of the take so far, to show under the pill. Not owned.
    live: []const u8 = "",

    // What is drawn, eased toward what is wanted, frame by frame.
    /// The voice's loudness, 0 to 1.
    level: f32 = 0,
    bars: [bar_count]f32 = @splat(0),
    /// 0 as the pill appears, 1 once it is there.
    appear: f32 = 0,
    /// Blue while writing, pearl while listening: 0 to 1.
    cool: f32 = 0,
    shown: Show = .hidden,
    /// How long this take has been listened to, in seconds.
    held: f32 = 0,
    /// The words beside the wave: 0 gone, 1 there.
    hint: f32 = 0,
    hint_words: []const u8 = "",

    pub fn view(h: *Hud, c: *ui.Context) void {
        const root = ui.div(c).column().sizeFull().itemsCenter().pt(pill_top).gap(6);
        defer root.end();
        if (h.show == .hidden) {
            // Gone at once: the window is ordered out with it.
            h.appear = 0;
            h.level = 0;
            h.bars = @splat(0);
            h.shown = .hidden;
            h.held = 0;
            h.hint = 0;
            return;
        }
        if (h.shown == .hidden) h.cool = if (h.show == .writing) 1 else 0;
        if (h.show == .listening and h.shown != .listening) h.held = 0;
        h.shown = h.show;
        h.held += c.dt;
        const dt = @min(c.dt, 0.05);
        h.appear = ease(h.appear, 1, 14, dt);
        h.cool = ease(h.cool, if (h.show == .writing) 1 else 0, 9, dt);

        const moving = h.pill(c, dt);
        // The words so far: the last of them, while the take is heard and written.
        if (h.live.len > 0 and (h.show == .listening or h.show == .writing)) {
            const said = ui.div(c).row().h(24).px(12).itemsCenter().roundedFull().bg(plate).border(rim).opacity(h.appear * 0.96);
            defer said.end();
            ui.text(c, c.print("{s}{s}", .{ if (h.live.len > live_chars) "\u{2026}" else "", tail(h.live, live_chars) }), .{ .size = 12, .color = pearl.alpha(if (h.show == .writing) 0.6 else 0.92) });
        }
        // A take is on: the wave runs by itself. A note only eases in.
        if (moving or h.appear < 0.995) c.animationFrame();
    }

    /// The pill itself; true while something in it moves by itself.
    fn pill(h: *Hud, c: *ui.Context, dt: f32) bool {
        const box = ui.div(c).row().h(34).px(16).gap(10).itemsCenter().roundedFull().bg(plate).border(rim)
            .opacity(h.appear).scale(0.92 + 0.08 * h.appear);
        defer box.end();
        return switch (h.show) {
            .hidden => false,
            .listening => blk: {
                dot(c, coral, 0.55 + 0.45 * @sin(@as(f32, @floatCast(c.time)) * 4.2));
                h.wave(c, dt);
                h.hands(c, dt);
                break :blk true;
            },
            .writing => blk: {
                h.wave(c, dt);
                ui.text(c, "Writing", .{ .size = 12.5, .weight = .medium, .color = blue });
                break :blk true;
            },
            .note => blk: {
                ui.text(c, h.note, .{ .size = 12.5, .weight = .medium, .color = if (h.bad) coral else pearl });
                break :blk false;
            },
        };
    }

    /// Beside the wave while listening: the offer to go hands-free once a take
    /// has been held a long while, and how a hands-free take ends.
    fn hands(h: *Hud, c: *ui.Context, dt: f32) void {
        const m = h.machine orelse return;
        const words: []const u8 = if (m.locked)
            "Hands-free \u{00B7} press again to finish"
        else if (h.gesture and m.offers(m.began_ms + @as(i64, @intFromFloat(h.held * 1000))))
            "Tap \u{21E7} to go hands-free"
        else
            "";
        if (words.len != 0) h.hint_words = words;
        h.hint = ease(h.hint, if (words.len != 0) 1 else 0, 10, dt);
        if (h.hint < 0.02) return;
        ui.text(c, h.hint_words, .{ .size = 12, .weight = .medium, .color = pearl.alpha(h.hint) });
    }

    /// The bars: each eased toward its height in the wave of the moment.
    fn wave(h: *Hud, c: *ui.Context, dt: f32) void {
        const t: f32 = @floatCast(c.time);
        if (h.show == .listening) {
            var levels: [audio.meter_len]f32 = @splat(0);
            if (h.recorder) |r| r.levels(&levels);
            const heard = levels[audio.meter_len - 1];
            // Up with the voice at once, down after it gently.
            h.level = ease(h.level, heard, if (heard > h.level) 26 else 7, dt);
        } else h.level = ease(h.level, 0, 10, dt);

        const cv = ui.canvas(c, .{ .width = .{ .px = bar_count * (bar_w + bar_gap) - bar_gap }, .height = .{ .px = bar_tall } });
        const color = ui.Color.mix(pearl, blue, h.cool);
        for (&h.bars, 0..) |*bar, i| {
            const x: f32 = @floatFromInt(i);
            const middle = (x - (bar_count - 1) / 2.0) / ((bar_count - 1) / 2.0);
            const target = if (h.show == .writing)
                // A ripple travelling along the row.
                0.28 + 0.26 * @sin(t * 5.2 - x * 0.62) + 0.08 * @sin(t * 2.1 + x * 0.9)
            else blk: {
                // Tallest in the middle; each bar breathing at its own pace
                // so the wave is alive even on a held note.
                const bell = 0.3 + 0.7 * @exp(-2.6 * middle * middle);
                const breath = 0.72 + 0.28 * @sin(t * (7.0 + x * 0.41) + x * 1.7);
                const idle = 0.06 + 0.035 * @sin(t * 2.4 + x * 0.8);
                break :blk idle + h.level * bell * breath;
            };
            bar.* = ease(bar.*, std.math.clamp(target, 0, 1), 20, dt);
            const bar_h = @max(bar_w, bar_tall * bar.*);
            cv.rect(.{ .x = x * (bar_w + bar_gap), .y = (bar_tall - bar_h) / 2, .w = bar_w, .h = bar_h }, color.alpha(0.55 + 0.45 * bar.*), bar_w / 2);
        }
    }
};

/// The last `most` bytes of `words`, from the start of a word and of a character.
fn tail(words: []const u8, most: usize) []const u8 {
    if (words.len <= most) return words;
    var at = words.len - most;
    // Not inside a UTF-8 character, and on to the next word if one starts soon.
    while (at < words.len and words[at] & 0xC0 == 0x80) at += 1;
    if (std.mem.indexOfScalarPos(u8, words, at, ' ')) |space| {
        if (space - at < 16 and space + 1 < words.len) at = space + 1;
    }
    return words[at..];
}

/// `from` moved toward `to` at `rate` per second, however long the frame.
pub fn ease(from: f32, to: f32, rate: f32, dt: f32) f32 {
    return from + (to - from) * (1 - @exp(-rate * dt));
}

fn dot(c: *ui.Context, color: ui.Color, glow: f32) void {
    const d = ui.div(c).size(7, 7).roundedFull().bg(color.alpha(glow));
    d.end();
}

test "the last words heard, from the start of a word" {
    try std.testing.expectEqualStrings("short", tail("short", 64));
    try std.testing.expectEqualStrings("jumps over the lazy dog", tail("the quick brown fox jumps over the lazy dog", 25));
    // No space near: cut where it is, but never inside a character.
    try std.testing.expectEqualStrings("\u{00e9}\u{00e9}", tail("\u{00e9}\u{00e9}\u{00e9}", 5));
}

test "easing arrives, and a longer frame goes further" {
    try std.testing.expectApproxEqAbs(@as(f32, 0), ease(0, 1, 10, 0), 1e-6);
    try std.testing.expect(ease(0, 1, 10, 0.032) > ease(0, 1, 10, 0.016));
    var v: f32 = 0;
    for (0..120) |_| v = ease(v, 1, 14, 1.0 / 120.0);
    try std.testing.expectApproxEqAbs(@as(f32, 1), v, 1e-4);
}
