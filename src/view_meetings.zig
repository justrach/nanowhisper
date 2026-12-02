//! Meetings: calls recorded and written down. The page is one of four
//! things. Ready: nothing is being recorded, and one button begins. A
//! meeting being recorded, and a meeting kept, are the same card
//! (view_meeting_card.zig): its turns down a rail, You the microphone and
//! Them what the Mac played. And all of them: a card each, its length
//! large beside who spoke when.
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
const palette = @import("palette.zig");
const Roles = palette.Roles;
const card = @import("view_meeting_card.zig");
const Slice = card.Slice;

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

/// What the page shows when nothing is being recorded.
pub const Screen = enum { ready, all, one };

/// The slices a meeting is cut into on its card among the others.
const slices_small = 52;

/// A meeting among the others: how much was said, and by whom, when.
const Summary = struct {
    turns: usize = 0,
    share: ?u8 = null,
    slices: [slices_small]Slice = @splat(.{}),
};

pub const Pane = struct {
    /// Where meetings are kept; null shows none.
    store: ?*store_mod.Store = null,

    // What the app reports of the meeting being recorded.
    recording: bool = false,
    /// Stopped, and its last pieces are still being written.
    finishing: bool = false,
    /// The sample call: being spoken before it can be played, and playing.
    preparing: bool = false,
    sample: bool = false,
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
    /// This Mac can record what it plays (macOS 14.2 and later).
    system_available: bool = true,
    /// Goes up when anything in the meetings folder changed.
    revision: u64 = 0,

    // The view's own: what it read at `loaded`, and the meeting open.
    arena: ?std.heap.ArenaAllocator = null,
    list: []const Manifest = &.{},
    turns: []const Turn = &.{},
    loaded: ?u64 = null,
    screen: Screen = .ready,
    open: Id = .{},
    confirm_delete: bool = false,
    /// Asked for while the frame still showed it: done as the next starts.
    delete: bool = false,
    /// When the transcript was last copied, on the frame's clock.
    copied_at: f64 = -10,
    // Of the open meeting: who spoke when, its length, and its figures.
    spoken: [card.slices_wide]Slice = @splat(.{}),
    length_ms: u64 = 0,
    words: usize = 0,
    share: ?u8 = null,
    /// Of every meeting, for the page of them all; read when that is shown.
    summaries: []const Summary = &.{},
    // The live mark: its wave, and whose voice it last was.
    wave: card.Wave = .{},
    voice: Speaker = .you,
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
        p.screen = .all;
        p.revision += 1;
    }

    /// Opens a meeting.
    pub fn show(p: *Pane, id: []const u8) void {
        p.open = .of(id);
        p.screen = .one;
        p.loaded = null;
    }

    /// Reads the folder again if it changed: the list, and the open
    /// meeting's turns. The one being recorded is the one open.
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
        p.summaries = &.{};
        p.spoken = @splat(.{});
        p.length_ms = 0;
        p.words = 0;
        p.share = null;
        const store = p.store orelse return;
        p.list = store.list(a) catch &.{};
        if (p.recording or p.finishing) {
            p.open = p.live;
            p.screen = .one;
        }
        const m = p.manifest() orelse {
            // Nothing is open, or what was open is gone.
            p.open = .{};
            if (p.screen == .one) p.screen = .all;
            if (p.list.len == 0) p.screen = .ready;
            return;
        };
        if (p.screen != .one) return;
        p.turns = store.turns(a, m.id) catch &.{};
        p.length_ms = card.length(m, p.turns);
        card.slice(p.turns, p.length_ms, &p.spoken);
        p.words = card.words(p.turns);
        p.share = card.share(p.turns);
    }

    /// Reads every meeting's turns for the page of them all, keeping only
    /// what its card shows.
    fn summarize(p: *Pane, gpa: std.mem.Allocator) void {
        const store = p.store orelse return;
        const out = p.arena.?.allocator().alloc(Summary, p.list.len) catch return;
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        for (p.list, out) |m, *o| {
            _ = scratch.reset(.retain_capacity);
            const turns = store.turns(scratch.allocator(), m.id) catch &.{};
            o.* = .{ .turns = turns.len, .share = card.share(turns) };
            card.slice(turns, card.length(m, turns), &o.slices);
        }
        p.summaries = out;
    }

    fn manifest(p: *const Pane) ?Manifest {
        for (p.list) |m| if (std.mem.eql(u8, m.id, p.open.text())) return m;
        return null;
    }

    pub fn isLive(p: *const Pane, id: []const u8) bool {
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
    if (!s.settings.meetings) return off(s, c);
    p.sync(s.gpa);
    if (!p.recording) p.wave = .{};
    switch (p.screen) {
        .ready => ready(s, c),
        .all => all(s, c),
        .one => if (p.manifest()) |m| card.draw(s, c, m) else ready(s, c),
    }
    if (kit.dialog(c, "delete-meeting", &p.confirm_delete, .{ .title = "Delete this meeting?", .description = "Its transcript is deleted from this Mac. This can't be undone.", .ok = "Delete", .ok_variant = .danger })) |d| {
        if (d.end() == .ok) {
            p.delete = true;
            c.changed = true;
        }
    }
}

