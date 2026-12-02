//! One meeting as a card, while it is recorded and after: a soft tray
//! holding its name and state, a raised sheet with its turns down a rail
//! (who spoke, when, what was said), and a footer of figures beside the
//! one thing to do, Stop while it records, Copy once it is kept.
//!
//! While it records the rail ends in a live mark: a wave that moves with
//! whoever is heard, and a turn just written fades in above it. Kept, the
//! sheet opens with who spoke when across the whole meeting: you above
//! the line, the other side below.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const kit = nanoui.kit;
const view = @import("view.zig");
const State = view.State;
const store_mod = @import("meeting_store.zig");
const Manifest = store_mod.Manifest;
const Turn = store_mod.Turn;
const Speaker = store_mod.Speaker;
const palette = @import("palette.zig");
const Roles = palette.Roles;
const ease = @import("hud.zig").ease;

/// How much of a slice of a meeting each side spoke for, 0 to 1.
pub const Slice = struct { you: f32 = 0, them: f32 = 0 };
/// The slices a meeting is cut into where it has the page to itself.
pub const slices_wide = 104;

/// Cuts `length_ms` into `out.len` equal slices: how much of each was whose.
pub fn slice(turns: []const Turn, length_ms: u64, out: []Slice) void {
    @memset(out, .{});
    if (length_ms == 0 or out.len == 0) return;
    const n: f64 = @floatFromInt(out.len);
    const span = @as(f64, @floatFromInt(length_ms)) / n;
    for (turns) |t| {
        const from: f64 = @floatFromInt(@min(t.start_ms, length_ms));
        const to: f64 = @floatFromInt(@min(@max(t.end_ms, t.start_ms), length_ms));
        var i: usize = @intFromFloat(@min(n - 1, from / span));
        while (i < out.len) : (i += 1) {
            const lo = @as(f64, @floatFromInt(i)) * span;
            if (lo >= to) break;
            const part: f32 = @floatCast((@min(to, lo + span) - @max(from, lo)) / span);
            const side = if (t.speaker == .you) &out[i].you else &out[i].them;
            side.* = @min(1, side.* + @max(0, part));
        }
    }
}

/// How long the meeting ran: what was written down, or its last turn's end
/// when it was cut short before that was.
pub fn length(m: Manifest, turns: []const Turn) u64 {
    var ms = m.duration_ms;
    for (turns) |t| ms = @max(ms, t.end_ms);
    return ms;
}

/// Your share of the talking, in percent; null when nobody spoke.
pub fn share(turns: []const Turn) ?u8 {
    var you: u64 = 0;
    var all: u64 = 0;
    for (turns) |t| {
        const d = t.end_ms -| t.start_ms;
        all += d;
        if (t.speaker == .you) you += d;
    }
    if (all == 0) return null;
    return @intCast((you * 100 + all / 2) / all);
}

pub fn words(turns: []const Turn) usize {
    var n: usize = 0;
    for (turns) |t| {
        var it = std.mem.tokenizeAny(u8, t.text, " \t\r\n");
        while (it.next()) |_| n += 1;
    }
    return n;
}

const wave_bars = 13;
const wave_w: f32 = 2.5;
const wave_gap: f32 = 2;
const wave_tall: f32 = 16;

/// The live mark's wave: a loudness eased (quick to rise, slow to fall)
/// and shaped as the indicator's is, tallest in the middle, each bar
/// breathing at its own pace. Quiet, it is a row of dots, and still.
pub const Wave = struct {
    level: f32 = 0,
    bars: [wave_bars]f32 = @splat(0),

    /// Draws it; true while it moves and wants the next frame.
    fn draw(w: *Wave, c: *ui.Context, heard: f32, color: ui.Color, dt: f32) bool {
        const t: f32 = @floatCast(c.time);
        w.level = ease(w.level, heard, if (heard > w.level) 26 else 7, dt);
        const cv = ui.canvas(c, .{ .width = .{ .px = wave_bars * (wave_w + wave_gap) - wave_gap }, .height = .{ .px = wave_tall } });
        var moving = w.level > 0.01;
        for (&w.bars, 0..) |*bar, i| {
            const x: f32 = @floatFromInt(i);
            const middle = (x - (wave_bars - 1) / 2.0) / ((wave_bars - 1) / 2.0);
            const bell = 0.42 + 0.58 * @exp(-2.2 * middle * middle);
            const breath = 0.72 + 0.28 * @sin(t * (7.0 + x * 0.83) + x * 1.7);
            // Talk sits around the middle of the scale: it is given the room.
            const target = std.math.clamp(w.level * 1.35 * bell * breath, 0, 1);
            bar.* = ease(bar.*, target, 20, dt);
            if (@abs(bar.* - target) > 0.01) moving = true;
            const bar_h = @max(wave_w, wave_tall * bar.*);
            cv.rect(.{ .x = x * (wave_w + wave_gap), .y = (wave_tall - bar_h) / 2, .w = wave_w, .h = bar_h }, color.alpha(0.4 + 0.6 * bar.*), wave_w / 2);
        }
        return moving;
    }
};

