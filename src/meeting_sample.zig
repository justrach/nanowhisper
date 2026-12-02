//! A sample call, to see the Meetings page at work with no call to hand:
//! six lines between two people, spoken by the Mac's own voices (the `say`
//! command) onto two tracks, your side and the other's. The app plays the
//! tracks into a meeting as if they were being heard (app_meeting.zig): the
//! same cutting, the same model, the same turns written. Nothing is
//! recorded for it, and nothing sounds.
const std = @import("std");
const asr = @import("parakeet");
const Speaker = @import("meeting_store.zig").Speaker;

pub const sample_rate = asr.sample_rate;

pub const Line = struct { who: Speaker, text: []const u8 };

pub const lines = [_]Line{
    .{ .who = .them, .text = "Morning. Can everyone hear me alright?" },
    .{ .who = .you, .text = "Loud and clear." },
    .{ .who = .them, .text = "Good. First thing, the release. Are we still on for Friday?" },
    .{ .who = .you, .text = "Yes, if the last two fixes land today. I will know by four." },
    .{ .who = .them, .text = "Then let's keep Friday, and check in tomorrow morning." },
    .{ .who = .you, .text = "Works for me. I will send the notes after this." },
};

/// Quiet before the first line, between two lines, and after the last.
const lead = sample_rate * 8 / 10;
const gap = sample_rate * 7 / 10;
const tail = sample_rate * 12 / 10;

/// The call as two tracks of one length: each side's sound, silent while
/// the other speaks. You, then Them.
pub const Tracks = struct {
    gpa: std.mem.Allocator,
    sides: [2][]f32,

    pub fn deinit(t: *Tracks) void {
        for (t.sides) |side| t.gpa.free(side);
        t.* = undefined;
    }

    /// The call's length in samples.
    pub fn len(t: *const Tracks) usize {
        return t.sides[0].len;
    }

    pub fn lengthMs(t: *const Tracks) u64 {
        return t.len() * 1000 / sample_rate;
    }
};

/// Lays the lines' sounds one after another, a pause between, each on its
/// speaker's track. `spoken[i]` is line i.
pub fn lay(gpa: std.mem.Allocator, script: []const Line, spoken: []const []const f32) !Tracks {
    var total: usize = lead + tail + gap * (spoken.len -| 1);
    for (spoken) |s| total += s.len;
    var t: Tracks = .{ .gpa = gpa, .sides = undefined };
    t.sides[0] = try gpa.alloc(f32, total);
    errdefer gpa.free(t.sides[0]);
    t.sides[1] = try gpa.alloc(f32, total);
    for (t.sides) |side| @memset(side, 0);
    var at: usize = lead;
    for (script, spoken) |line, s| {
        @memcpy(t.sides[@backingInt(line.who)][at..][0..s.len], s);
        at += s.len + gap;
    }
    return t;
}

/// Speaks every line with the Mac's voices, through files in `dir`. It
/// takes a second or two: for a thread of its own.
pub fn speak(gpa: std.mem.Allocator, io: std.Io, dir: []const u8) !Tracks {
    var spoken: [lines.len][]f32 = undefined;
    var made: usize = 0;
    defer for (spoken[0..made]) |s| gpa.free(s);
    const path = try std.fs.path.join(gpa, &.{ dir, "nanowhisper-sample.wav" });
    defer gpa.free(path);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    for (lines) |line| {
        // Two voices where the Mac has them; its own where it does not.
        const voice: []const u8 = if (line.who == .you) "Samantha" else "Daniel";
        if (!try say(io, &.{ "/usr/bin/say", "-v", voice, "-o", path, "--file-format=WAVE", "--data-format=LEI16@16000", line.text }))
            if (!try say(io, &.{ "/usr/bin/say", "-o", path, "--file-format=WAVE", "--data-format=LEI16@16000", line.text })) return error.NoVoice;
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(16 << 20));
        defer gpa.free(bytes);
        spoken[made] = try asr.wav.decode(gpa, bytes);
        made += 1;
    }
    var views: [lines.len][]const f32 = undefined;
    for (spoken, &views) |s, *v| v.* = s;
    return lay(gpa, &lines, &views);
}

/// Runs `say`; whether it ended well.
fn say(io: std.Io, argv: []const []const u8) !bool {
    var child = try std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    const term = try child.wait(io);
    return term == .exited and term.exited == 0;
}

const testing = std.testing;

test "lines are laid one after another, each on its own side" {
    const script = [_]Line{ .{ .who = .them, .text = "a" }, .{ .who = .you, .text = "b" }, .{ .who = .them, .text = "c" } };
    const a: [1000]f32 = @splat(0.5);
    const b: [500]f32 = @splat(-0.25);
    const c: [200]f32 = @splat(0.75);
    var t = try lay(testing.allocator, &script, &.{ &a, &b, &c });
    defer t.deinit();
    try testing.expectEqual(lead + 1000 + gap + 500 + gap + 200 + tail, t.len());
    try testing.expectEqual(t.sides[0].len, t.sides[1].len);
    // Quiet first, then the first line on their side only.
    try testing.expectEqual(@as(f32, 0), t.sides[1][lead - 1]);
    try testing.expectEqual(@as(f32, 0.5), t.sides[1][lead]);
    try testing.expectEqual(@as(f32, 0), t.sides[0][lead]);
    // After a pause, the second on yours.
    const second = lead + 1000 + gap;
    try testing.expectEqual(@as(f32, 0), t.sides[0][second - 1]);
    try testing.expectEqual(@as(f32, -0.25), t.sides[0][second]);
    try testing.expectEqual(@as(f32, 0), t.sides[1][second]);
    // The third back on theirs, and quiet to the end.
    const third = second + 500 + gap;
    try testing.expectEqual(@as(f32, 0.75), t.sides[1][third + 199]);
    try testing.expectEqual(@as(f32, 0), t.sides[1][third + 200]);
    try testing.expectEqual(@as(u64, t.len() * 1000 / sample_rate), t.lengthMs());
}