/// The button that begins a meeting. It waits for a model, and for the
/// last meeting to be written to its end.
fn start(s: *State, c: *ui.Context, size: kit.Size) void {
    const p = &s.meetings;
    if (kit.button(c, "Start recording", .{ .variant = .primary, .size = size, .pill = true, .icon = "record.circle", .full_width = true, .disabled = p.finishing or !s.hasModel(), .loading = p.finishing }).clicked) s.host.do(.meeting);
}

/// A little room between two things in a column.
fn air(c: *ui.Context, h: f32) void {
    const gap = ui.div(c).h(h);
    gap.end();
}

/// Meetings are off until Settings says otherwise: what they are, and the switch.
fn off(s: *State, c: *ui.Context) void {
    const th = c.theme;
    const hole = ui.div(c).column().sizeFull().center().gap(4).px(24);
    defer hole.end();
    ui.icon(c, "person.2", .{ .size = 28, .color = th.muted });
    air(c, 8);
    ui.text(c, "Meetings are off", .{ .size = 22, .weight = .semibold });
    air(c, 2);
    ui.text(c, "Turned on, a call can be recorded from here: your side from", .{ .size = 13, .color = th.muted });
    ui.text(c, "the microphone, the other side from what the Mac plays.", .{ .size = 13, .color = th.muted });
    ui.text(c, "Both are written on this Mac and kept only here.", .{ .size = 13, .color = th.muted });
    air(c, 14);
    if (kit.button(c, "Turn on", .{ .variant = .primary, .pill = true }).clicked) {
        s.settings.setFlag("meetings", true);
        s.host.do(.settings_changed);
    }
}

/// Nothing is being recorded: what a meeting is, the last one, and the
/// button, beside whether each side can be heard.
fn ready(s: *State, c: *ui.Context) void {
    const th = c.theme;
    const k = palette.roles(th.dark);
    const p = &s.meetings;
    const tight = c.size.w < 800;
    const body = ui.div(c).column().sizeFull().px(24).pt(36).pb(22).itemsCenter();
    defer body.end();
    {
        const mid = ui.div(c).column().w(400).grow().center();
        defer mid.end();
        {
            // A voice, at rest.
            const heights = [_]f32{ 8, 18, 34, 22, 12, 6 };
            const cv = ui.canvas(c, .{ .width = .{ .px = 6 * 9 - 4 }, .height = .{ .px = 34 } });
            for (heights, 0..) |h, i| cv.rect(.{ .x = @as(f32, @floatFromInt(i)) * 9, .y = (34 - h) / 2, .w = 5, .h = h }, if (i == 2 or i == 3) th.text else k.border, 2.5);
        }
        air(c, 20);
        ui.text(c, "Ready when your call is", .{ .size = 22, .weight = .semibold });
        air(c, 8);
        if (s.hasModel()) {
            ui.text(c, "Your side is heard from the microphone, the other side", .{ .size = 13, .color = th.muted });
            ui.text(c, "from what the Mac plays. Both are written here, on this Mac.", .{ .size = 13, .color = th.muted });
            air(c, 14);
            // No call to hand: one spoken by the Mac's voices, written as a real one is.
            if (kit.button(c, "Play a sample meeting", .{ .size = .sm, .pill = true, .icon = "play.fill", .loading = p.preparing, .disabled = p.finishing }).clicked) s.host.do(.sample_meeting);
        } else {
            ui.text(c, "Meetings are written with the same model as dictation.", .{ .size = 13, .color = th.muted });
            ui.text(c, "Download it on the Models page first.", .{ .size = 13, .color = th.muted });
        }
        if (p.list.len > 0) {
            air(c, 24);
            const m = p.list[0];
            if (last(s, c, k, m)) p.show(m.id);
            if (p.list.len > 1) {
                air(c, 6);
                if (kit.button(c, c.print("All {d} meetings", .{p.list.len}), .{ .variant = .text, .size = .sm }).clicked) p.screen = .all;
            }
        }
    }
    const dock = ui.div(c).row().p(6).gap(6).itemsCenter().rounded(23).bg(k.tray).border(k.hairline);
    defer dock.end();
    if (!tight) {
        const able = ui.div(c).row().pl(12).pr(10).gap(14).itemsCenter();
        defer able.end();
        hears(c, k, "Microphone", s.microphone != .denied);
        hears(c, k, "The Mac's sound", p.system_available);
    }
    const hold = ui.div(c).row().w(176);
    defer hold.end();
    start(s, c, .md);
}

