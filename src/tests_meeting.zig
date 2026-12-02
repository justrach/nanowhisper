//! A meeting's tests: its two streams cut, transcribed by a stand-in for
//! the model, and written as turns; your side told from theirs; and their
//! side in parts by voice, as the teller gives them back.
const std = @import("std");
const engine_mod = @import("engine.zig");
const store_mod = @import("meeting_store.zig");
const cut_mod = @import("meeting_cut.zig");
const voices = @import("meeting_voices.zig");
const meeting = @import("meeting.zig");

const Session = meeting.Session;
const Store = meeting.Store;
const Speaker = meeting.Speaker;
const sample_rate = meeting.sample_rate;
const samplesIn = cut_mod.samplesIn;

const testing = std.testing;
const say = cut_mod.say;

/// A model that writes how long each piece was, or what a test tells it to.
const Fake = struct {
    io: std.Io,
    woken: std.Io.Semaphore = .{ .permits = 0 },
    say: ?[]const u8 = null,
    /// What to write for each piece in turn, when given.
    lines: []const []const u8 = &.{},
    line: std.atomic.Value(usize) = .init(0),

    fn backend(x: *Fake) engine_mod.Backend {
        return .{ .ctx = x, .load = load, .transcribe = transcribe, .unload = unload };
    }
    fn load(_: *anyopaque, _: [:0]const u8) anyerror!void {}
    fn unload(_: *anyopaque) void {}
    fn transcribe(ctx: *anyopaque, gpa: std.mem.Allocator, samples: []const f32) anyerror![]u8 {
        const x: *Fake = @ptrCast(@alignCast(ctx));
        if (x.say) |words| return gpa.dupe(u8, words);
        if (x.lines.len > 0) return gpa.dupe(u8, x.lines[@min(x.lines.len - 1, x.line.fetchAdd(1, .monotonic))]);
        return std.fmt.allocPrint(gpa, " heard  {d} ms [BLANK_AUDIO]", .{samples.len * 1000 / sample_rate});
    }
    fn wake(ctx: *anyopaque) void {
        const x: *Fake = @ptrCast(@alignCast(ctx));
        x.woken.post(x.io);
    }
    /// Waits for `n` answers and gives each to the session.
    fn answers(x: *Fake, e: *engine_mod.Engine, s: *Session, n: usize) !void {
        for (0..n) |_| {
            x.woken.waitUncancelable(x.io);
            const r = e.take().?;
            defer e.gpa.free(r.text);
            try testing.expect(s.wrote(r));
        }
    }
};

test "a meeting: both streams cut, transcribed on the engine's thread, written as turns" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(dir);
    var store = try Store.init(gpa, testing.io, dir);
    defer store.deinit();
    var fake: Fake = .{ .io = testing.io };
    var e: engine_mod.Engine = .{ .gpa = gpa, .io = testing.io, .backend = fake.backend(), .notify = .{ .ctx = &fake, .func = Fake.wake } };
    try e.start();
    defer e.stop();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var s = try Session.begin(gpa, &store, &e, 1_796_000_000, "Standup");
    defer s.deinit();
    s.replacements = "heard => caught";
    try testing.expectEqual(store_mod.State.recording, (try store.manifest(a, s.manifest.id)).state);

    var heard: std.ArrayList(f32) = .empty;
    defer heard.deinit(gpa);
    // You, from the start: a second of speech, then quiet.
    try say(&heard, 500, 0);
    try say(&heard, 1000, 0.1);
    try say(&heard, 2500, 0);
    s.feed(.you, heard.items, 4000);
    // Them: the Mac's sound only began running 10 s in.
    heard.clearRetainingCapacity();
    try say(&heard, 400, 0);
    try say(&heard, 2000, 0.1);
    try say(&heard, 1600, 0);
    s.feed(.them, heard.items, 14_000);
    try testing.expectEqual(@as(usize, 2), s.waiting.items.len);
    try fake.answers(&e, &s, 2);

    // A dictation's answer is not the meeting's.
    try testing.expect(!s.wrote(.{ .id = 7, .text = &.{} }));
    // Them again, cut off by Stop in the middle of a word: still written.
    heard.clearRetainingCapacity();
    try say(&heard, 800, 0.1);
    s.feed(.them, heard.items, 14_800);
    try testing.expect(!s.finished());
    s.end(1_796_000_015, 15_000);
    try testing.expect(!s.finished());
    try testing.expectEqual(store_mod.State.finishing, (try store.manifest(a, s.manifest.id)).state);
    // Sound after the end is not the meeting's.
    s.feed(.you, heard.items, 16_000);
    try fake.answers(&e, &s, 1);
    try testing.expect(s.finished());

    const m = try store.manifest(a, s.manifest.id);
    try testing.expectEqual(store_mod.State.done, m.state);
    try testing.expectEqual(@as(u64, 15_000), m.duration_ms);
    try testing.expectEqual(@as(i64, 1_796_000_015), m.ended);
    const turns = try store.turns(a, s.manifest.id);
    try testing.expectEqual(@as(usize, 3), turns.len);
    try testing.expectEqual(Speaker.you, turns[0].speaker);
    try testing.expectEqual(@as(u64, 500), turns[0].start_ms);
    try testing.expectEqual(@as(u64, 1500), turns[0].end_ms);
    // Tidied, and the user's replacements applied.
    try testing.expectEqualStrings("caught 1960 ms", turns[0].text);
    try testing.expectEqual(Speaker.them, turns[1].speaker);
    try testing.expectEqual(@as(u64, 10_400), turns[1].start_ms);
    try testing.expectEqual(@as(u64, 12_400), turns[1].end_ms);
    try testing.expectEqual(@as(u64, 14_000), turns[2].start_ms);
    try testing.expectEqual(@as(u32, 3), s.turns);
}

