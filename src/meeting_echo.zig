//! Whose voice the microphone heard. Without headphones the other side of
//! a call comes out of the speakers and into the microphone, a little later
//! and a little quieter, and the model would write it under You as well.
//! The sound itself is not cleaned: a canceller leaves enough of a voice
//! for the model to hear, and silencing stretches of it leaves the model
//! fragments to guess at. What is compared is how loud the two streams
//! are, 20 ms at a time: how closely the microphone follows the other side,
//! how far behind and how much quieter, and so, for a stretch of the
//! microphone, how much of it is louder than the other side alone would
//! be. A piece that is all the other side is not transcribed. Words that still come out the same as theirs, at the
//! same time, are taken out afterwards (meeting_words.zig). Two voices
//! speaking at once the model cannot write at all: what you say over the
//! other side, without headphones, is lost.
const std = @import("std");

pub const sample_rate = 16000;
pub const frame = sample_rate / 50;

/// A frame with nothing in it, in dB.
const nothing: f32 = -100;
/// The other side counts as speaking above this.
const remote_db: f32 = -55;
/// The microphone counts as hearing something this far above its floor.
const active_db: f32 = 6;
/// And as hearing you this far above what the other side alone would be.
const local_db: f32 = 9;
/// How far the microphone may trail the other side, in frames (it may even
/// lead a little: the streams are not started together to the frame).
const lag_min: i32 = -15;
const lag_max: i32 = 30;
/// The other side rings on in the room: each frame after, this much quieter.
const reverb_frames = 8;
const reverb_db: f32 = 1.5;
/// Loudness looked at around a stretch (5 s), and for how the streams go together (60 s).
const context = 250;
const history = 3000;
const block = 500;
const min_correlation: f32 = 0.2;
const min_frames = 10;
/// The other side has stopped after this long without them (half a second),
/// and a piece cut where they start or stop is at least this long (0.3 s).
const turn_pause = 25;
const turn_least = 15;
const min_remote = 25;
pub const Verdict = enum { local, bleed, undecided };

/// One stream's loudness: a number of dB for every 20 ms since it began.
pub const Track = struct {
    db: std.ArrayList(f32) = .empty,
    /// The frame being filled: its samples' squares, and how many.
    sum: f64 = 0,
    n: u32 = 0,

    /// Samples that begin `position` samples into the stream. A gap since
    /// the last ones was silence.
    pub fn feed(t: *Track, gpa: std.mem.Allocator, position: u64, samples: []const f32) !void {
        if (position > t.db.items.len * frame + t.n) {
            if (t.n > 0) try t.close(gpa);
            const whole: usize = @intCast(position / frame);
            if (whole > t.db.items.len) try t.db.appendNTimes(gpa, nothing, whole - t.db.items.len);
            t.n = @intCast(position % frame);
        }
        for (samples) |x| {
            t.sum += @as(f64, x) * x;
            t.n += 1;
            if (t.n == frame) try t.close(gpa);
        }
    }

    fn close(t: *Track, gpa: std.mem.Allocator) !void {
        try t.db.append(gpa, @floatCast(10 * @log10(t.sum / frame + 1e-10)));
        t.sum = 0;
        t.n = 0;
    }

    pub fn deinit(t: *Track, gpa: std.mem.Allocator) void {
        t.db.deinit(gpa);
    }

    fn at(t: *const Track, i: i64) f32 {
        return if (i < 0 or i >= t.db.items.len) nothing else t.db.items[@intCast(i)];
    }
};

pub const Judged = struct {
    verdict: Verdict,
    /// Frames with sound, those of them that are yours, and the most of
    /// yours in any second.
    active: u32 = 0,
    local: u32 = 0,
    burst: u32 = 0,
    /// Frames in which the other side was speaking.
    remote: u32 = 0,
};