/// A side of the call, and whether it can be heard at all.
fn hears(c: *ui.Context, k: Roles, name: []const u8, can: bool) void {
    ui.key(c, name);
    const box = ui.div(c).row().gap(7).itemsCenter();
    defer box.end();
    const cv = ui.canvas(c, .{ .width = .{ .px = 7 }, .height = .{ .px = 7 } });
    cv.circle(.{ .x = 3.5, .y = 3.5 }, 3.5, if (can) k.success else k.border);
    ui.text(c, name, .{ .size = 12, .color = c.theme.muted });
}

/// The last meeting, as one line to open it by.
fn last(s: *State, c: *ui.Context, k: Roles, m: Manifest) bool {
    const th = c.theme;
    const line = ui.div(c).row().wFull().px(14).py(12).gap(12).itemsCenter().rounded(16).bg(k.raised).border(k.hairline)
        .shadow(.{ .color = th.shadow.alpha(0.07), .blur = 24, .y = 8 }).hover(th.surface_hover).control();
    defer line.end();
    {
        const mark = ui.div(c).row().size(34, 34).rounded(10).bg(k.tray).center();
        defer mark.end();
        ui.icon(c, "waveform", .{ .size = 15, .color = th.text });
    }
    {
        const names = ui.div(c).column().grow().gap(1);
        defer names.end();
        ui.text(c, m.title, .{ .size = 13, .weight = .medium, .truncate = .ellipsis });
        var buf: [16]u8 = undefined;
        ui.text(c, c.print("Your last meeting · {s} · {s}", .{ view.ago(c, s.now, m.started), store_mod.clock(&buf, m.duration_ms) }), .{ .size = 12, .color = th.muted, .truncate = .ellipsis });
    }
    ui.icon(c, "chevron.right", .{ .size = 12, .weight = .semibold, .color = th.muted });
    return line.clicked();
}

/// Every meeting, the newest first: a card each.
fn all(s: *State, c: *ui.Context) void {
    const th = c.theme;
    const k = palette.roles(th.dark);
    const p = &s.meetings;
    if (p.summaries.len != p.list.len) p.summarize(s.gpa);
    const tight = c.size.w < 800;
    const body = ui.div(c).column().sizeFull().px(24).pt(36).pb(16).gap(12);
    defer body.end();
    {
        const head = ui.div(c).row().wFull().itemsCenter();
        defer head.end();
        ui.text(c, "Meetings", .{ .size = 16, .weight = .semibold });
        ui.spacer(c);
        const hold = ui.div(c).row().w(176);
        defer hold.end();
        start(s, c, .md);
    }
    {
        const cards = ui.div(c).column().wFull().grow().scrollY().gap(10);
        defer cards.end();
        for (p.list, 0..) |m, i| {
            ui.key(c, m.id);
            if (widget(s, c, k, m, if (i < p.summaries.len) p.summaries[i] else .{}, tight)) p.show(m.id);
        }
    }
    ui.text(c, "Above the line: you. Below it: them.", .{ .size = 11, .color = th.muted });
}

/// A meeting among the others: its length large, and who spoke when.
fn widget(s: *State, c: *ui.Context, k: Roles, m: Manifest, sum: Summary, tight: bool) bool {
    const th = c.theme;
    const line = ui.div(c).row().wFull().h(116).px(20).gap(16).itemsCenter().rounded(18).bg(k.card).border(k.border).hover(th.surface_hover).control();
    defer line.end();
    {
        const names = ui.div(c).column().grow().gap(5);
        defer names.end();
        ui.text(c, m.title, .{ .size = 13, .weight = .medium, .truncate = .ellipsis });
        {
            // Minutes, or seconds for one that short.
            const figure = ui.div(c).row().gap(6).itemsCenter();
            defer figure.end();
            const minutes = (m.duration_ms + 30_000) / 60_000;
            ui.text(c, c.print("{d}", .{if (minutes > 0) minutes else m.duration_ms / 1000}), .{ .size = 34, .weight = .medium, .tabular = true, .tracking = -0.5 });
            ui.text(c, if (minutes > 0) "min" else "sec", .{ .size = 13, .color = th.muted });
            const chip = ui.div(c).row().h(20).px(8).itemsCenter().rounded(10).bg(th.text.alpha(0.07));
            defer chip.end();
            ui.text(c, c.print("{d} {s}", .{ sum.turns, if (sum.turns == 1) "turn" else "turns" }), .{ .size = 11, .weight = .medium });
        }
        const when = view.ago(c, s.now, m.started);
        ui.text(c, if (m.state != .done)
            c.print("{s} · cut short", .{when})
        else if (sum.share) |pc|
            c.print("{s} · you spoke {d}% of it", .{ when, pc })
        else
            c.print("{s} · nothing was said", .{when}), .{ .size = 12, .color = th.muted, .truncate = .ellipsis });
    }
    card.chart(c, k, &sum.slices, if (tight) 3 else 5, 72);
    return line.clicked();
}