/// Who spoke when: a bar a slice, yours rising from the line, theirs
/// hanging under it, as tall as the slice was full of talk. `pitch` is
/// from one bar to the next.
pub fn chart(c: *ui.Context, k: Roles, slices: []const Slice, pitch: f32, tall: f32) void {
    const bar = @max(1.5, pitch - 2);
    const wide = @as(f32, @floatFromInt(slices.len)) * pitch - (pitch - bar);
    const cv = ui.canvas(c, .{ .width = .{ .px = wide }, .height = .{ .px = tall } });
    const mid = tall / 2;
    cv.rect(.{ .x = 0, .y = mid - 0.5, .w = wide, .h = 1 }, k.border, 0);
    const reach = mid - 3;
    for (slices, 0..) |sl, i| {
        const x = @as(f32, @floatFromInt(i)) * pitch;
        if (sl.you > 0.02) {
            const h = @max(bar, reach * sl.you);
            cv.rect(.{ .x = x, .y = mid - 2 - h, .w = bar, .h = h }, k.you, bar / 2);
        }
        if (sl.them > 0.02) {
            const h = @max(bar, reach * sl.them);
            cv.rect(.{ .x = x, .y = mid + 2, .w = bar, .h = h }, k.muted, bar / 2);
        }
    }
}

/// A figure under its name; after the first, a hairline before it.
pub fn stat(c: *ui.Context, label: []const u8, value: []const u8, first: bool) void {
    const th = c.theme;
    ui.key(c, label);
    const box = ui.div(c).row().itemsCenter();
    defer box.end();
    if (!first) {
        const rule = ui.div(c).w(1).h(28).bg(th.border);
        rule.end();
    }
    var col = ui.div(c).column().gap(2).pr(18);
    if (!first) col = col.pl(18);
    defer col.end();
    ui.text(c, label, .{ .size = 11, .color = th.muted });
    ui.text(c, value, .{ .size = 13, .weight = .medium, .mono = true, .tabular = true });
}

/// An ink square with a symbol: what the card is, or the way back.
pub fn tile(c: *ui.Context, icon: []const u8, size: f32, pressable: bool) bool {
    const th = c.theme;
    var box = ui.div(c).row().size(size, size).rounded(size * 0.29).bg(th.accent).center();
    if (pressable) box = box.control().hover(th.accent_hover);
    defer box.end();
    ui.icon(c, icon, .{ .size = size * 0.42, .weight = .semibold, .color = th.accent_text });
    return pressable and box.clicked();
}

const Mark = enum { recording, writing, saved, cut };

/// The meeting's state as a small pill at the card's corner.
fn badge(c: *ui.Context, k: Roles, mark: Mark) void {
    const th = c.theme;
    const wash, const edge, const ink = switch (mark) {
        .recording => .{ k.danger_wash, k.danger_edge, k.danger_text },
        .saved => .{ k.success_wash, k.success_edge, k.success_text },
        .writing, .cut => .{ k.card, k.border, th.muted },
    };
    const pill = ui.div(c).row().h(26).px(11).gap(7).itemsCenter().rounded(13).bg(wash).border(edge);
    defer pill.end();
    switch (mark) {
        .recording => {
            // The dot breathes while it records.
            const t: f32 = @floatCast(c.time);
            const cv = ui.canvas(c, .{ .width = .{ .px = 7 }, .height = .{ .px = 7 } });
            cv.circle(.{ .x = 3.5, .y = 3.5 }, 3.5, k.danger.alpha(if (c.reduced_motion) 1 else 0.7 + 0.3 * @sin(t * 3.5)));
        },
        .saved => ui.icon(c, "checkmark", .{ .size = 10, .weight = .bold, .color = ink }),
        .writing, .cut => {},
    }
    ui.text(c, switch (mark) {
        .recording => "Recording",
        .writing => "Writing…",
        .saved => "Saved",
        .cut => "Cut short",
    }, .{ .size = 12, .weight = .medium, .color = ink });
}

