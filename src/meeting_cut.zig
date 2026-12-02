//! Cutting a stream of sound into pieces to transcribe: once a piece is a
//! few seconds long it ends in the middle of its next short pause; a
//! shorter one ends at a long pause, so a short answer is written when it is
//! given; and none is longer than `max_ms`, cut then where it is quietest.
//! Silence is never sent to the model at all.
const std = @import("std");

pub const sample_rate = 16000;
/// Sound is judged 20 ms at a time.
const frame = sample_rate / 50;

pub const Limits = struct {
    /// Once a piece is this long, a pause of `soft_pause_ms` ends it.
    soft_ms: u32 = 4_000,
    soft_pause_ms: u32 = 500,
    /// And once it is this long, a shorter one does.
    firm_ms: u32 = 8_000,
    firm_pause_ms: u32 = 300,
    /// The longest piece. Short pieces keep one speaker's words apart from
    /// the next one's, and are written while they are still being talked about.
    max_ms: u32 = 12_000,
    /// At `max_ms` the cut goes where the last this much was quietest.
    max_search_ms: u32 = 2_000,
    /// A pause this long ends a piece of any length: the turn is over.
    turn_pause_ms: u32 = 1500,
    /// Silence kept before a piece's first sound.
    lead_ms: u32 = 200,
    /// Less sound than this in a piece is a click, not a word.
    min_voiced_ms: u32 = 120,
    /// The quietest a frame can be and count as sound: -50 dBFS.
    floor: f32 = 0.00316,
};

/// A stretch of one stream to transcribe. `samples` is the taker's.
pub const Piece = struct {
    /// When its first and its last sound were, from the stream's start.
    start_ms: u64,
    end_ms: u64,
    /// Where `samples[0]` is in the stream, in samples.
    at: u64 = 0,
    samples: []f32,
};

pub const Segmenter = struct {
    limits: Limits = .{},
    /// The piece being heard: silence kept as its lead, then its sound.
    buf: std.ArrayList(f32) = .empty,
    /// Where `buf[0]` is in the stream, in samples.
    origin: u64 = 0,
    /// How much of `buf` has been judged: whole frames.
    scanned: usize = 0,
    /// Samples of sound in the piece, and where in `buf` its first frame
    /// of sound begins and its last one ends.
    voiced: usize = 0,
    first: usize = 0,
    last: usize = 0,
    /// Silent samples since the last sound.
    quiet: usize = 0,
    /// The room's own noise, as mean square: the quietest frame lately.
    noise: f32 = std.math.inf(f32),

    pub fn deinit(s: *Segmenter, gpa: std.mem.Allocator) void {
        s.buf.deinit(gpa);
    }

    /// Samples taken so far, the skipped ones counted.
    pub fn position(s: *const Segmenter) u64 {
        return s.origin + s.buf.items.len;
    }

    /// Takes the stream's next samples; pieces that close go on `out`.
    pub fn feed(s: *Segmenter, gpa: std.mem.Allocator, samples: []const f32, out: *std.ArrayList(Piece)) !void {
        try s.buf.appendSlice(gpa, samples);
        const l = s.limits;
        while (s.scanned + frame <= s.buf.items.len) {
            if (s.sound(s.buf.items[s.scanned..][0..frame])) {
                if (s.voiced == 0) s.first = s.scanned;
                s.voiced += frame;
                s.last = s.scanned + frame;
                s.quiet = 0;
            } else s.quiet += frame;
            s.scanned += frame;

            if (s.voiced == 0) {
                // Nothing said yet: only the lead is kept.
                const lead = samplesIn(l.lead_ms);
                if (s.scanned > lead) s.drop(s.scanned - lead);
                continue;
            }
            const pause = samplesIn(if (s.scanned >= samplesIn(l.firm_ms)) l.firm_pause_ms else if (s.scanned >= samplesIn(l.soft_ms)) l.soft_pause_ms else l.turn_pause_ms);
            if (s.quiet >= pause) {
                // In the middle of the pause: each side keeps some silence.
                try s.cut(gpa, s.scanned - s.quiet / 2 / frame * frame, out);
            } else if (s.scanned >= samplesIn(l.max_ms)) {
                try s.cut(gpa, s.quietest(), out);
            }
        }
    }

    /// The stream stopped for `n` samples (the Mac's sound arrives only
    /// while something plays): what was being heard ends, and time moves on.
    pub fn gap(s: *Segmenter, gpa: std.mem.Allocator, n: u64, out: *std.ArrayList(Piece)) !void {
        try s.flush(gpa, out);
        s.origin += n;
    }

    /// The stream is over: the piece being heard, if it has sound, closes.
    pub fn flush(s: *Segmenter, gpa: std.mem.Allocator, out: *std.ArrayList(Piece)) !void {
        const tail = samplesIn(s.limits.firm_pause_ms);
        if (s.voiced > 0) try s.cut(gpa, @min(s.buf.items.len, s.last + tail), out);
        s.drop(s.buf.items.len);
    }

    /// Whether a frame holds sound: above the floor, and well above the
    /// room's noise, which is followed down at once and up slowly.
    fn sound(s: *Segmenter, samples: []const f32) bool {
        var sum: f32 = 0;
        for (samples) |x| sum += x * x;
        const e = sum / frame;
        const floor = s.limits.floor * s.limits.floor;
        const is = e >= floor and e >= s.noise * 6.25;
        // The noise doubles in seven seconds of nothing quieter; four times
        // as slowly while there is sound, more likely a voice than a louder room.
        const rise: f32 = if (is) 1.0005 else 1.002;
        s.noise = if (e < s.noise) e else @min(e, @max(s.noise * rise, floor / 100));
        return is;
    }

    /// Where the last `max_search_ms` judged were quietest for a fifth of a
    /// second: the middle of that, to cut a piece that has no pause in it.
    fn quietest(s: *const Segmenter) usize {
        const span = 10 * frame;
        const from = s.scanned -| samplesIn(s.limits.max_search_ms);
        if (from + span > s.scanned or from < s.first + frame) return s.scanned;
        var best = s.scanned;
        var least = std.math.inf(f32);
        var at = from;
        while (at + span <= s.scanned) : (at += frame) {
            var sum: f32 = 0;
            for (s.buf.items[at..][0..span]) |x| sum += x * x;
            if (sum <= least) {
                least = sum;
                best = at + span / 2;
            }
        }
        return best;
    }

    /// Closes the piece at `at` in `buf`; what follows starts the next, and
    /// is judged again from its beginning.
    fn cut(s: *Segmenter, gpa: std.mem.Allocator, at: usize, out: *std.ArrayList(Piece)) !void {
        if (s.voiced >= samplesIn(s.limits.min_voiced_ms)) {
            const samples = try gpa.dupe(f32, s.buf.items[0..at]);
            errdefer gpa.free(samples);
            try out.append(gpa, .{
                .start_ms = (s.origin + s.first) * 1000 / sample_rate,
                .end_ms = (s.origin + @min(s.last, at)) * 1000 / sample_rate,
                .at = s.origin,
                .samples = samples,
            });
        }
        s.drop(at);
        s.scanned = 0;
        s.voiced = 0;
        s.quiet = 0;
    }

    fn drop(s: *Segmenter, n: usize) void {
        s.buf.replaceRangeAssumeCapacity(0, n, &.{});
        s.origin += n;
        s.scanned -|= n;
    }
};

