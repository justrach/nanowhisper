//! The window, driven by ui.Tester: rendered offscreen, clicked by its
//! text. Settings live in memory, history in memory, the models folder in
//! a temporary directory, and what the view asks of the app is recorded
//! instead of done: nothing of the user's is read or changed.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const view = @import("view.zig");
const settings_page = @import("view_settings.zig");
const shortcut = @import("shortcut.zig");
const models = @import("models.zig");
const Settings = @import("settings.zig").Settings;
const History = @import("history.zig").History;
const meetings = @import("meeting_store.zig");
const testing = std.testing;

/// What the view asked for, in order.
const Probe = struct {
    asked: std.ArrayList(std.meta.Tag(view.Action)) = .empty,
    copied: [256]u8 = undefined,
    copied_len: usize = 0,
    download: ?usize = null,

    fn host(p: *Probe) view.Host {
        return .{ .ctx = p, .func = do };
    }

    fn do(ctx: ?*anyopaque, action: view.Action) void {
        const p: *Probe = @ptrCast(@alignCast(ctx.?));
        p.asked.append(testing.allocator, action) catch {};
        switch (action) {
            .copy => |words| {
                @memcpy(p.copied[0..words.len], words);
                p.copied_len = words.len;
            },
            .download => |i| p.download = i,
            else => {},
        }
    }

    fn last(p: *const Probe) ?std.meta.Tag(view.Action) {
        return if (p.asked.items.len > 0) p.asked.items[p.asked.items.len - 1] else null;
    }
};

/// A window's worth of state with nothing behind it.
const Fixture = struct {
    mem: nanoui.kv.Memory,
    tmp: std.testing.TmpDir,
    dir: [:0]u8,
    settings: Settings,
    history: History,
    library: models.Library,
    meetings: meetings.Store,
    state: view.State,
    probe: Probe = .{},
    t: ui.Tester = undefined,

    fn init(f: *Fixture) !void {
        const gpa = testing.allocator;
        f.mem = .{ .gpa = gpa };
        f.tmp = testing.tmpDir(.{});
        f.dir = try f.tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
        f.settings = Settings.load(gpa, f.mem.store());
        f.history = History.open(gpa, testing.io, null, 1000, null);
        f.library = try models.Library.init(gpa, testing.io, f.dir);
        f.probe = .{};
        f.state = view.State.init(gpa, &f.settings, &f.history, &f.library);
        f.state.host = f.probe.host();
        f.state.now = 1000;
        f.meetings = try meetings.Store.init(gpa, testing.io, f.dir);
        f.state.meetings.store = &f.meetings;
        try f.t.init(gpa, .init(&f.state, view.State.view), .{ .width = 880, .height = 620 });
        f.t.settle(1);
    }

    fn deinit(f: *Fixture) void {
        const gpa = testing.allocator;
        f.t.deinit();
        f.state.deinit();
        f.meetings.deinit();
        f.library.deinit();
        f.history.deinit();
        f.settings.deinit();
        f.probe.asked.deinit(gpa);
        gpa.free(f.dir);
        f.tmp.cleanup();
        f.mem.deinit();
    }

    /// A checkpoint folder that passes for the catalog's model.
    fn installModel(f: *Fixture) !void {
        const gpa = testing.allocator;
        const folder = try f.library.path(gpa, models.catalog[0].id);
        defer gpa.free(folder);
        try std.Io.Dir.cwd().createDirPath(testing.io, folder);
        const weights = try std.fs.path.join(gpa, &.{ folder, "model.safetensors" });
        defer gpa.free(weights);
        const config = try std.fs.path.join(gpa, &.{ folder, "config.json" });
        defer gpa.free(config);
        const big = try gpa.alloc(u8, (1 << 20) + 1);
        defer gpa.free(big);
        @memset(big, 0);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = weights, .data = big });
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = config, .data = "{}" });
        f.settings.setModel(models.catalog[0].id);
        f.state.model = .ready;
    }
};