pub const Envelope = struct {
    mic: Track = .{},
    sys: Track = .{},

    pub fn deinit(e: *Envelope, gpa: std.mem.Allocator) void {
        e.mic.deinit(gpa);
        e.sys.deinit(gpa);
    }

    const Coupling = struct { correlation: f32 = 0, lag: i32 = 0 };

    /// How the microphone's loudness follows the other side's over the
    /// minute before frame `to`: the lag at which it follows best, and how
    /// well. The minute as a whole, and each ten seconds of it: where you
    /// spoke over them for much of the minute, some ten seconds without
    /// you still shows how the room carries them.
    fn coupling(e: *const Envelope, to: usize) Coupling {
        var best = e.follows(to -| history, to);
        var from = to -| history;
        while (from + block <= to) : (from += block) {
            const c = e.follows(from, from + block);
            if (c.correlation > best.correlation) best = c;
        }
        return best;
    }

    fn follows(e: *const Envelope, from: usize, to: usize) Coupling {
        var best: Coupling = .{};
        var lag = lag_min;
        while (lag <= lag_max) : (lag += 1) {
            var n: f64 = 0;
            var sx: f64 = 0;
            var sy: f64 = 0;
            var sxx: f64 = 0;
            var syy: f64 = 0;
            var sxy: f64 = 0;
            for (from..@min(to, e.mic.db.items.len)) |f| {
                const y: f64 = e.sys.at(@as(i64, @intCast(f)) - lag);
                if (y < remote_db) continue;
                const x: f64 = e.mic.db.items[f];
                n += 1;
                sx += x;
                sy += y;
                sxx += x * x;
                syy += y * y;
                sxy += x * y;
            }
            if (n < min_remote) continue;
            const vx = sxx - sx * sx / n;
            const vy = syy - sy * sy / n;
            if (vx < 1e-6 or vy < 1e-6) continue;
            const r: f32 = @floatCast((sxy - sx * sy / n) / @sqrt(vx * vy));
            if (r > best.correlation) best = .{ .correlation = r, .lag = lag };
        }
        return best;
    }

    /// How loud the other side is in the room at microphone frame `f`: what
    /// it is playing then, or what still rings from the frames before.
    fn remoteAt(e: *const Envelope, f: usize, lag: i32) f32 {
        const g = @as(i64, @intCast(f)) - lag;
        var most = e.sys.at(g + 1) - reverb_db;
        for (0..reverb_frames + 1) |r| most = @max(most, e.sys.at(g - @as(i64, @intCast(r))) - reverb_db * @as(f32, @floatFromInt(r)));
        return most;
    }

    /// Where, in the microphone's frames `from` to `to`, the other side
    /// starts or stops speaking (their pauses of under half a second are
    /// not stops): a piece of yours is cut there, so that what you said
    /// while they were silent is a piece of its own, which the model can
    /// write. Nothing when the microphone does not hear them at all.
    pub fn turns(e: *const Envelope, gpa: std.mem.Allocator, from: usize, to_frame: usize, out: *std.ArrayList(usize)) !void {
        const to = @min(to_frame, e.mic.db.items.len);
        const c = e.coupling(@min(to + context, e.mic.db.items.len));
        if (c.correlation < min_correlation) return;
        var on = false;
        var quiet: usize = 0;
        var last = from;
        for (from -| turn_pause..to) |f| {
            var edge: ?usize = null;
            if (e.remoteAt(f, c.lag) >= remote_db) {
                if (!on) edge = f;
                on = true;
                quiet = 0;
            } else if (on) {
                quiet += 1;
                if (quiet == turn_pause) {
                    on = false;
                    edge = f + 1 - quiet;
                }
            }
            const at = edge orelse continue;
            // Not a sliver at either end, or between two cuts.
            if (at < last + turn_least or at + turn_least > to) continue;
            try out.append(gpa, at);
            last = at;
        }
    }

    /// Judges the microphone's frames `from` to `to`.
    pub fn judge(e: *const Envelope, gpa: std.mem.Allocator, from: usize, to_frame: usize) !Judged {
        const to = @min(to_frame, e.mic.db.items.len);
        if (from >= to) return .{ .verdict = .undecided };
        const mic = e.mic.db.items;
        const hi = @min(to + context, mic.len);
        var scratch: std.ArrayList(f32) = .empty;
        defer scratch.deinit(gpa);

        try scratch.appendSlice(gpa, mic[from -| context..hi]);
        const floor = percentile(scratch.items, 0.10);

        // How much quieter the other side arrives: where it is at its
        // louder half, the microphone's level against it, at the 35th
        // percentile (your own voice over it only ever adds).
        const c = e.coupling(hi);
        var gain: ?f32 = null;
        if (c.correlation >= min_correlation) {
            scratch.clearRetainingCapacity();
            for (hi -| history..hi) |f| {
                const y = e.sys.at(@as(i64, @intCast(f)) - c.lag);
                if (y >= remote_db) try scratch.append(gpa, y);
            }
            if (scratch.items.len >= min_frames) {
                const median = percentile(scratch.items, 0.5);
                scratch.clearRetainingCapacity();
                for (hi -| history..hi) |f| {
                    if (e.sys.at(@as(i64, @intCast(f)) - c.lag) >= median) try scratch.append(gpa, mic[f] - e.remoteAt(f, c.lag));
                }
                if (scratch.items.len >= min_frames) gain = percentile(scratch.items, 0.35);
            }
        }

        var j: Judged = .{ .verdict = .undecided };
        const flags = try gpa.alloc(bool, to - from);
        defer gpa.free(flags);
        for (from..to, flags) |f, *flag| {
            flag.* = false;
            const remote = e.remoteAt(f, c.lag);
            const remote_on = remote >= remote_db;
            if (remote_on) j.remote += 1;
            if (mic[f] < floor + active_db) continue;
            j.active += 1;
            const local = if (gain) |g| mic[f] > @max(g + remote, floor) + local_db else true;
            if (local) j.local += 1;
            flag.* = local;
        }
        // The most of your frames in any second.
        var in_window: u32 = 0;
        for (flags, 0..) |flag, i| {
            if (flag) in_window += 1;
            if (i >= 50 and flags[i - 50]) in_window -= 1;
            j.burst = @max(j.burst, in_window);
        }
        if (j.active < min_frames) {
            if (j.local == 0 and j.remote * 2 >= to - from) j.verdict = .bleed;
        } else {
            const share = @as(f32, @floatFromInt(j.local)) / @as(f32, @floatFromInt(j.active));
            j.verdict = if (share >= 0.5) .local else if (share <= 0.2 and j.burst < 25) .bleed else .undecided;
        }
        return j;
    }
};