pub fn draw(s: *State, c: *ui.Context, m: Manifest) void {
    const p = &s.meetings;
    const k = palette.roles(c.theme.dark);
    const th = c.theme;
    const live = p.isLive(m.id);
    const recording = live and p.recording;
    const tight = c.size.w < 800;
    const side: f32 = if (tight) 14 else 36;
    const body = ui.div(c).column().sizeFull().px(side).pt(36).pb(20);
    defer body.end();
    const tray = ui.div(c).column().sizeFull().p(8).gap(8).rounded(22).bg(k.tray).border(k.hairline);
    defer tray.end();
    {
        const head = ui.div(c).row().wFull().px(8).pt(6).pb(2).gap(12).itemsCenter();
        defer head.end();
        // Recording, the tile says what this is; kept, it is the way back.
        if (recording) {
            _ = tile(c, "waveform", 38, false);
        } else if (tile(c, "chevron.left", 38, true)) p.screen = .all;
        {
            const names = ui.div(c).column().grow().gap(1);
            defer names.end();
            ui.text(c, m.title, .{ .size = 15, .weight = .semibold, .truncate = .ellipsis });
            ui.text(c, if (recording) heardFrom(p) else if (live) "Stopped: the last of it is being written" else view.ago(c, s.now, m.started), .{ .size = 12, .color = th.muted, .truncate = .ellipsis });
        }
        badge(c, k, if (recording) .recording else if (live) .writing else if (m.state == .done) .saved else .cut);
    }
    {
        const sheet = ui.div(c).column().wFull().grow().rounded(14).bg(k.raised).border(k.hairline).clip();
        defer sheet.end();
        if (!recording and p.turns.len > 0) {
            // What is left for the chart once the page, tray and sheet have their edges.
            spoke(p, c, k, c.size.w - 188 - 8 - 2 * side - 18 - 40, tight);
            ui.divider(c);
        }
        rail(s, c, k, live, recording);
    }
    foot(s, c, m, live, recording, tight);
}

/// Where the two sides are heard from, and whether both are.
fn heardFrom(p: *const @import("view_meetings.zig").Pane) []const u8 {
    if (p.sample) return "A sample call in the Mac's voices: nothing is being recorded";
    if (!p.system_on) return "Only your microphone: the Mac's sound is not recorded";
    if (!p.mic_on) return "Only the Mac's sound: no microphone";
    if (!p.system_heard) return "Your microphone and the Mac's sound (nothing played yet)";
    return "Your microphone and the Mac's sound";
}

/// Who spoke when across the whole meeting, over its length.
fn spoke(p: *@import("view_meetings.zig").Pane, c: *ui.Context, k: Roles, room: f32, tight: bool) void {
    const th = c.theme;
    const pitch = std.math.clamp(@floor(room / slices_wide), 3, 7);
    const box = ui.div(c).column().wFull().px(20).pt(14).pb(12).gap(8);
    defer box.end();
    {
        const head = ui.div(c).row().wFull().itemsCenter();
        defer head.end();
        ui.text(c, "Who spoke when", .{ .size = 12, .weight = .medium });
        ui.spacer(c);
        if (!tight) ui.text(c, "you above the line, them below", .{ .size = 12, .color = th.muted });
    }
    const drawn = ui.div(c).column().gap(6);
    defer drawn.end();
    chart(c, k, &p.spoken, pitch, 64);
    const axis = ui.div(c).row().w(slices_wide * pitch - 2).itemsCenter();
    defer axis.end();
    var buf: [16]u8 = undefined;
    ui.text(c, "0:00", .{ .size = 11, .color = th.muted, .mono = true, .tabular = true });
    ui.spacer(c);
    ui.text(c, c.print("{s}", .{store_mod.clock(&buf, p.length_ms / 2)}), .{ .size = 11, .color = th.muted, .mono = true, .tabular = true });
    ui.spacer(c);
    ui.text(c, c.print("{s}", .{store_mod.clock(&buf, p.length_ms)}), .{ .size = 11, .color = th.muted, .mono = true, .tabular = true });
}