test "a first launch says what is missing, and each button asks the app for it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expect(f.t.hasText("Dictate anywhere"));
    try testing.expect(f.t.hasText("Finish setting up"));
    try testing.expect(f.t.hasText("Nothing yet"));
    // The keys as the Mac writes them.
    try testing.expect(f.t.hasText("Hold"));

    try f.t.clickText("Download");
    f.t.settle(1);
    try testing.expectEqual(@as(?usize, models.recommended), f.probe.download);

    // With everything in place the checklist is gone.
    try f.installModel();
    f.state.microphone = .granted;
    f.state.accessibility = true;
    f.t.frame();
    f.t.settle(1);
    try testing.expect(f.state.ready());
    try testing.expect(!f.t.hasText("Finish setting up"));
    try f.t.clickText("Try it");
    try testing.expectEqual(@as(?std.meta.Tag(view.Action), .dictate), f.probe.last());

    // Nothing moves on its own: an idle window draws no frames.
    f.t.settle(2);
    try testing.expect(!f.t.ctx.animating);
    try testing.expect(f.t.ctx.frame_in == null);
}

test "history: searched as typed, an entry opens beside the list, copy and delete" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.history.add(.{ .text = "Email Sam about the Zig talk", .seconds = 3.2, .ms = 140, .model = "Parakeet Unified English" }, 400, null);
    f.history.add(.{ .text = "Buy oat milk" }, 940, null);
    try f.t.clickText("History");
    f.t.settle(1);
    try testing.expect(f.t.hasText("Buy oat milk"));
    try testing.expect(f.t.hasText("10 min ago"));

    f.state.search.set("zig");
    f.t.frame();
    f.t.settle(1);
    try testing.expect(f.t.hasText("Email Sam about the Zig talk"));
    try testing.expect(!f.t.hasText("Buy oat milk"));

    try f.t.clickText("Email Sam about the Zig talk");
    f.t.settle(1);
    try testing.expect(f.t.hasText("Speech model"));
    try testing.expect(f.t.hasText("3.2 s"));
    try f.t.clickText("Copy");
    f.t.settle(1);
    try testing.expectEqualStrings("Email Sam about the Zig talk", f.probe.copied[0..f.probe.copied_len]);

    try f.t.clickText("Delete");
    f.t.settle(1);
    try testing.expectEqual(@as(usize, 1), f.history.entries.items.len);
    try testing.expect(f.t.hasText("Nothing matches"));
}

test "settings: a recorded key becomes the shortcut; a bare letter is refused" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.t.clickText("Settings");
    f.t.settle(1);
    try testing.expect(f.t.hasText("Dictation shortcut"));

    try f.t.clickText("Record");
    f.t.settle(1);
    try testing.expect(f.t.hasText("Press the keys…"));
    try testing.expectEqual(@as(?std.meta.Tag(view.Action), .record), f.probe.last());

    settings_page.took(&f.state, shortcut.recorded(0, 0, 'a'));
    f.t.frame();
    f.t.settle(1);
    try testing.expect(f.state.refused);
    try testing.expect(f.state.recording != null);

    // Option-X.
    settings_page.took(&f.state, shortcut.recorded(7, 1 << 19, 'x'));
    f.t.frame();
    f.t.settle(1);
    try testing.expect(f.state.recording == null);
    try testing.expect(f.settings.shortcut.eql(.{ .code = 7, .mods = @import("hotkey_mac.zig").option }));
    try testing.expectEqual(@as(?std.meta.Tag(view.Action), .shortcuts_changed), f.probe.last());

    // Option alone is one click back.
    try f.t.clickText("Use ⌥ alone");
    f.t.settle(1);
    try testing.expect(f.settings.shortcut.alone());

    try f.t.clickText("Lowercase");
    try testing.expect(!f.settings.lowercase);
}

test "every page draws at the window's smallest size, and settles" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.t.resize(700, 480);
    for ([_][]const u8{ "History", "Meetings", "Words", "Models", "Settings", "Home" }) |page| {
        try f.t.clickText(page);
        f.t.settle(2);
        try testing.expect(f.t.ctx.nodes.items.len > 8);
        try testing.expect(!f.t.ctx.animating);
    }
    try testing.expect(f.t.hasText("Parakeet Unified English") == false);
    try f.t.clickText("Models");
    f.t.settle(1);
    try testing.expect(f.t.hasText("Parakeet Unified English"));
    try testing.expect(f.t.hasText("Recommended"));
}

