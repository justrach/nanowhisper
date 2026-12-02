//! `nanowhisper meetings probe SECONDS DIR`: a meeting's two streams heard
//! for a while and written as they were heard: `mic.wav` and `system.wav`
//! (16 kHz, one channel) and `probe.txt`, which says how much of each
//! arrived against the clock and in what shape. For finding what a
//! recording gets wrong: nothing is transcribed and no window opens.
//!
//! `nanowhisper meetings replay MIC.wav SYSTEM.wav`: two such files run
//! through a meeting as if they were being heard, with the real model, and
//! the turns printed. The same cutting, the same telling of your voice
//! from theirs, and (when the voice model is here, or NANOWHISPER_VOICES
//! names its folder) of their voices from one another; nothing is kept.
const std = @import("std");
const asr = @import("parakeet");
const capture = @import("meeting_audio_mac.zig");
const engine_mod = @import("engine.zig");
const meeting = @import("meeting.zig");
const voices = @import("meeting_voices.zig");
const Parakeet = @import("parakeet.zig").Parakeet;

extern "c" fn usleep(usec: c_uint) c_int;

pub fn run(gpa: std.mem.Allocator, io: std.Io, seconds: u32, dir: []const u8) u8 {
    var report: std.Io.Writer.Allocating = .init(gpa);
    defer report.deinit();
    const w = &report.writer;
    var mic: capture.Microphone = .{ .gpa = gpa };
    defer mic.deinit();
    var system: capture.SystemAudio = .{ .gpa = gpa };
    defer system.deinit();
    var heard: [2]std.ArrayList(f32) = .{ .empty, .empty };
    defer for (&heard) |*h| h.deinit(gpa);

    const mic_on = if (mic.start()) |_| true else |e| blk: {
        w.print("microphone: {s}\n", .{@errorName(e)}) catch {};
        break :blk false;
    };
    const system_on = if (system.start()) |_| true else |e| blk: {
        w.print("system audio: {s}\n", .{@errorName(e)}) catch {};
        break :blk false;
    };
    const began = std.Io.Clock.awake.now(io).toMilliseconds();
    while (std.Io.Clock.awake.now(io).toMilliseconds() - began < @as(i64, seconds) * 1000) {
        _ = usleep(100_000);
        if (mic_on) mic.drain(&heard[0]) catch {};
        if (system_on) system.drain(&heard[1]) catch {};
    }
    const elapsed: f64 = @as(f64, @floatFromInt(std.Io.Clock.awake.now(io).toMilliseconds() - began)) / 1000;
    mic.stop();
    system.stop();
    if (mic_on) mic.drain(&heard[0]) catch {};
    if (system_on) system.drain(&heard[1]) catch {};

    w.print("listened {d:.2} s\n", .{elapsed}) catch {};
    w.print("microphone: on {}, {d} samples at 16 kHz = {d:.2} s, peak {d:.4}\n", .{ mic_on, heard[0].items.len, seconds_of(heard[0].items.len), peak(heard[0].items) }) catch {};
    w.print("system audio: on {}, {d} samples at 16 kHz = {d:.2} s, peak {d:.4}\n", .{ system_on, heard[1].items.len, seconds_of(heard[1].items.len), peak(heard[1].items) }) catch {};
    w.print("tap format: {d:.0} Hz, {d} channel(s); device says {d:.0} Hz\n", .{ system.rate, system.channels, system.device_rate }) catch {};
    w.print("frames from the device: {d} in {d} calls = {d:.0} per second; dropped for want of room {d}\n", .{ system.frames_seen, system.calls, @as(f64, @floatFromInt(system.frames_seen)) / @max(elapsed, 0.001), system.frames_dropped }) catch {};
    w.print("first call: {d} buffer(s), channels {any}, frames {any}\n", .{ system.first_buffers, system.first_channels, system.first_frames }) catch {};

    var buf: [1024]u8 = undefined;
    for ([_][]const u8{ "mic.wav", "system.wav" }, heard) |name, h| {
        const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name }) catch return 1;
        writeWav(gpa, io, path, h.items) catch return 1;
    }
    const path = std.fmt.bufPrint(&buf, "{s}/probe.txt", .{dir}) catch return 1;
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = report.written() }) catch return 1;
    return 0;
}

fn seconds_of(samples: usize) f64 {
    return @as(f64, @floatFromInt(samples)) / capture.sample_rate;
}

fn peak(samples: []const f32) f32 {
    var most: f32 = 0;
    for (samples) |s| most = @max(most, @abs(s));
    return most;
}

