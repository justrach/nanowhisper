//! Meetings: calls recorded and written down, the newest first, and the
//! one chosen beside the list as turns: who spoke (You is the microphone,
//! Them is what the Mac played), when, and what was said. The button at
//! the top starts a recording and stops it; a meeting being recorded grows
//! as its turns are written.
//!
//! While one is recorded the page moves: a small wave beside each side
//! swells with what that side hears (as the indicator's does), the red dot
//! breathes, and a turn just written fades in. Only then; with both sides
//! quiet the page is drawn a few times a second, not at every refresh.
//!
//! The page reads the meetings folder (meeting_store.zig) and keeps what it
//! read until told that something there changed (`Pane.revision`).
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
const ease = @import("hud.zig").ease;

const row_height = 58;

const wave_bars = 11;
const wave_w: f32 = 2.5;
const wave_gap: f32 = 2;
const wave_tall: f32 = 16;

/// A side's wave: its loudness eased (quick to rise, slow to fall) and
/// shaped as the indicator's is, tallest in the middle, each bar breathing
/// at its own pace. A quiet side is a row of dots, and still.
const Wave = struct {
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

/// A meeting's id, held without a string of its own.
pub const Id = struct {
    buf: [40]u8 = undefined,
    len: usize = 0,

    pub fn of(id: []const u8) Id {
        var out: Id = .{};
        out.len = @min(id.len, out.buf.len);
        @memcpy(out.buf[0..out.len], id[0..out.len]);
        return out;
    }

    pub fn text(i: *const Id) []const u8 {
        return i.buf[0..i.len];
    }
};

pub const Pane = struct {
    /// Where meetings are kept; null shows none.
    store: ?*store_mod.Store = null,

    // What the app reports of the meeting being recorded.
    recording: bool = false,
    /// Stopped, and its last pieces are still being written.
    finishing: bool = false,
    live: Id = .{},
    elapsed_ms: u64 = 0,
    /// Each stream: whether it is open, and whether anything has sounded.
    mic_on: bool = false,
    mic_heard: bool = false,
    system_on: bool = false,
    system_heard: bool = false,
    /// How loud each side is now, 0 to 1, as its stream says (You, then
    /// Them); null reads as quiet.
    levels: [2]?*const std.atomic.Value(f32) = .{ null, null },
    /// Goes up when anything in the meetings folder changed.
    revision: u64 = 0,

    // The view's own: what it read at `loaded`, and the meeting open.
    arena: ?std.heap.ArenaAllocator = null,
    list: []const Manifest = &.{},
    turns: []const Turn = &.{},
    loaded: ?u64 = null,
    open: Id = .{},
    confirm_delete: bool = false,
    /// Asked for while the frame still showed it: done as the next starts.
    delete: bool = false,
    waves: [2]Wave = .{ .{}, .{} },
    /// How many of each side's turns were there before the last reading:
    /// the ones after them are new, and `fresh` (0 to 1) of the way in.
    known: [2]usize = .{ 0, 0 },
    fresh: f32 = 1,
    /// Turns were added by the last reading: the transcript reads on.
    arrived: bool = false,

    pub fn deinit(p: *Pane) void {
        if (p.arena) |*a| a.deinit();
    }

    /// Before a frame is built: a deletion asked for in the last one.
    pub fn settle(p: *Pane) void {
        if (!p.delete) return;
        p.delete = false;
        if (p.store) |s| s.remove(p.open.text());
        p.open = .{};
        p.revision += 1;
    }

    /// Opens a meeting beside the list.
    pub fn show(p: *Pane, id: []const u8) void {
        p.open = .of(id);
        p.loaded = null;
    }

    /// Reads the folder again if it changed: the list, and the open
    /// meeting's turns. With none open, the newest is.
    fn sync(p: *Pane, gpa: std.mem.Allocator) void {
        if (p.loaded == p.revision) return;
        // Turns written while their meeting is open come in gently.
        const watched = p.loaded != null;
        const before = counts(p.turns);
        const was = p.open;
        defer {
            const grown = watched and std.mem.eql(u8, was.text(), p.open.text()) and p.turns.len > before[0] + before[1];
            p.known = if (grown) before else counts(p.turns);
            p.fresh = if (grown) 0 else 1;
            p.arrived = grown;
        }
        p.loaded = p.revision;
        if (p.arena) |*a| _ = a.reset(.retain_capacity) else p.arena = .init(gpa);
        const a = p.arena.?.allocator();
        p.list = &.{};
        p.turns = &.{};
        const store = p.store orelse return;
        p.list = store.list(a) catch &.{};
        if (p.manifest() == null) p.open = if (p.list.len > 0) .of(p.list[0].id) else .{};
        if (p.open.len > 0) p.turns = store.turns(a, p.open.text()) catch &.{};
    }

    fn manifest(p: *const Pane) ?Manifest {
        for (p.list) |m| if (std.mem.eql(u8, m.id, p.open.text())) return m;
        return null;
    }

    fn isLive(p: *const Pane, id: []const u8) bool {
        return (p.recording or p.finishing) and std.mem.eql(u8, id, p.live.text());
    }
};

/// How many turns each side has.
fn counts(turns: []const Turn) [2]usize {
    var n: [2]usize = .{ 0, 0 };
    for (turns) |t| n[@backingInt(t.speaker)] += 1;
    return n;
}

pub fn draw(s: *State, c: *ui.Context) void {
    const p = &s.meetings;
    const body = ui.div(c).column().sizeFull().px(32).pt(44).pb(20).gap(14);
    defer body.end();
    {
        const head = ui.div(c).row().wFull().itemsCenter().gap(10);
        defer head.end();
        ui.text(c, "Meetings", .{ .size = 22, .weight = .bold });
        ui.spacer(c);
        if (s.settings.meetings) {
            if (p.recording) {
                if (kit.button(c, "Stop", .{ .variant = .danger, .icon = "stop.fill" }).clicked) s.host.do(.meeting);
            } else if (kit.button(c, "Start recording", .{ .variant = .primary, .icon = "record.circle", .disabled = p.finishing or !s.hasModel(), .loading = p.finishing }).clicked) s.host.do(.meeting);
        }
    }
    if (!s.settings.meetings) return off(s, c);
    p.sync(s.gpa);
    if (!p.recording) p.waves = .{ .{}, .{} };
    if (p.recording) status(p, c) else if (!s.hasModel())
        _ = kit.alert(c, .{ .status = .info, .title = "No speech model yet", .description = "Meetings are written with the same model as dictation. Download it on the Models page." });

    if (p.list.len == 0) {
        const hole = ui.div(c).column().wFull().grow().center();
        defer hole.end();
        blank(c, "person.2", "No meetings yet", "Start recording as a call begins. Your side is heard from the microphone, the other from what the Mac plays; both are written here, on this Mac.");
        return;
    }
    const split = ui.div(c).row().wFull().grow().gap(14);
    defer split.end();
    {
        const th = c.theme;
        // Narrower in a small window: the transcript needs the room more.
        const list = ui.div(c).column().w(if (c.size.w < 800) 176 else 232).hFull().rounded(10).bg(th.surface).border(th.border).clip();
        defer list.end();
        var rows = ui.list(c, .{ .count = p.list.len, .row_height = row_height });
        while (rows.next()) |i| {
            const m = p.list[i];
            ui.key(c, m.id);
            if (meetingRow(s, c, m)) p.show(m.id);
        }
        rows.end();
    }
    if (p.manifest()) |m| transcript(s, c, m);

    if (kit.dialog(c, "delete-meeting", &p.confirm_delete, .{ .title = "Delete this meeting?", .description = "Its transcript is deleted from this Mac. This can't be undone.", .ok = "Delete", .ok_variant = .danger })) |d| {
        if (d.end() == .ok) {
            p.delete = true;
            c.changed = true;
        }
    }
}

/// Meetings are off until Settings says otherwise: what they are, and the switch.
fn off(s: *State, c: *ui.Context) void {
    const hole = ui.div(c).column().wFull().grow().center();
    defer hole.end();
    blank(c, "person.2", "Meetings are off", "Turned on, a call can be recorded from here: your side from the microphone, the other side from what the Mac plays. Both are written on this Mac and kept only here.");
    if (kit.button(c, "Turn on", .{ .variant = .primary }).clicked) {
        s.settings.setFlag("meetings", true);
        s.host.do(.settings_changed);
    }
}

/// Nothing to show, and why: as kit.empty, with words that wrap.
fn blank(c: *ui.Context, icon: []const u8, title: []const u8, words: []const u8) void {
    const th = c.theme;
    const box = ui.div(c).column().maxW(400).px(20).pb(16).gap(6).itemsCenter();
    defer box.end();
    ui.icon(c, icon, .{ .size = 28, .color = th.muted });
    ui.text(c, title, .{ .size = 14, .weight = .semibold });
    ui.text(c, words, .{ .size = 12.5, .color = th.muted, .wrap = true, .leading = 1.3 });
}

/// The recording under way: how long, and whether each side is being heard.
fn status(p: *Pane, c: *ui.Context) void {
    const th = c.theme;
    const box = view.card(c);
    defer box.end();
    const line = ui.div(c).row().wFull().px(16).py(12).gap(8).itemsCenter();
    defer line.end();
    {
        // The dot breathes, and a ring leaves it every couple of seconds.
        const t: f32 = @floatCast(c.time);
        const cv = ui.canvas(c, .{ .width = .{ .px = 18 }, .height = .{ .px = 18 } });
        const out = @mod(t / 1.8, 1);
        if (!c.reduced_motion) cv.circle(.{ .x = 9, .y = 9 }, 5 + 4 * out, th.danger.alpha(0.3 * (1 - out)));
        cv.circle(.{ .x = 9, .y = 9 }, 5, th.danger.alpha(if (c.reduced_motion) 1 else 0.8 + 0.2 * @sin(t * 3.5)));
    }
    var buf: [16]u8 = undefined;
    ui.text(c, c.print("Recording · {s}", .{store_mod.clock(&buf, p.elapsed_ms)}), .{ .size = 13, .weight = .semibold, .tabular = true });
    ui.spacer(c);
    const dt = @min(c.dt, 0.05);
    var moving = false;
    {
        const sides = ui.div(c).column().gap(4);
        defer sides.end();
        if (side(p, c, .you, p.mic_on, if (!p.mic_on) "no microphone" else if (p.mic_heard) "microphone" else "microphone, silent so far", dt)) moving = true;
        if (side(p, c, .them, p.system_on, if (!p.system_on) "the Mac's sound is not recorded" else if (p.system_heard) "the Mac's sound" else "the Mac's sound, silent so far", dt)) moving = true;
    }
    // A voice wants every frame; the dot alone, a few a second (and those
    // are what notice a voice beginning).
    if (moving) c.animationFrame() else c.frameIn(1.0 / 15.0);
}

/// A side of the call: its wave, and what it is heard from. True while
/// the wave moves.
fn side(p: *Pane, c: *ui.Context, who: Speaker, on: bool, what: []const u8, dt: f32) bool {
    const th = c.theme;
    const i = @backingInt(who);
    ui.key(c, who.label());
    const box = ui.div(c).row().gap(8).itemsCenter();
    defer box.end();
    const heard: f32 = if (!on) 0 else if (p.levels[i]) |level| level.load(.acquire) else 0;
    const moving = p.waves[i].draw(c, heard, if (!on) th.muted else if (who == .you) th.accent else th.text, dt);
    ui.text(c, c.print("{s}: {s}", .{ who.label(), what }), .{ .size = 12, .color = th.muted });
    return moving;
}

fn meetingRow(s: *State, c: *ui.Context, m: Manifest) bool {
    const th = c.theme;
    const p = &s.meetings;
    const on = std.mem.eql(u8, m.id, p.open.text());
    var line = ui.div(c).column().wFull().h(row_height).px(14).gap(3).justifyCenter();
    line = if (on) line.bg(th.accent.alpha(0.12)) else line.hover(th.surface_hover);
    defer line.end();
    ui.text(c, m.title, .{ .size = 13, .truncate = .ellipsis });
    ui.text(c, about(s, c, m), .{ .size = 11.5, .color = if (p.isLive(m.id) and p.recording) th.danger else th.muted });
    return line.clicked();
}

/// "Recording", "Writing…", or when it was and how long it ran.
fn about(s: *State, c: *ui.Context, m: Manifest) []const u8 {
    const p = &s.meetings;
    if (p.isLive(m.id)) return if (p.recording) "Recording" else "Writing the last of it…";
    var buf: [16]u8 = undefined;
    const length = store_mod.clock(&buf, m.duration_ms);
    return switch (m.state) {
        .done => c.print("{s} · {s}", .{ view.ago(c, s.now, m.started), length }),
        // Marked so by a launch after the app ended mid-meeting.
        .recording, .finishing, .interrupted => c.print("{s} · {s} · cut short", .{ view.ago(c, s.now, m.started), length }),
    };
}

fn transcript(s: *State, c: *ui.Context, m: Manifest) void {
    const th = c.theme;
    const p = &s.meetings;
    const pane = ui.div(c).column().grow().hFull().rounded(10).bg(th.surface).border(th.border).clip();
    defer pane.end();
    {
        // The title beside its buttons; under them, a line to itself, the rest.
        const head = ui.div(c).column().wFull().px(16).pt(10).pb(12).gap(2);
        defer head.end();
        {
            const top = ui.div(c).row().wFull().gap(4).itemsCenter();
            defer top.end();
            {
                const name = ui.div(c).row().grow();
                defer name.end();
                ui.text(c, m.title, .{ .size = 14, .weight = .semibold, .truncate = .ellipsis });
            }
            if (kit.button(c, "Copy", .{ .variant = .ghost, .size = .sm, .icon = "doc.on.doc", .disabled = p.turns.len == 0 }).clicked) copy(s);
            if (kit.button(c, "Delete…", .{ .variant = .ghost, .size = .sm, .icon = "trash", .disabled = p.isLive(m.id) }).clicked) p.confirm_delete = true;
        }
        ui.text(c, c.print("{s} · {d} {s}", .{ about(s, c, m), p.turns.len, if (p.turns.len == 1) "turn" else "turns" }), .{ .size = 11.5, .color = th.muted, .truncate = .ellipsis });
    }
    ui.divider(c);
    if (p.turns.len == 0) {
        const hole = ui.div(c).column().wFull().grow().center();
        defer hole.end();
        if (p.isLive(m.id))
            blank(c, "waveform", "Listening", "Each turn is written a moment after it is spoken.")
        else
            blank(c, "text.bubble", "Nothing was said", "No words were heard in this meeting.");
        return;
    }
    const said = ui.div(c).column().wFull().grow().scrollY().px(16).py(12).gap(12);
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
        turn(c, t, if (seen[who] >= p.known[who]) shown else 1);
        seen[who] += 1;
    }
}