test "meetings: off until switched on, then ready, with a button that asks the app to record" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.t.clickText("Meetings");
    f.t.settle(1);
    try testing.expect(f.t.hasText("Meetings are off"));
    try testing.expect(!f.t.hasText("Start recording"));

    try f.t.clickText("Turn on");
    f.t.settle(1);
    try testing.expect(f.settings.meetings);
    try testing.expectEqual(@as(?std.meta.Tag(view.Action), .settings_changed), f.probe.last());
    try testing.expect(f.t.hasText("Ready when your call is"));
    // Without a model there is nothing to write a meeting with: the button waits.
    try testing.expect(f.t.hasText("Download it on the Models page first."));
    try f.t.clickText("Start recording");
    try testing.expectEqual(@as(?std.meta.Tag(view.Action), .settings_changed), f.probe.last());

    try f.installModel();
    f.t.frame();
    f.t.settle(1);
    try testing.expect(!f.t.hasText("Download it on the Models page first."));
    // Beside the button, the two sides it will hear.
    try testing.expect(f.t.hasText("Microphone") and f.t.hasText("The Mac's sound"));
    try f.t.clickText("Start recording");
    try testing.expectEqual(@as(?std.meta.Tag(view.Action), .meeting), f.probe.last());
    // With no call to hand, a sample one can be played.
    try f.t.clickText("Play a sample meeting");
    try testing.expectEqual(@as(?std.meta.Tag(view.Action), .sample_meeting), f.probe.last());

    // The same switch is in Settings, and turns it off again.
    try f.t.clickText("Settings");
    f.t.settle(1);
    try testing.expect(f.t.hasText("Record a call from the Meetings page: your side from the microphone, the other side from what the Mac plays, both written on this Mac. Off, nothing of the kind is ever heard."));
    // Telling their voices apart is offered with it, and wants its model first.
    try testing.expect(f.t.hasText("Tell their voices apart") and f.t.hasText("The people on the other side are written as Speaker 1, Speaker 2 and so on. It needs its model first (27 MB, on the Models page)."));
    f.settings.setFlag("meetings", false);
    try f.t.clickText("Meetings");
    f.t.settle(1);
    try testing.expect(f.t.hasText("Meetings are off"));
    try testing.expect(!f.t.ctx.animating);
}

