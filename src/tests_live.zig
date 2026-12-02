//! The real model on the engine's thread, as dictation runs it: loaded
//! there, a clip transcribed there, freed there. And as a meeting runs
//! it: the same clip fed as the other side of a call, cut at its pauses
//! and written as turns. Opt-in, since it needs a checkpoint and a GPU:
//!
//!   NANOWHISPER_TEST_MODEL=CHECKPOINT NANOWHISPER_TEST_WAV=clip.wav \
//!   NANOWHISPER_TEST_TEXT="what the clip says" zig build test
const std = @import("std");
const asr = @import("parakeet");
const engine_mod = @import("engine.zig");
const Parakeet = @import("parakeet.zig").Parakeet;
const testing = std.testing;

const Woken = struct {
    sem: std.Io.Semaphore = .{ .permits = 0 },

    fn wake(ctx: *anyopaque) void {
        const w: *Woken = @ptrCast(@alignCast(ctx));
        w.sem.post(testing.io);
    }
};

test "Parakeet loads, transcribes and unloads on the engine's thread" {
    const model = std.c.getenv("NANOWHISPER_TEST_MODEL") orelse return error.SkipZigTest;
    const clip = std.c.getenv("NANOWHISPER_TEST_WAV") orelse return error.SkipZigTest;
    const gpa = testing.allocator;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, std.mem.span(clip), gpa, .limited(1 << 28));
    defer gpa.free(bytes);
    const samples = try asr.wav.decode(gpa, bytes);

    var parakeet: Parakeet = .{ .gpa = gpa, .io = testing.io };
    var woken: Woken = .{};
    var e: engine_mod.Engine = .{ .gpa = gpa, .io = testing.io, .backend = parakeet.backend(), .notify = .{ .ctx = &woken, .func = Woken.wake } };
    try e.start();
    defer e.stop();
    e.load(std.mem.span(model));
    e.transcribe(1, samples);
    woken.sem.waitUncancelable(testing.io);
    woken.sem.waitUncancelable(testing.io);
    try testing.expectEqual(engine_mod.Status.ready, e.status.load(.acquire));
    const result = e.take().?;
    defer gpa.free(result.text);
    try testing.expect(!result.failed);
    if (std.c.getenv("NANOWHISPER_TEST_TEXT")) |want| try testing.expectEqualStrings(std.mem.span(want), result.text);
    try testing.expect(result.text.len > 0);
}

test "a recording fed as both sides of a meeting is cut at its pauses and written as turns" {
    const model = std.c.getenv("NANOWHISPER_TEST_MODEL") orelse return error.SkipZigTest;
    const clip = std.c.getenv("NANOWHISPER_TEST_WAV") orelse return error.SkipZigTest;
    const meeting = @import("meeting.zig");
    const gpa = testing.allocator;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, std.mem.span(clip), gpa, .limited(1 << 28));
    defer gpa.free(bytes);
    const samples = try asr.wav.decode(gpa, bytes);
    defer gpa.free(samples);
    // The other side as the Mac's sound arrives: at 48 kHz (each sample
    // three times, which a careless resampler would let ring) and brought
    // back to 16 kHz a buffer at a time.
    var played: std.ArrayList(f32) = .empty;
    defer played.deinit(gpa);
    {
        var down = try @import("resample.zig").Resampler.init(gpa, 48000);
        defer down.deinit();
        var buffer: [1536]f32 = undefined;
        var at: usize = 0;
        while (at < samples.len) : (at += buffer.len / 3) {
            const n: usize = @min(buffer.len / 3, samples.len - at);
            for (samples[at..][0..n], 0..) |x, i| @memset(buffer[i * 3 ..][0..3], x);
            try down.feed(buffer[0 .. n * 3], &played);
        }
    }
    try testing.expect(played.items.len + 16 > samples.len and played.items.len <= samples.len);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(dir);
    var store = try meeting.Store.init(gpa, testing.io, dir);
    defer store.deinit();
    var parakeet: Parakeet = .{ .gpa = gpa, .io = testing.io };
    var woken: Woken = .{};
    var e: engine_mod.Engine = .{ .gpa = gpa, .io = testing.io, .backend = parakeet.backend(), .notify = .{ .ctx = &woken, .func = Woken.wake } };
    try e.start();
    defer e.stop();
    e.load(std.mem.span(model));
    woken.sem.waitUncancelable(testing.io);
    try testing.expectEqual(engine_mod.Status.ready, e.status.load(.acquire));

    // As the app feeds them: a quarter of a second at a time.
    var s = try meeting.Session.begin(gpa, &store, &e, 1_796_000_000, "Live");
    defer s.deinit();
    const length = samples.len * 1000 / asr.sample_rate;
    var at: usize = 0;
    while (at < samples.len) {
        const n = @min(asr.sample_rate / 4, samples.len - at);
        at += n;
        s.feed(.you, samples[at - n ..][0..n], at * 1000 / asr.sample_rate);
        s.feed(.them, played.items[@min(at - n, played.items.len)..@min(at, played.items.len)], at * 1000 / asr.sample_rate);
    }
    s.end(1_796_000_000, length);
    while (!s.finished()) {
        woken.sem.waitUncancelable(testing.io);
        const r = e.take().?;
        defer gpa.free(r.text);
        try testing.expect(!r.failed and s.wrote(r));
    }

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const turns = try store.turns(arena.allocator(), s.manifest.id);
    var sides: [2]std.ArrayList(u8) = .{ .empty, .empty };
    defer for (&sides) |*side| side.deinit(gpa);
    var last: [2]u64 = .{ 0, 0 };
    for (turns) |t| {
        const side = @backingInt(t.speaker);
        try testing.expect(t.text.len > 0);
        try testing.expect(t.start_ms < t.end_ms and t.end_ms <= length and t.start_ms >= last[side]);
        last[side] = t.end_ms;
        try sides[side].print(gpa, "{s}[{d}-{d}] {s}", .{ if (sides[side].items.len > 0) " " else "", t.start_ms / 100, t.end_ms / 100, t.text });
    }
    // Both sides heard the same words at the same times.
    try testing.expect(sides[0].items.len > 0);
    try testing.expectEqualStrings(sides[0].items, sides[1].items);
    // NANOWHISPER_TEST_TURNS: the turns expected, as "[start-end] words" in tenths of a second.
    if (std.c.getenv("NANOWHISPER_TEST_TURNS")) |want| try testing.expectEqualStrings(std.mem.span(want), sides[0].items);
}