/// When, who, and what: the time at the left, the words under their
/// speaker. `shown` under 1 is a turn on its way in.
fn turn(c: *ui.Context, t: Turn, shown: f32) void {
    const th = c.theme;
    var line = ui.div(c).row().wFull().gap(10).itemsStart();
    if (shown < 1) line = line.opacity(shown).offset(0, 8 * (1 - shown));
    defer line.end();
    var buf: [16]u8 = undefined;
    {
        const at = ui.div(c).row().w(44).pt(1);
        defer at.end();
        ui.text(c, c.print("{s}", .{store_mod.clock(&buf, t.start_ms)}), .{ .size = 11.5, .color = th.muted, .tabular = true });
    }
    const words = ui.div(c).column().grow().gap(2);
    defer words.end();
    ui.text(c, t.speaker.label(), .{ .size = 11.5, .weight = .semibold, .color = if (t.speaker == .you) th.accent else th.muted });
    ui.text(c, t.text, .{ .size = 13, .wrap = true, .leading = 1.35 });
}

/// The open meeting as lines of text, on the clipboard.
fn copy(s: *State) void {
    const p = &s.meetings;
    var out: std.Io.Writer.Allocating = .init(s.gpa);
    defer out.deinit();
    for (p.turns) |t| store_mod.writeTurn(&out.writer, t) catch return;
    s.host.do(.{ .copy = out.written() });
    s.toaster.push(.{ .status = .success, .title = "Copied", .duration = 1.6 });
}