test "meetings: the last one from ready, all of them as cards, one as its turns, copy and delete" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    f.settings.setFlag("meetings", true);
    const old = try f.meetings.create(a, 400, "Planning");
    try f.meetings.append(old.id, .{ .start_ms = 0, .end_ms = 900, .speaker = .you, .text = "Budget first." });
    var done = old;
    done.state = .done;
    done.duration_ms = 61_000;
    try f.meetings.save(done);
    var new = try f.meetings.create(a, 980, "Standup");
    try f.meetings.append(new.id, .{ .start_ms = 4000, .end_ms = 6000, .speaker = .you, .text = "Nothing blocking." });
    try f.meetings.append(new.id, .{ .start_ms = 500, .end_ms = 3500, .speaker = .them, .text = "Anything in the way?", .voice = 2 });
    new.state = .done;
    new.duration_ms = 247_000;
    try f.meetings.save(new);

    // Ready: the newest is offered, and the way to the rest.
    try f.t.clickText("Meetings");
    f.t.settle(1);
    try testing.expect(f.t.hasText("Ready when your call is"));
    try testing.expect(f.t.hasText("Your last meeting · just now · 4:07"));
    try f.t.clickText("All 2 meetings");
    f.t.settle(1);
    // A card each: its turns, and how much of the talking was yours.
    try testing.expect(f.t.hasText("Standup") and f.t.hasText("Planning"));
    try testing.expect(f.t.hasText("2 turns") and f.t.hasText("1 turn"));
    try testing.expect(f.t.hasText("just now · you spoke 40% of it"));
    try testing.expect(f.t.hasText("10 min ago · you spoke 100% of it"));
    try testing.expect(f.t.findText("Standup").?.y < f.t.findText("Planning").?.y);

    // One of them: kept, its turns in order, its figures under them.
    try f.t.clickText("Standup");
    f.t.settle(1);
    try testing.expect(f.t.hasText("Saved"));
    try testing.expect(f.t.hasText("Who spoke when"));
    // Their voices were told apart in this one: the turn is under its speaker.
    try testing.expect(f.t.hasText("Speaker 2") and f.t.hasText("You"));
    try testing.expect(f.t.hasText("0:00") and f.t.hasText("0:04") and f.t.hasText("4:07"));
    try testing.expect(f.t.hasText("40%"));
    try testing.expect(f.t.findText("Anything in the way?").?.y < f.t.findText("Nothing blocking.").?.y);
    try f.t.clickText("Copy transcript");
    f.t.settle(1);
    try testing.expectEqualStrings("[0:00] Speaker 2: Anything in the way?\n[0:04] You: Nothing blocking.\n", f.probe.copied[0..f.probe.copied_len]);
    // The button says so itself, for a moment.
    try testing.expect(f.t.hasText("Copied") and !f.t.hasText("Copy transcript"));
    f.t.advance(2);
    try testing.expect(f.t.hasText("Copy transcript"));

    // The tile beside its name leads back to them all.
    const name = f.t.findText("Standup").?;
    f.t.click(name.x - 31, name.y + 12);
    f.t.settle(1);
    try testing.expect(f.t.hasText("Above the line: you. Below it: them."));
    try f.t.clickText("Planning");
    f.t.settle(1);
    try testing.expect(f.t.hasText("Budget first."));
    try testing.expect(f.t.hasText("100%"));
    try testing.expect(!f.t.hasText("Nothing blocking."));

    try f.t.clickText("Delete…");
    f.t.settle(1);
    try testing.expect(f.t.hasText("Delete this meeting?"));
    try f.t.clickText("Delete");
    f.t.settle(1);
    try testing.expectEqual(@as(usize, 1), (try f.meetings.list(a)).len);
    // Back among what is left.
    try testing.expect(!f.t.hasText("Planning"));
    try testing.expect(f.t.hasText("Standup") and f.t.hasText("2 turns"));
}