test "the sample call is spoken, played into a meeting, and written as its six lines" {
    const model = std.c.getenv("NANOWHISPER_TEST_MODEL") orelse return error.SkipZigTest;
    const meeting = @import("meeting.zig");
    const sample = @import("meeting_sample.zig");
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(dir);
    var tracks = try sample.speak(gpa, testing.io, dir);
    defer tracks.deinit();
    // Some seconds of talk, and nothing of the file it was spoken through.
    try testing.expect(tracks.lengthMs() > 10_000 and tracks.lengthMs() < 60_000);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "nanowhisper-sample.wav", .{}));

    var store = try meeting.Store.init(gpa, testing.io, dir);
    defer store.deinit();
    var parakeet: Parakeet = .{ .gpa = gpa, .io = testing.io };
    var woken: Woken = .{};
    var e: engine_mod.Engine = .{ .gpa = gpa, .io = testing.io, .backend = parakeet.backend(), .notify = .{ .ctx = &woken, .func = Woken.wake } };
    try e.start();
    defer e.stop();
    e.load(std.mem.span(model));
    woken.sem.waitUncancelable(testing.io);
    try testing.expectEqual(engine_mod.Status.ready, e.status.load(.acquire));

    // As the app plays it: 80 ms at a time, both sides.
    var s = try meeting.Session.begin(gpa, &store, &e, 1_796_000_000, "Sample meeting");
    defer s.deinit();
    const step = sample.sample_rate * 80 / 1000;
    var at: usize = 0;
    while (at < tracks.len()) {
        const n = @min(step, tracks.len() - at);
        at += n;
        s.feed(.you, tracks.sides[0][at - n ..][0..n], at * 1000 / sample.sample_rate);
        s.feed(.them, tracks.sides[1][at - n ..][0..n], at * 1000 / sample.sample_rate);
    }
    s.end(1_796_000_000, tracks.lengthMs());
    while (!s.finished()) {
        woken.sem.waitUncancelable(testing.io);
        const r = e.take().?;
        defer gpa.free(r.text);
        try testing.expect(!r.failed and s.wrote(r));
    }

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const turns = try store.turns(arena.allocator(), s.manifest.id);
    // A turn a line, in order, each from the side that spoke it.
    try testing.expectEqual(sample.lines.len, turns.len);
    for (turns, sample.lines) |t, line| {
        try testing.expectEqual(line.who, t.speaker);
        try testing.expect(t.text.len > 0);
    }
    if (std.c.getenv("NANOWHISPER_TEST_PRINT") != null) for (turns) |t| std.debug.print("[{d}] {s}: {s}\n", .{ t.start_ms, t.speaker.label(), t.text });
}