test "a piece the model has no words for, or fails on, leaves no turn" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(dir);
    var store = try Store.init(gpa, testing.io, dir);
    defer store.deinit();
    var fake: Fake = .{ .io = testing.io, .say = " [BLANK_AUDIO] ." };
    var e: engine_mod.Engine = .{ .gpa = gpa, .io = testing.io, .backend = fake.backend(), .notify = .{ .ctx = &fake, .func = Fake.wake } };
    try e.start();
    defer e.stop();
    var s = try Session.begin(gpa, &store, &e, 1_796_000_000, "Quiet");
    defer s.deinit();
    var heard: std.ArrayList(f32) = .empty;
    defer heard.deinit(gpa);
    try say(&heard, 200, 0);
    try say(&heard, 900, 0.1);
    s.feed(.you, heard.items, 1100);
    s.end(1_796_000_002, 1100);
    try fake.answers(&e, &s, 1);
    try testing.expect(s.wrote(.{ .id = Session.id_bit | 99, .text = &.{}, .failed = true }) == false);
    try testing.expect(s.finished());
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try testing.expectEqual(@as(usize, 0), (try store.turns(arena.allocator(), s.manifest.id)).len);
    try testing.expectEqual(@as(u32, 0), s.turns);
}

test "the other side out of the speakers is not written as you; what you say over them is" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(dir);
    var store = try Store.init(gpa, testing.io, dir);
    defer store.deinit();
    var fake: Fake = .{ .io = testing.io, .lines = &.{ "Hello from the other side of the call.", "and I agree", "of course", "Let us start.", "Second thing." } };
    var e: engine_mod.Engine = .{ .gpa = gpa, .io = testing.io, .backend = fake.backend(), .notify = .{ .ctx = &fake, .func = Fake.wake } };
    try e.start();
    defer e.stop();
    var s = try Session.begin(gpa, &store, &e, 1_796_000_000, "Call");
    defer s.deinit();

    // They speak from 1 to 5 s and from 11 to 14 s, their voice wavering as a
    // voice does; you speak from 4 to 5.5 s (over them) and from 8 to 9.5 s.
    // The microphone hears you, a faint room, and them a tenth of a second
    // later at a third of their loudness.
    const n = samplesIn(16_500);
    const sys = try gpa.alloc(f32, n);
    defer gpa.free(sys);
    const mic = try gpa.alloc(f32, n);
    defer gpa.free(mic);
    for (sys, mic, 0..) |*y, *x, i| {
        const t = i * 1000 / sample_rate;
        const sign: f32 = if (i % 2 == 0) 1 else -1;
        const they = (t >= 1000 and t < 5000) or (t >= 11_000 and t < 14_000);
        const you = (t >= 4000 and t < 5500) or (t >= 8000 and t < 9500);
        y.* = if (they) sign * 0.1 * (0.5 + 0.125 * @as(f32, @floatFromInt(t / 100 * 7 % 5))) else 0;
        x.* = sign * 0.0005 + if (you) sign * 0.2 else 0;
    }
    for (samplesIn(100)..n) |i| mic[i] += sys[i - samplesIn(100)] / 3;

    // As the app feeds them: a quarter of a second at a time, the engine answering as it goes.
    var at: usize = 0;
    var answered: usize = 0;
    while (at < n) {
        const step = @min(samplesIn(250), n - at);
        s.feed(.you, mic[at..][0..step], (at + step) * 1000 / sample_rate);
        s.feed(.them, sys[at..][0..step], (at + step) * 1000 / sample_rate);
        at += step;
        while (answered < s.next - 1) : (answered += 1) try fake.answers(&e, &s, 1);
    }
    s.end(1_796_000_017, 16_500);
    while (answered < s.next - 1) : (answered += 1) try fake.answers(&e, &s, 1);
    try testing.expect(s.finished());

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const turns = try store.turns(arena.allocator(), s.manifest.id);
    // Their second stretch reached the microphone alone: never transcribed.
    // Your piece that began under their first was cut where they stopped.
    try testing.expectEqual(@as(u32, 1), s.echoes);
    try testing.expectEqual(@as(usize, 5), turns.len);
    var yours: usize = 0;
    for (turns) |t| {
        if (t.speaker != .you) continue;
        yours += 1;
        try testing.expect(std.mem.indexOf(u8, t.text, "agree") != null or std.mem.indexOf(u8, t.text, "course") != null or std.mem.indexOf(u8, t.text, "start") != null);
        try testing.expect(std.mem.indexOf(u8, t.text, "other side") == null);
    }
    try testing.expectEqual(@as(usize, 3), yours);
}