pub fn samplesIn(ms: u32) usize {
    return @as(usize, ms) * sample_rate / 1000;
}

const testing = std.testing;

/// Appends `ms` of a voice (a steady tone) or of quiet (`level` 0, or a hum).
pub fn say(list: *std.ArrayList(f32), ms: u32, level: f32) !void {
    const start = list.items.len;
    try list.appendNTimes(testing.allocator, 0, samplesIn(ms));
    for (list.items[start..], start..) |*x, i| x.* = if (i % 2 == 0) level else -level;
}

pub fn free(pieces: *std.ArrayList(Piece)) void {
    for (pieces.items) |p| testing.allocator.free(p.samples);
    pieces.deinit(testing.allocator);
}

test "a short answer is a piece of its own once a long pause follows it" {
    const gpa = testing.allocator;
    var heard: std.ArrayList(f32) = .empty;
    defer heard.deinit(gpa);
    try say(&heard, 300, 0);
    try say(&heard, 1000, 0.1);
    try say(&heard, 1400, 0);
    var s: Segmenter = .{};
    defer s.deinit(gpa);
    var out: std.ArrayList(Piece) = .empty;
    defer free(&out);
    try s.feed(gpa, heard.items, &out);
    // Not yet: the pause could still be a breath.
    try testing.expectEqual(@as(usize, 0), out.items.len);
    heard.clearRetainingCapacity();
    try say(&heard, 600, 0);
    try s.feed(gpa, heard.items, &out);
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expectEqual(@as(u64, 300), out.items[0].start_ms);
    try testing.expectEqual(@as(u64, 1300), out.items[0].end_ms);
    // 200 ms of lead, the second of sound, and half the pause (to a frame).
    try testing.expectEqual(samplesIn(200 + 1000 + 760), out.items[0].samples.len);
    try testing.expectEqual(@as(u64, samplesIn(3300)), s.position());
}

