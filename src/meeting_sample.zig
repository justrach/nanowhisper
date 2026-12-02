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

/// The call's tracks: as they were kept at `cache` when it has been spoken
/// before, else spoken now (through files in `dir`) and kept for next time.
pub fn tracks(gpa: std.mem.Allocator, io: std.Io, dir: []const u8, cache: []const u8) !Tracks {
    if (load(gpa, io, cache)) |t| return t else |_| {}
    const t = try speak(gpa, io, dir);
    keep(io, cache, &t) catch {};
    return t;
}

/// The voice a side speaks in, where the Mac has it.
fn voice(who: Speaker) []const u8 {
    return if (who == .you) "Samantha" else "Daniel";
}

/// Speaks every line with the Mac's voices, through files in `dir`: all at
/// once, as each voice takes most of a second to begin. Still a second or
/// so: for a thread of its own.
pub fn speak(gpa: std.mem.Allocator, io: std.Io, dir: []const u8) !Tracks {
    var paths: [lines.len][]u8 = undefined;
    var named: usize = 0;
    defer for (paths[0..named]) |p| {
        std.Io.Dir.deleteFileAbsolute(io, p) catch {};
        gpa.free(p);
    };
    for (&paths, 0..) |*p, i| {
        p.* = try std.fmt.allocPrint(gpa, "{s}/nanowhisper-sample-{d}.wav", .{ dir, i });
        named += 1;
    }
    var children: [lines.len]?std.process.Child = @splat(null);
    // Whatever goes wrong, none is left running unwaited.
    defer for (&children) |*child| if (child.*) |*c| {
        _ = c.wait(io) catch {};
    };
    for (lines, paths, &children) |line, p, *child| child.* = say(io, voice(line.who), p, line.text) catch null;

    var spoken: [lines.len][]f32 = undefined;
    var made: usize = 0;
    defer for (spoken[0..made]) |s| gpa.free(s);
    for (lines, paths, &children) |line, p, *child| {
        var ok = false;
        if (child.*) |*c| {
            ok = ended(io, c);
            child.* = null;
        }
        // A voice this Mac lacks: its own, then.
        if (!ok) {
            var again = try say(io, null, p, line.text);
            if (!ended(io, &again)) return error.NoVoice;
        }
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(16 << 20));
        defer gpa.free(bytes);
        spoken[made] = try asr.wav.decode(gpa, bytes);
        made += 1;
    }
    var views: [lines.len][]const f32 = undefined;
    for (spoken, &views) |s, *v| v.* = s;
    return lay(gpa, &lines, &views);
}

/// Starts `say` writing `text` to `path`, in `named` or the Mac's own voice.
fn say(io: std.Io, named: ?[]const u8, path: []const u8, text: []const u8) !std.process.Child {
    const with = [_][]const u8{ "/usr/bin/say", "-v", named orelse "", "-o", path, "--file-format=WAVE", "--data-format=LEI16@16000", text };
    const without = [_][]const u8{ "/usr/bin/say", "-o", path, "--file-format=WAVE", "--data-format=LEI16@16000", text };
    return std.process.spawn(io, .{ .argv = if (named != null) &with else &without, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
}

/// Waits for it; whether it ended well.
fn ended(io: std.Io, child: *std.process.Child) bool {
    const term = child.wait(io) catch return false;
    return term == .exited and term.exited == 0;
}

/// What a kept call begins with: a mark, then what it was spoken from (so
/// other lines or voices are spoken afresh), then each track's length.
const mark = "NWSCALL1";
const head = mark.len + 8 + 8;

fn spokenFrom() u64 {
    var h = std.hash.Wyhash.init(sample_rate);
    for (lines) |line| {
        h.update(voice(line.who));
        h.update(line.text);
    }
    return h.final();
}

/// Keeps the tracks at `path`.
pub fn keep(io: std.Io, path: []const u8, t: *const Tracks) !void {
    const bytes = try t.gpa.alloc(u8, head + 2 * t.len() * @sizeOf(f32));
    defer t.gpa.free(bytes);
    @memcpy(bytes[0..mark.len], mark);
    std.mem.writeInt(u64, bytes[mark.len..][0..8], spokenFrom(), .little);
    std.mem.writeInt(u64, bytes[mark.len + 8 ..][0..8], t.len(), .little);
    var at: usize = head;
    for (t.sides) |side| {
        const raw = std.mem.sliceAsBytes(side);
        @memcpy(bytes[at..][0..raw.len], raw);
        at += raw.len;
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
}

/// The tracks kept at `path`, if they are these lines in these voices.
pub fn load(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !Tracks {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 << 20));
    defer gpa.free(bytes);
    if (bytes.len < head or !std.mem.eql(u8, bytes[0..mark.len], mark)) return error.Stale;
    if (std.mem.readInt(u64, bytes[mark.len..][0..8], .little) != spokenFrom()) return error.Stale;
    const n = std.math.cast(usize, std.mem.readInt(u64, bytes[mark.len + 8 ..][0..8], .little)) orelse return error.Stale;
    if (n == 0 or (bytes.len - head) / (2 * @sizeOf(f32)) != n or (bytes.len - head) % (2 * @sizeOf(f32)) != 0) return error.Stale;
    var t: Tracks = .{ .gpa = gpa, .sides = undefined };
    t.sides[0] = try gpa.alloc(f32, n);
    errdefer gpa.free(t.sides[0]);
    t.sides[1] = try gpa.alloc(f32, n);
    var at: usize = head;
    for (t.sides) |side| {
        const raw = std.mem.sliceAsBytes(side);
        @memcpy(raw, bytes[at..][0..raw.len]);
        at += raw.len;
    }
    return t;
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

test "a spoken call is kept, read back the same, and not mistaken for another" {
    const script = [_]Line{ .{ .who = .them, .text = "a" }, .{ .who = .you, .text = "b" } };
    const a: [300]f32 = @splat(0.5);
    const b: [200]f32 = @splat(-0.25);
    var t = try lay(testing.allocator, &script, &.{ &a, &b });
    defer t.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "call" });
    defer testing.allocator.free(path);
    // Nothing kept yet.
    try testing.expectError(error.FileNotFound, load(testing.allocator, testing.io, path));
    try keep(testing.io, path, &t);
    var back = try load(testing.allocator, testing.io, path);
    defer back.deinit();
    try testing.expectEqualSlices(f32, t.sides[0], back.sides[0]);
    try testing.expectEqualSlices(f32, t.sides[1], back.sides[1]);
    // Cut short, or spoken from other lines: not this call.
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(bytes);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = bytes[0 .. bytes.len - 4] });
    try testing.expectError(error.Stale, load(testing.allocator, testing.io, path));
    bytes[mark.len] ^= 1;
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = bytes });
    try testing.expectError(error.Stale, load(testing.allocator, testing.io, path));
}