test "their side comes back from the teller in parts, each written under its voice" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(dir);
    var store = try Store.init(gpa, testing.io, dir);
    defer store.deinit();
    var fake: Fake = .{ .io = testing.io, .lines = &.{ "Shall we start?", "Yes, let us.", "Good.", "One more thing." } };
    var e: engine_mod.Engine = .{ .gpa = gpa, .io = testing.io, .backend = fake.backend(), .notify = .{ .ctx = &fake, .func = Fake.wake } };
    try e.start();
    defer e.stop();
    // A teller with no thread: what it is asked stays queued, and the test answers.
    var teller: voices.Teller = .{ .gpa = gpa, .io = testing.io };
    defer teller.stop();
    teller.status.store(.ready, .release);
    var s = try Session.begin(gpa, &store, &e, 1_796_000_000, "Call");
    defer s.deinit();
    s.teller = &teller;

    // Them: six seconds of talk from 1 s, then quiet; and two seconds from 10 s.
    var heard: std.ArrayList(f32) = .empty;
    defer heard.deinit(gpa);
    try say(&heard, 1000, 0);
    try say(&heard, 6000, 0.1);
    try say(&heard, 3000, 0);
    try say(&heard, 2000, 0.1);
    try say(&heard, 2000, 0);
    s.feed(.them, heard.items, 14_000);
    // Both pieces are with the teller, none with the engine yet.
    try testing.expectEqual(@as(usize, 2), s.sorting.items.len);
    try testing.expectEqual(@as(usize, 0), s.waiting.items.len);
    try testing.expectEqual(@as(usize, 2), teller.jobs.items.len);
    s.end(1_796_000_014, 14_000);
    try testing.expect(!s.finished());

    // The first piece was two people (the teller's second voice spoke
    // first), the second no one it could name.
    const first = teller.jobs.items[0].ask;
    const half = first.samples.len / 2;
    var parts = [_]voices.Part{ .{ .from = 0, .to = half, .voice = 1 }, .{ .from = half, .to = first.samples.len, .voice = 0 } };
    try testing.expect(s.told(.{ .id = first.id, .samples = first.samples, .parts = &parts }));
    try testing.expect(!s.told(.{ .id = first.id, .samples = first.samples, .parts = &parts }));
    try fake.answers(&e, &s, 2);
    const second = teller.jobs.items[1].ask;
    var whole = [_]voices.Part{.{ .from = 0, .to = second.samples.len, .voice = null }};
    try testing.expect(s.told(.{ .id = second.id, .samples = second.samples, .parts = &whole }));
    try fake.answers(&e, &s, 1);
    try testing.expect(s.finished());

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const turns = try store.turns(arena.allocator(), s.manifest.id);
    try testing.expectEqual(@as(usize, 3), turns.len);
    // Voices count from one in the order their words were written.
    try testing.expectEqual(@as(?u8, 1), turns[0].voice);
    try testing.expectEqual(@as(u64, 1000), turns[0].start_ms);
    // Cut where the teller said: halfway through the piece.
    try testing.expect(turns[0].end_ms > 3900 and turns[0].end_ms < 4200);
    try testing.expectEqual(@as(?u8, 2), turns[1].voice);
    try testing.expectEqual(turns[0].end_ms, turns[1].start_ms);
    try testing.expectEqual(@as(u64, 7000), turns[1].end_ms);
    try testing.expectEqual(@as(?u8, null), turns[2].voice);
    try testing.expectEqual(Speaker.them, turns[2].speaker);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("Speaker 2", turns[1].name(&buf));
    try testing.expectEqualStrings("Them", turns[2].name(&buf));
}
