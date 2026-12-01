//! Sound at whatever rate a device runs (48 kHz, 44.1 kHz) made the 16 kHz
//! the speech model hears: a windowed-sinc low-pass at the new Nyquist
//! frequency, read at each output sample's place in the input. The filter
//! is tabulated once for 64 places between two input samples, so a sample
//! out costs a few dozen multiplications; what is fed may arrive in pieces
//! of any size and the output is the same as if it came whole.
const std = @import("std");

pub const out_rate = 16000;

/// Places between two input samples the filter is tabulated at.
const phases = 64;
/// The filter's reach each side, in output samples.
const lobes = 8;

pub const Resampler = struct {
    gpa: std.mem.Allocator,
    /// Input samples per output sample.
    step: f64,
    /// The filter's reach each side, in input samples.
    half: usize,
    /// `phases` filters of `2 * half` weights, each summing to one.
    table: []f32,
    /// Input not yet done with: the filter's reach behind the next output
    /// sample, and what has arrived ahead of it.
    held: std.ArrayList(f32) = .empty,
    /// Input samples let go from the front of `held` (the silence it
    /// starts with counted as input before the first).
    gone: u64 = 0,
    /// Output samples made: the next one's place in the input is this
    /// many steps in, however the input was cut up on its way here.
    made: u64 = 0,

    /// For input at `in_rate` Hz. A rate of 16 kHz passes through untouched.
    pub fn init(gpa: std.mem.Allocator, in_rate: f64) !Resampler {
        const step = in_rate / out_rate;
        const half: usize = @intFromFloat(@ceil(lobes * @max(1.0, step)));
        const table = try gpa.alloc(f32, phases * 2 * half);
        errdefer gpa.free(table);
        // Below the new Nyquist by a little: the filter's skirt is not sharp.
        const cutoff = 0.92 / @max(1.0, step);
        const reach: f64 = @floatFromInt(half);
        for (0..phases) |p| {
            const frac = @as(f64, @floatFromInt(p)) / phases;
            const row = table[p * 2 * half ..][0 .. 2 * half];
            var sum: f64 = 0;
            for (row, 0..) |*w, k| {
                // This weight's input sample, measured from the output's place.
                const t = @as(f64, @floatFromInt(k)) - reach + 1 - frac;
                const x = std.math.pi * cutoff * t;
                const sinc = if (@abs(x) < 1e-9) 1.0 else @sin(x) / x;
                const window = 0.5 + 0.5 * @cos(std.math.pi * t / reach);
                const v = sinc * window;
                w.* = @floatCast(v);
                sum += v;
            }
            for (row) |*w| w.* = @floatCast(w.* / sum);
        }
        var r: Resampler = .{ .gpa = gpa, .step = step, .half = half, .table = table };
        errdefer r.deinit();
        // Silence before the first sample, for the filter to reach back into.
        try r.held.appendNTimes(gpa, 0, half);
        return r;
    }

    pub fn deinit(r: *Resampler) void {
        r.gpa.free(r.table);
        r.held.deinit(r.gpa);
    }

    /// Takes `in` and appends to `out` every output sample it completes.
    pub fn feed(r: *Resampler, in: []const f32, out: *std.ArrayList(f32)) !void {
        if (r.step == 1) return out.appendSlice(r.gpa, in);
        try r.held.appendSlice(r.gpa, in);
        const taps = 2 * r.half;
        try out.ensureUnusedCapacity(r.gpa, @as(usize, @intFromFloat(@as(f64, @floatFromInt(in.len)) / r.step)) + 2);
        while (true) {
            const next = r.place();
            // `held` begins `half` samples of silence before the input does.
            const whole: usize = @intCast(next.whole + r.half - r.gone);
            if (whole + r.half >= r.held.items.len) break;
            const weights = r.table[next.phase * taps ..][0..taps];
            const window = r.held.items[whole + 1 - r.half ..][0..taps];
            var sum: f32 = 0;
            for (weights, window) |w, x| sum += w * x;
            out.appendAssumeCapacity(sum);
            r.made += 1;
        }
        // What no later output sample reaches back to is let go.
        const done: usize = @intCast((r.place().whole + 1) -| r.gone);
        if (done > 0 and done <= r.held.items.len) {
            r.held.replaceRangeAssumeCapacity(0, done, &.{});
            r.gone += done;
        }
    }

    /// Where the next output sample falls: the input sample at or before
    /// it, and which of the tabulated places between that one and the next.
    fn place(r: *const Resampler) struct { whole: u64, phase: usize } {
        const at = @as(f64, @floatFromInt(r.made)) * r.step;
        const whole = @floor(at);
        return .{ .whole = @intFromFloat(whole), .phase = @min(phases - 1, @as(usize, @intFromFloat((at - whole) * phases))) };
    }
};