fn percentile(values: []f32, p: f32) f32 {
    std.mem.sort(f32, values, {}, std.sort.asc(f32));
    return values[@min(values.len - 1, @as(usize, @intFromFloat(@as(f32, @floatFromInt(values.len)) * p)))];
}

const testing = std.testing;

/// `ms` of a steady sound at `level` (0: nothing) onto `list`.
fn tone(list: *std.ArrayList(f32), ms: u32, level: f32) !void {
    const start = list.items.len;
    try list.appendNTimes(testing.allocator, 0, @as(usize, ms) * sample_rate / 1000);
    for (list.items[start..], start..) |*x, i| x.* = if (i % 2 == 0) level else -level;
}

/// The other side at `level`, and the microphone hearing it 100 ms later
/// at a third of that over a faint room, with `mine` added on top.
const Call = struct {
    sys: std.ArrayList(f32) = .empty,
    mic: std.ArrayList(f32) = .empty,
    e: Envelope = .{},

    fn deinit(c: *Call) void {
        c.sys.deinit(testing.allocator);
        c.mic.deinit(testing.allocator);
        c.e.deinit(testing.allocator);
    }

    /// `ms` in which they speak, or you do, or both, or nobody.
    fn say(c: *Call, ms: u32, they: bool, you: bool) !void {
        // Their voice wavers, as a voice does: the two streams can be matched by it.
        var left = ms;
        var k: u32 = @intCast(c.sys.items.len / (sample_rate / 10));
        while (left > 0) : (k += 1) {
            const step = @min(left, 100);
            try tone(&c.sys, step, if (they) 0.1 * (0.5 + 0.5 * @as(f32, @floatFromInt(k * 7 % 5)) / 4) else 0);
            try tone(&c.mic, step, if (you) 0.2 else 0);
            left -= step;
        }
    }

    fn done(c: *Call) !void {
        const gpa = testing.allocator;
        const delay = sample_rate / 10;
        for (c.mic.items, 0..) |*x, i| {
            const room: f32 = if (i % 2 == 0) 0.0005 else -0.0005;
            x.* += room + if (i >= delay) c.sys.items[i - delay] / 3 else 0;
        }
        try c.e.sys.feed(gpa, 0, c.sys.items);
        try c.e.mic.feed(gpa, 0, c.mic.items);
    }
};