test "after 4 s a 500 ms pause cuts, in its middle; after 8 s a 300 ms one does" {
    const gpa = testing.allocator;
    var heard: std.ArrayList(f32) = .empty;
    defer heard.deinit(gpa);
    try say(&heard, 200, 0);
    try say(&heard, 2500, 0.1);
    try say(&heard, 500, 0); // too early to cut at
    try say(&heard, 2000, 0.1);
    try say(&heard, 500, 0); // here
    try say(&heard, 5000, 0.1);
    try say(&heard, 300, 0); // 5.5 s into the piece: 300 ms is not enough yet
    try say(&heard, 3000, 0.1);
    try say(&heard, 300, 0); // 8.8 s into it: now it is
    try say(&heard, 500, 0.1);
    var s: Segmenter = .{};
    defer s.deinit(gpa);
    var out: std.ArrayList(Piece) = .empty;
    defer free(&out);
    // In buffers the size the microphone's are.
    var at: usize = 0;
    while (at < heard.items.len) : (at += 1024) try s.feed(gpa, heard.items[at..@min(at + 1024, heard.items.len)], &out);
    try testing.expectEqual(@as(usize, 2), out.items.len);
    try testing.expectEqual(@as(u64, 200), out.items[0].start_ms);
    try testing.expectEqual(@as(u64, 5200), out.items[0].end_ms);
    try testing.expectEqual(@as(u64, 0), out.items[0].at);
    try testing.expectEqual(samplesIn(5460), out.items[0].samples.len);
    // The next begins with the pause's other half.
    // (less what is more than the lead kept before a piece's first sound)
    try testing.expectEqual(@as(u64, samplesIn(5500)), out.items[1].at);
    try testing.expectEqual(@as(u64, 5700), out.items[1].start_ms);
    try testing.expectEqual(@as(u64, 14_000), out.items[1].end_ms);
    try testing.expectEqual(samplesIn(14_160 - 5500), out.items[1].samples.len);
    try s.flush(gpa, &out);
    try testing.expectEqual(@as(usize, 3), out.items.len);
    try testing.expectEqual(@as(u64, 14_300), out.items[2].start_ms);
    try testing.expectEqual(@as(u64, 14_800), out.items[2].end_ms);
}

test "no piece is longer than twelve seconds, a long one is cut where it is quietest, and silence is never one" {
    const gpa = testing.allocator;
    var heard: std.ArrayList(f32) = .empty;
    defer heard.deinit(gpa);
    try say(&heard, 100, 0);
    try say(&heard, 125_000, 0.1);
    var s: Segmenter = .{};
    defer s.deinit(gpa);
    var out: std.ArrayList(Piece) = .empty;
    defer free(&out);
    try s.feed(gpa, heard.items, &out);
    // A steady voice is as quiet at one place as another: the cut is as late as it can be.
    try testing.expectEqual(@as(usize, 10), out.items.len);
    for (out.items, 0..) |p, i| {
        try testing.expectEqual(samplesIn(11_900), p.samples.len);
        try testing.expectEqual(@as(u64, i * samplesIn(11_900)), p.at);
    }
    try s.flush(gpa, &out);
    try testing.expectEqual(@as(usize, 11), out.items.len);
    try testing.expectEqual(@as(u64, 119_000), out.items[10].start_ms);
    free(&out);
    out = .empty;

    // Ten seconds of a voice, a breath a second before the limit, and more voice:
    // the cut is in the breath.
    heard.clearRetainingCapacity();
    try say(&heard, 100, 0);
    try say(&heard, 10_900, 0.1);
    try say(&heard, 200, 0.004);
    try say(&heard, 4000, 0.1);
    var breath: Segmenter = .{};
    defer breath.deinit(gpa);
    try breath.feed(gpa, heard.items, &out);
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expectEqual(samplesIn(11_100), out.items[0].samples.len);
    free(&out);
    out = .empty;

    // A minute of nothing, a click, and more nothing: no piece, no memory.
    heard.clearRetainingCapacity();
    try say(&heard, 60_000, 0);
    try say(&heard, 40, 0.3);
    try say(&heard, 5000, 0);
    var quiet: Segmenter = .{};
    defer quiet.deinit(gpa);
    try quiet.feed(gpa, heard.items, &out);
    try quiet.flush(gpa, &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);
    try testing.expectEqual(@as(usize, 0), quiet.buf.items.len);
    try testing.expectEqual(@as(u64, samplesIn(65_040)), quiet.position());
}

test "pauses are found under a room's hum" {
    const gpa = testing.allocator;
    var heard: std.ArrayList(f32) = .empty;
    defer heard.deinit(gpa);
    // -45 dBFS of hum throughout: above the floor, well under the voice.
    try say(&heard, 1000, 0.0056);
    try say(&heard, 2000, 0.1);
    try say(&heard, 2000, 0.0056);
    try say(&heard, 1000, 0.1);
    try say(&heard, 2000, 0.0056);
    var s: Segmenter = .{};
    defer s.deinit(gpa);
    var out: std.ArrayList(Piece) = .empty;
    defer free(&out);
    try s.feed(gpa, heard.items, &out);
    try testing.expectEqual(@as(usize, 2), out.items.len);
    try testing.expectEqual(@as(u64, 1000), out.items[0].start_ms);
    try testing.expectEqual(@as(u64, 3000), out.items[0].end_ms);
    try testing.expectEqual(@as(u64, 5000), out.items[1].start_ms);
}