/// 16-bit PCM, one channel, 16 kHz.
fn writeWav(gpa: std.mem.Allocator, io: std.Io, path: []const u8, samples: []const f32) !void {
    const data_len: u32 = @intCast(samples.len * 2);
    const bytes = try gpa.alloc(u8, 44 + data_len);
    defer gpa.free(bytes);
    @memcpy(bytes[0..4], "RIFF");
    std.mem.writeInt(u32, bytes[4..8], 36 + data_len, .little);
    @memcpy(bytes[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, bytes[16..20], 16, .little);
    std.mem.writeInt(u16, bytes[20..22], 1, .little);
    std.mem.writeInt(u16, bytes[22..24], 1, .little);
    std.mem.writeInt(u32, bytes[24..28], capture.sample_rate, .little);
    std.mem.writeInt(u32, bytes[28..32], capture.sample_rate * 2, .little);
    std.mem.writeInt(u16, bytes[32..34], 2, .little);
    std.mem.writeInt(u16, bytes[34..36], 16, .little);
    @memcpy(bytes[36..40], "data");
    std.mem.writeInt(u32, bytes[40..44], data_len, .little);
    for (samples, 0..) |s, i| {
        const v: i16 = @intFromFloat(std.math.clamp(s, -1, 1) * 32767);
        std.mem.writeInt(i16, bytes[44 + i * 2 ..][0..2], v, .little);
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
}

const Woken = struct {
    io: std.Io,
    sem: std.Io.Semaphore = .{ .permits = 0 },

    fn wake(ctx: *anyopaque) void {
        const w: *Woken = @ptrCast(@alignCast(ctx));
        w.sem.post(w.io);
    }
};

pub fn replay(gpa: std.mem.Allocator, io: std.Io, mic_path: []const u8, system_path: []const u8, model: []const u8, voice_model: ?[]const u8) u8 {
    return replayed(gpa, io, mic_path, system_path, model, voice_model) catch |e| {
        std.debug.print("nanowhisper: replay failed: {s}\n", .{@errorName(e)});
        return 1;
    };
}

fn replayed(gpa: std.mem.Allocator, io: std.Io, mic_path: []const u8, system_path: []const u8, model: []const u8, voice_model: ?[]const u8) !u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var sides: [2][]f32 = undefined;
    for ([_][]const u8{ mic_path, system_path }, &sides) |path, *side| {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 30));
        side.* = try asr.wav.decode(a, bytes);
    }
    const dir = try std.fmt.allocPrint(a, "/tmp/nanowhisper-replay-{d}", .{std.c.getpid()});
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    var store = try meeting.Store.init(gpa, io, dir);
    defer store.deinit();
    var parakeet: Parakeet = .{ .gpa = gpa, .io = io };
    var woken: Woken = .{ .io = io };
    var e: engine_mod.Engine = .{ .gpa = gpa, .io = io, .backend = parakeet.backend(), .notify = .{ .ctx = &woken, .func = Woken.wake } };
    try e.start();
    defer e.stop();
    e.load(model);
    woken.sem.waitUncancelable(io);
    if (e.status.load(.acquire) != .ready) return error.ModelNotLoaded;
    var teller: voices.Teller = .{ .gpa = gpa, .io = io, .notify = .{ .ctx = &woken, .func = Woken.wake } };
    try teller.start();
    defer teller.stop();
    if (voice_model) |folder| {
        teller.load(folder);
        woken.sem.waitUncancelable(io);
        if (!teller.ready()) return error.VoiceModelNotLoaded;
    }

    meeting.trace = true;
    voices.trace = true;
    var s = try meeting.Session.begin(gpa, &store, &e, 0, "Replay");
    defer s.deinit();
    s.teller = &teller;
    const n = @max(sides[0].len, sides[1].len);
    const step = asr.sample_rate / 4;
    var at: usize = 0;
    while (at < n) : (at += step) {
        const upto = @min(n, at + step);
        for (sides, [_]meeting.Speaker{ .you, .them }) |side, who| {
            if (at < side.len) s.feed(who, side[at..@min(upto, side.len)], upto * 1000 / asr.sample_rate);
        }
        while (teller.take()) |t| {
            defer t.deinit(gpa);
            _ = s.told(t);
        }
        while (e.take()) |r| {
            defer gpa.free(r.text);
            _ = s.wrote(r);
        }
    }
    s.end(0, n * 1000 / asr.sample_rate);
    while (!s.finished()) {
        woken.sem.waitUncancelable(io);
        while (teller.take()) |t| {
            defer t.deinit(gpa);
            _ = s.told(t);
        }
        while (e.take()) |r| {
            defer gpa.free(r.text);
            _ = s.wrote(r);
        }
    }
    const turns = try store.turns(a, s.manifest.id);
    std.mem.sort(meeting.Turn, turns, {}, struct {
        fn before(_: void, x: meeting.Turn, y: meeting.Turn) bool {
            return x.start_ms < y.start_ms;
        }
    }.before);
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buf);
    const o = &stdout.interface;
    var who: [16]u8 = undefined;
    for (turns) |t| try o.print("[{d:>5.1}-{d:>5.1}] {s}: {s}\n", .{ @as(f64, @floatFromInt(t.start_ms)) / 1000, @as(f64, @floatFromInt(t.end_ms)) / 1000, t.name(&who), t.text });
    try o.print("{d} turn(s); {d} piece(s) of the microphone were the other side alone\n", .{ turns.len, s.echoes });
    try o.flush();
    return 0;
}