/// The turns, down a rail; recording, the live mark after the last.
fn rail(s: *State, c: *ui.Context, k: Roles, live: bool, recording: bool) void {
    const p = &s.meetings;
    if (p.turns.len == 0 and !recording) {
        const hole = ui.div(c).column().wFull().grow().center().gap(6);
        defer hole.end();
        ui.icon(c, if (live) "ellipsis" else "text.bubble", .{ .size = 24, .color = c.theme.muted });
        ui.text(c, if (live) "Writing the last of it…" else "Nothing was said", .{ .size = 13, .weight = .medium });
        if (!live) ui.text(c, "No words were heard in this meeting.", .{ .size = 12, .color = c.theme.muted });
        return;
    }
    const said = ui.div(c).column().wFull().grow().scrollY().px(20).py(16);
    defer said.end();
    if (p.arrived) {
        // Read at its end, it goes on being read there.
        p.arrived = false;
        if (ui.scrollAtEnd(c, said.id())) ui.scrollToEnd(c, said.id());
    }
    if (p.fresh < 1) {
        p.fresh = if (c.reduced_motion) 1 else @min(1, p.fresh + @min(c.dt, 0.05) / 0.35);
        c.animationFrame();
    }
    // Eased out: quick at first, settling.
    const shown = 1 - (1 - p.fresh) * (1 - p.fresh) * (1 - p.fresh);
    var seen: [2]usize = .{ 0, 0 };
    for (p.turns, 0..) |t, i| {
        ui.keyInt(c, i);
        const who = @backingInt(t.speaker);
        turn(c, k, t, i + 1 == p.turns.len and !recording, if (seen[who] >= p.known[who]) shown else 1);
        seen[who] += 1;
    }
    if (recording) now(p, c, k);
}

/// A turn on the rail: its mark, then who and when over what was said.
/// `shown` under 1 is a turn on its way in.
fn turn(c: *ui.Context, k: Roles, t: Turn, last: bool, shown: f32) void {
    const th = c.theme;
    var line = ui.div(c).row().wFull().gap(12).itemsStretch();
    if (shown < 1) line = line.opacity(shown).offset(0, 8 * (1 - shown));
    defer line.end();
    {
        const gutter = ui.div(c).column().w(15).pt(4).gap(4).itemsCenter();
        defer gutter.end();
        const cv = ui.canvas(c, .{ .width = .{ .px = 9 }, .height = .{ .px = 9 } });
        cv.circle(.{ .x = 4.5, .y = 4.5 }, 4.5, if (t.speaker == .you) k.you else k.muted);
        // The rail runs on to the next mark.
        if (!last) {
            const thread = ui.div(c).w(1.5).grow().rounded(1).bg(k.hairline);
            thread.end();
        }
    }
    const body = ui.div(c).column().grow().gap(2).pb(if (last) 0 else 14);
    defer body.end();
    {
        const head = ui.div(c).row().wFull().itemsCenter();
        defer head.end();
        var buf: [16]u8 = undefined;
        ui.text(c, c.print("{s}", .{t.name(&buf)}), .{ .size = 12, .weight = .medium, .color = if (t.speaker == .you) k.you_text else th.muted });
        ui.spacer(c);
        ui.text(c, c.print("{s}", .{store_mod.clock(&buf, t.start_ms)}), .{ .size = 11, .color = th.muted, .mono = true, .tabular = true });
    }
    ui.text(c, t.text, .{ .size = 13, .wrap = true, .leading = 1.4 });
}

/// The live mark: whoever is heard now, as a wave. A voice wants every
/// frame; quiet, a few a second are what notice one beginning.
fn now(p: *@import("view_meetings.zig").Pane, c: *ui.Context, k: Roles) void {
    const th = c.theme;
    const you: f32 = if (!p.mic_on) 0 else if (p.levels[0]) |l| l.load(.acquire) else 0;
    const them: f32 = if (!p.system_on) 0 else if (p.levels[1]) |l| l.load(.acquire) else 0;
    if (@max(you, them) > 0.04) p.voice = if (you >= them) .you else .them;
    const color = if (p.voice == .you) k.you else k.muted;
    const line = ui.div(c).row().wFull().gap(12).itemsCenter();
    defer line.end();
    {
        const gutter = ui.div(c).row().w(15).justifyCenter();
        defer gutter.end();
        const t: f32 = @floatCast(c.time);
        const cv = ui.canvas(c, .{ .width = .{ .px = 9 }, .height = .{ .px = 9 } });
        cv.circle(.{ .x = 4.5, .y = 4.5 }, 4.5, color.alpha(if (c.reduced_motion) 1 else 0.55 + 0.45 * @sin(t * 4.2)));
    }
    ui.text(c, if (p.wave.level < 0.03) "Listening" else p.voice.label(), .{ .size = 12, .weight = .medium, .color = th.muted });
    if (p.wave.draw(c, @max(you, them), color, @min(c.dt, 0.05))) c.animationFrame() else c.frameIn(1.0 / 15.0);
}