test "the other side through the speakers is bleed; your own voice is local; alone, everything is yours" {
    const gpa = testing.allocator;
    var c: Call = .{};
    defer c.deinit();
    try c.say(1000, false, false);
    try c.say(4000, true, false); // 1-5 s: they speak
    try c.say(1000, false, false);
    try c.say(3000, false, true); // 6-9 s: you do
    try c.say(1000, false, false);
    try c.say(3000, true, true); // 10-13 s: both
    try c.say(1000, false, false);
    try c.done();

    const they = try c.e.judge(gpa, 55, 255);
    try testing.expectEqual(Verdict.bleed, they.verdict);
    try testing.expect(they.remote > 150 and they.local == 0);
    const you = try c.e.judge(gpa, 300, 450);
    try testing.expectEqual(Verdict.local, you.verdict);
    const both = try c.e.judge(gpa, 500, 650);
    try testing.expectEqual(Verdict.local, both.verdict);

    // Them, then you, in one stretch: not theirs alone, and worth cutting
    // where they stop (their voice rings on a little after 5 s).
    try testing.expect((try c.e.judge(gpa, 50, 450)).verdict != .bleed);
    var cuts: std.ArrayList(usize) = .empty;
    defer cuts.deinit(gpa);
    try c.e.turns(gpa, 30, 450, &cuts);
    try testing.expectEqual(@as(usize, 2), cuts.items.len);
    try testing.expect(cuts.items[0] >= 50 and cuts.items[0] <= 60);
    try testing.expect(cuts.items[1] >= 255 and cuts.items[1] <= 275);
    try testing.expectEqual(Verdict.bleed, (try c.e.judge(gpa, cuts.items[0], cuts.items[1])).verdict);
    try testing.expectEqual(Verdict.local, (try c.e.judge(gpa, cuts.items[1], 450)).verdict);

    // With headphones the microphone never hears them: whatever it hears is you.
    var alone: Envelope = .{};
    defer alone.deinit(gpa);
    try alone.sys.feed(gpa, 0, c.sys.items);
    var quiet: std.ArrayList(f32) = .empty;
    defer quiet.deinit(gpa);
    try tone(&quiet, 6000, 0.0005);
    try tone(&quiet, 3000, 0.2);
    try tone(&quiet, 5000, 0.0005);
    try alone.mic.feed(gpa, 0, quiet.items);
    try testing.expectEqual(Verdict.local, (try alone.judge(gpa, 300, 450)).verdict);
    cuts.clearRetainingCapacity();
    try alone.turns(gpa, 0, 700, &cuts);
    try testing.expectEqual(@as(usize, 0), cuts.items.len);
}

test "a stream that stopped for a while was silent meanwhile" {
    const gpa = testing.allocator;
    var t: Track = .{};
    defer t.deinit(gpa);
    var heard: std.ArrayList(f32) = .empty;
    defer heard.deinit(gpa);
    try tone(&heard, 100, 0.1);
    try t.feed(gpa, 0, heard.items[0..1000]);
    try t.feed(gpa, 1000, heard.items[1000..]);
    try testing.expectEqual(@as(usize, 5), t.db.items.len);
    try testing.expectApproxEqAbs(@as(f32, -20), t.db.items[4], 0.01);
    // A second later.
    try t.feed(gpa, 100 * 16 + 16000, heard.items);
    try testing.expectEqual(@as(usize, 60), t.db.items.len);
    try testing.expectEqual(nothing, t.db.items[30]);
    try testing.expectApproxEqAbs(@as(f32, -20), t.db.items[59], 0.01);
}