test "meetings: one being recorded is a card with its time, a live mark, and its turns as they come" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try f.installModel();
    f.settings.setFlag("meetings", true);
    const m = try f.meetings.create(arena.allocator(), 1000, "Call");
    const p = &f.state.meetings;
    p.recording = true;
    p.live = .of(m.id);
    p.elapsed_ms = 247_300;
    p.mic_on = true;
    p.mic_heard = true;
    p.system_on = true;
    p.revision += 1;
    try f.t.clickText("Meetings");
    f.t.settle(1);
    try testing.expect(f.t.hasText("Call") and f.t.hasText("Recording"));
    try testing.expect(f.t.hasText("4:07"));
    try testing.expect(f.t.hasText("Your microphone and the Mac's sound (nothing played yet)"));
    try testing.expect(f.t.hasText("Listening"));
    try testing.expect(!f.t.hasText("Start recording"));
    // Nobody speaking: only the marks breathe, at a few frames a second.
    try testing.expect(!f.t.ctx.animating);
    try testing.expect(f.t.ctx.frame_in.? > 0.03);

    // A voice: the live mark is yours, and its wave rises frame by frame.
    var voice: std.atomic.Value(f32) = .init(0.9);
    p.levels[0] = &voice;
    f.t.advance(0.3);
    try testing.expect(f.t.ctx.animating);
    try testing.expect(p.wave.level > 0.8 and p.wave.bars[6] > 0.3);
    try testing.expect(p.voice == .you and !f.t.hasText("Listening"));
    // The other side, louder: the mark is theirs.
    var other: std.atomic.Value(f32) = .init(1);
    p.levels[1] = &other;
    f.t.frame();
    try testing.expect(p.voice == .them);
    // Both stop: the wave falls back to its dots, and frames are few again.
    voice.store(0, .release);
    other.store(0, .release);
    f.t.settle(3);
    try testing.expect(!f.t.ctx.animating);
    try testing.expect(p.wave.bars[6] < 0.02 and f.t.hasText("Listening"));

    // A turn is written: the app says the folder changed, and it fades in.
    try f.meetings.append(m.id, .{ .start_ms = 244_000, .end_ms = 246_000, .speaker = .them, .text = "Can you hear me?" });
    p.system_heard = true;
    p.revision += 1;
    f.t.frame();
    try testing.expect(p.fresh > 0 and p.fresh < 1);
    f.t.settle(1);
    try testing.expectEqual(@as(f32, 1), p.fresh);
    try testing.expect(f.t.hasText("Can you hear me?"));
    try testing.expect(f.t.hasText("4:04"));
    try testing.expect(f.t.hasText("Your microphone and the Mac's sound"));
    try testing.expectEqual(@as(usize, 4), p.words);
    // A sample call says that it is one.
    p.sample = true;
    f.t.frame();
    try testing.expect(f.t.hasText("A sample call in the Mac's voices: nothing is being recorded"));
    p.sample = false;
    // The next, from the other side and earlier: it alone is new.
    try f.meetings.append(m.id, .{ .start_ms = 240_000, .end_ms = 243_000, .speaker = .you, .text = "Hello?" });
    p.revision += 1;
    f.t.frame();
    try testing.expectEqual([2]usize{ 0, 1 }, p.known);
    try testing.expect(p.fresh < 1);
    // Asked to keep still, the Mac gets a turn that is simply there.
    f.t.settle(1);
    f.t.ctx.reduced_motion = true;
    try f.meetings.append(m.id, .{ .start_ms = 246_500, .end_ms = 247_000, .speaker = .you, .text = "Loud and clear." });
    p.revision += 1;
    f.t.frame();
    try testing.expectEqual(@as(f32, 1), p.fresh);
    f.t.ctx.reduced_motion = false;

    try f.t.clickText("Stop");
    try testing.expectEqual(@as(?std.meta.Tag(view.Action), .meeting), f.probe.last());
    // Stopped, and the last of it being written: the same card, waiting.
    p.recording = false;
    p.finishing = true;
    f.t.frame();
    f.t.settle(1);
    try testing.expect(f.t.hasText("Writing…"));
    try testing.expect(f.t.hasText("Stopped: the last of it is being written"));
    // Nothing draws on while it finishes: frames come from the app.
    try testing.expect(f.t.ctx.frame_in == null);

    // Written to its end: it is kept, and stays open.
    p.finishing = false;
    var kept = m;
    kept.state = .done;
    kept.duration_ms = 250_000;
    try f.meetings.save(kept);
    p.revision += 1;
    f.t.frame();
    f.t.settle(1);
    try testing.expect(f.t.hasText("Saved") and f.t.hasText("Copy transcript"));
    try testing.expect(f.t.hasText("Who spoke when"));
}

test "the indicator: a wave while a take is on, still once it only says something" {
    const hud = @import("hud.zig");
    var h: hud.Hud = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&h, hud.Hud.view), .{ .width = hud.width, .height = hud.height, .dark = true });
    defer t.deinit();
    // Hidden, it draws nothing and asks for no frames.
    t.settle(1);
    try testing.expect(!t.ctx.animating);

    // Listening: the wave runs, and the pill eases in.
    h.show = .listening;
    t.frame();
    try testing.expect(t.ctx.animating);
    try testing.expect(h.appear > 0 and h.appear < 1);
    t.advance(0.5);
    try testing.expect(h.appear > 0.99);
    // Without a voice the bars rest low, but not flat.
    try testing.expect(h.bars[9] > 0.01 and h.bars[9] < 0.3);

    // Held a long while, the take is offered hands-free; hands-free, it says how it ends.
    const dictation = @import("dictation.zig");
    var m: dictation.Machine = .{};
    _ = m.key(true, 0);
    h.machine = &m;
    h.gesture = true;
    t.frame();
    try testing.expect(!t.hasText("Tap \u{21E7} to go hands-free"));
    t.advance(10);
    try testing.expect(t.hasText("Tap \u{21E7} to go hands-free"));
    try testing.expect(m.lock());
    t.advance(0.5);
    try testing.expect(t.hasText("Hands-free \u{00B7} press again to finish"));
    // The words so far show under the pill: the last of them.
    h.live = "the first words of a long thought that goes on and on until it no longer fits under the pill at all";
    t.frame();
    try testing.expect(t.hasText("\u{2026}goes on and on until it no longer fits under the pill at all"));
    h.live = "";
    t.frame();
    try testing.expect(!t.hasText("\u{2026}goes on and on until it no longer fits under the pill at all"));
    // A key that is not a modifier alone has no Shift to tap: no offer.
    m = .{};
    _ = m.key(true, 0);
    h.gesture = false;
    h.show = .hidden;
    t.frame();
    h.show = .listening;
    t.advance(11);
    try testing.expect(!t.hasText("Tap \u{21E7} to go hands-free"));

    // Writing: a ripple, in the cooler color.
    h.show = .writing;
    t.advance(0.6);
    try testing.expect(t.hasText("Writing"));
    try testing.expect(t.ctx.animating);
    try testing.expect(h.cool > 0.95);

    // A note is still once it has arrived: nothing draws on.
    h.show = .note;
    h.note = "Copied: ⌘V to paste";
    t.frame();
    t.settle(2);
    try testing.expect(t.hasText("Copied: ⌘V to paste"));
    try testing.expect(!t.ctx.animating);

    // Hidden again, it forgets where it was.
    h.show = .hidden;
    t.frame();
    try testing.expectEqual(@as(f32, 0), h.appear);
}