const testing = std.testing;

fn tone(gpa: std.mem.Allocator, rate: f64, hz: f64, n: usize) ![]f32 {
    const out = try gpa.alloc(f32, n);
    for (out, 0..) |*s, i| s.* = @floatCast(0.5 * @sin(2 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / rate));
    return out;
}

fn rms(samples: []const f32) f32 {
    var sum: f64 = 0;
    for (samples) |s| sum += @as(f64, s) * s;
    return @floatCast(@sqrt(sum / @as(f64, @floatFromInt(@max(1, samples.len)))));
}

test "a voice's tone comes through at 16 kHz; what 16 kHz cannot hold does not" {
    const gpa = testing.allocator;
    for ([_]f64{ 48000, 44100 }) |rate| {
        const n: usize = @intFromFloat(rate);
        var out: std.ArrayList(f32) = .empty;
        defer out.deinit(gpa);
        {
            var r = try Resampler.init(gpa, rate);
            defer r.deinit();
            const voice = try tone(gpa, rate, 1000, n);
            defer gpa.free(voice);
            try r.feed(voice, &out);
        }
        // A second in, a second out, as loud as it was.
        try testing.expect(out.items.len > out_rate - 64 and out.items.len <= out_rate);
        try testing.expectApproxEqAbs(@as(f32, 0.5 / @sqrt(2.0)), rms(out.items[400..15000]), 0.01);
        // And still 1 kHz: sixteen samples a cycle.
        try testing.expectApproxEqAbs(out.items[4000], out.items[4016], 0.01);

        out.clearRetainingCapacity();
        var r = try Resampler.init(gpa, rate);
        defer r.deinit();
        const hiss = try tone(gpa, rate, 12000, n);
        defer gpa.free(hiss);
        try r.feed(hiss, &out);
        try testing.expect(rms(out.items[400..15000]) < 0.01);
    }
}

test "pieces of any size give what the whole gives" {
    const gpa = testing.allocator;
    const voice = try tone(gpa, 44100, 440, 20000);
    defer gpa.free(voice);
    var whole: std.ArrayList(f32) = .empty;
    defer whole.deinit(gpa);
    var a = try Resampler.init(gpa, 44100);
    defer a.deinit();
    try a.feed(voice, &whole);

    var pieces: std.ArrayList(f32) = .empty;
    defer pieces.deinit(gpa);
    var b = try Resampler.init(gpa, 44100);
    defer b.deinit();
    var at: usize = 0;
    var size: usize = 1;
    while (at < voice.len) : (size = size * 3 % 701 + 1) {
        const n = @min(size, voice.len - at);
        try b.feed(voice[at..][0..n], &pieces);
        at += n;
    }
    try testing.expectEqual(whole.items.len, pieces.items.len);
    for (whole.items, pieces.items) |x, y| try testing.expectApproxEqAbs(x, y, 1e-6);
}

test "16 kHz passes through" {
    const gpa = testing.allocator;
    var r = try Resampler.init(gpa, 16000);
    defer r.deinit();
    var out: std.ArrayList(f32) = .empty;
    defer out.deinit(gpa);
    try r.feed(&.{ 0.1, -0.2, 0.3 }, &out);
    try testing.expectEqualSlices(f32, &.{ 0.1, -0.2, 0.3 }, out.items);
}