/// The figures, and the one thing to do.
fn foot(s: *State, c: *ui.Context, m: Manifest, live: bool, recording: bool, tight: bool) void {
    const p = &s.meetings;
    const line = ui.div(c).row().wFull().pl(12).py(2).itemsCenter();
    defer line.end();
    var buf: [16]u8 = undefined;
    stat(c, "Time", c.print("{s}", .{store_mod.clock(&buf, if (recording) p.elapsed_ms else p.length_ms)}), true);
    stat(c, "Turns", c.print("{d}", .{p.turns.len}), false);
    if (!tight) {
        if (recording)
            stat(c, "Words", c.print("{d}", .{p.words}), false)
        else
            stat(c, "You spoke", if (p.share) |pc| c.print("{d}%", .{pc}) else "–", false);
    }
    ui.spacer(c);
    if (recording) {
        const hold = ui.div(c).row().w(if (tight) 110 else 150);
        defer hold.end();
        if (kit.button(c, "Stop", .{ .variant = .primary, .pill = true, .icon = "stop.fill", .full_width = true }).clicked) s.host.do(.meeting);
        return;
    }
    const acts = ui.div(c).row().gap(8).itemsCenter();
    defer acts.end();
    if (kit.button(c, "Delete…", .{ .pill = true, .disabled = live }).clicked) p.confirm_delete = true;
    // Copied: the button says so itself for a moment, where the eye already is.
    const since = c.time - p.copied_at;
    const just = since >= 0 and since < 1.6;
    if (just) c.frameIn(@floatCast(1.6 - since));
    const hold = ui.div(c).row().w(if (tight) 84 else 142);
    defer hold.end();
    if (kit.button(c, if (just) "Copied" else if (tight) "Copy" else "Copy transcript", .{ .variant = .primary, .pill = true, .full_width = true, .icon = if (just) "checkmark" else "", .disabled = p.turns.len == 0 }).clicked) {
        copy(s);
        p.copied_at = c.time;
    }
    _ = m;
}

/// The open meeting as lines of text, on the clipboard.
fn copy(s: *State) void {
    const p = &s.meetings;
    var out: std.Io.Writer.Allocating = .init(s.gpa);
    defer out.deinit();
    for (p.turns) |t| store_mod.writeTurn(&out.writer, t) catch return;
    s.host.do(.{ .copy = out.written() });
}

const testing = std.testing;

test "a meeting is cut into slices by who was speaking" {
    const turns = [_]Turn{
        .{ .start_ms = 0, .end_ms = 1000, .speaker = .them, .text = "Hello there." },
        .{ .start_ms = 1500, .end_ms = 3000, .speaker = .you, .text = "Hi." },
    };
    var out: [4]Slice = undefined;
    slice(&turns, 4000, &out);
    // A slice a second: theirs, half of yours, yours, nobody's.
    try testing.expectApproxEqAbs(@as(f32, 1), out[0].them, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0), out[0].you, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.5), out[1].you, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1), out[2].you, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0), out[3].you + out[3].them, 1e-6);
    // You spoke for 1.5 s of 2.5 s; three words were said.
    try testing.expectEqual(@as(?u8, 60), share(&turns));
    try testing.expectEqual(@as(usize, 3), words(&turns));
    try testing.expectEqual(@as(?u8, null), share(&.{}));
    // A meeting with no length written down runs to its last turn.
    try testing.expectEqual(@as(u64, 3000), length(.{ .id = "x", .title = "x", .started = 0, .ended = 0, .duration_ms = 0, .state = .interrupted }, &turns));
    slice(&turns, 0, &out);
    try testing.expectApproxEqAbs(@as(f32, 0), out[0].them, 1e-6);
}