test "the window by keyboard: pages, the search, Escape backing out and then putting the window away" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    for ([_][]const u8{ "Ship the zig build on Friday.", "Tell the team about nanoui.", "A third thought, about zig." }) |words| {
        f.history.add(.{ .text = words, .raw = "", .seconds = 2, .ms = 80, .model = "Parakeet" }, 1000, null);
    }
    f.t.frame();
    // The pages, in the sidebar's order; Settings by its own key too.
    try testing.expect(f.t.shortcut(.{ .key = '2', .cmd = true }));
    try testing.expectEqual(view.Page.history, f.state.page);
    try testing.expect(f.t.shortcut(.{ .key = '6', .cmd = true }));
    try testing.expectEqual(view.Page.settings, f.state.page);
    try testing.expect(f.t.shortcut(.{ .key = '1', .cmd = true }));
    try testing.expect(f.t.shortcut(.{ .key = ',', .cmd = true }));
    try testing.expectEqual(view.Page.settings, f.state.page);

    // ⌘F: History, to type a search in. Arrows go through what it shows.
    try testing.expect(f.t.shortcut(.{ .key = 'f', .cmd = true }));
    try testing.expectEqual(view.Page.history, f.state.page);
    f.t.frame();
    try testing.expect(f.state.matches.items.len >= 2);
    const entries = f.state.history.entries.items;
    try testing.expect(f.t.shortcut(.{ .key = ui.Shortcut.down }));
    try testing.expectEqual(@as(?u64, entries[f.state.matches.items[0]].id), f.state.selected);
    try testing.expect(f.t.shortcut(.{ .key = ui.Shortcut.down }));
    try testing.expectEqual(@as(?u64, entries[f.state.matches.items[1]].id), f.state.selected);
    try testing.expect(f.t.shortcut(.{ .key = ui.Shortcut.up }));
    try testing.expectEqual(@as(?u64, entries[f.state.matches.items[0]].id), f.state.selected);

    // Escape: the detail closes, then the search empties, then the window goes.
    f.state.search.set("zig");
    try testing.expect(f.t.shortcut(.{ .key = ui.Shortcut.escape }));
    try testing.expectEqual(@as(?u64, null), f.state.selected);
    try testing.expectEqual(@as(?std.meta.Tag(view.Action), null), f.probe.last());
    try testing.expect(f.t.shortcut(.{ .key = ui.Shortcut.escape }));
    try testing.expectEqualStrings("", f.state.search.text());
    try testing.expect(f.t.shortcut(.{ .key = ui.Shortcut.escape }));
    try testing.expectEqual(@as(?std.meta.Tag(view.Action), .hide_window), f.probe.last());
    // And ⌘W.
    f.probe.asked.clearRetainingCapacity();
    try testing.expect(f.t.shortcut(.{ .key = 'w', .cmd = true }));
    try testing.expectEqual(@as(?std.meta.Tag(view.Action), .hide_window), f.probe.last());
}
