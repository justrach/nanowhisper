//! A meeting as it is recorded: two streams of sound (the microphone is
//! You, the Mac's own sound is Them), each cut into pieces at its pauses,
//! each piece transcribed on the engine's thread as it closes and written
//! to the meeting's transcript as a turn.
//!
//! `Segmenter` does the cutting: once a piece is 10 s long it
//! ends in the middle of the next 400 ms pause; after 18 s, of the next
//! 300 ms one; at 120 s wherever it is, since the model takes no more in
//! one go. A shorter piece ends at a pause of a second and a half, so a
//! short answer is written when it is given, and silence is never sent to
//! the model at all. `Session` owns one meeting: what the streams are fed,
//! which pieces the engine has, and the turns that came back.
const std = @import("std");
const engine_mod = @import("engine.zig");
const text = @import("text.zig");
const store_mod = @import("meeting_store.zig");

pub const Speaker = store_mod.Speaker;
pub const Turn = store_mod.Turn;
pub const Store = store_mod.Store;
pub const Manifest = store_mod.Manifest;

pub const sample_rate = 16000;
/// Sound is judged 20 ms at a time.
const frame = sample_rate / 50;

pub const Limits = struct {
    /// Once a piece is this long, a pause of `soft_pause_ms` ends it.
    soft_ms: u32 = 10_000,
    soft_pause_ms: u32 = 400,
    /// And once it is this long, a shorter one does.
    firm_ms: u32 = 18_000,
    firm_pause_ms: u32 = 300,
    /// The longest piece: the model's limit, less a margin.
    max_ms: u32 = 120_000,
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
                try s.cut(gpa, s.scanned - s.quiet / 2, out);
            } else if (s.scanned >= samplesIn(l.max_ms)) {
                try s.cut(gpa, s.scanned, out);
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

    /// Closes the piece at `at` in `buf`; what follows starts the next.
    fn cut(s: *Segmenter, gpa: std.mem.Allocator, at: usize, out: *std.ArrayList(Piece)) !void {
        if (s.voiced >= samplesIn(s.limits.min_voiced_ms)) {
            const samples = try gpa.dupe(f32, s.buf.items[0..at]);
            errdefer gpa.free(samples);
            try out.append(gpa, .{
                .start_ms = (s.origin + s.first) * 1000 / sample_rate,
                .end_ms = (s.origin + @min(s.last, at)) * 1000 / sample_rate,
                .samples = samples,
            });
        }
        s.drop(at);
        s.voiced = 0;
        s.quiet = 0;
    }

    fn drop(s: *Segmenter, n: usize) void {
        s.buf.replaceRangeAssumeCapacity(0, n, &.{});
        s.origin += n;
        s.scanned -|= n;
    }
};

fn samplesIn(ms: u32) usize {
    return @as(usize, ms) * sample_rate / 1000;
}

/// One meeting being recorded. Everything here runs on the main thread;
/// the engine's thread only does the transcribing. `gpa` must be the
/// engine's own: a piece's samples pass to it.
pub const Session = struct {
    gpa: std.mem.Allocator,
    store: *Store,
    engine: *engine_mod.Engine,
    /// The meeting's manifest; its strings are owned here.
    manifest: Manifest,
    /// You, then Them.
    streams: [2]Segmenter = .{ .{}, .{} },
    /// Pieces the engine has, by the number each was queued under.
    waiting: std.ArrayList(Waiting) = .empty,
    next: u64 = 1,
    /// "heard => written" lines, as in Settings. Not owned.
    replacements: []const u8 = "",
    /// Turns written so far.
    turns: u32 = 0,
    /// The streams are over; what the engine still has is all there is.
    ended: bool = false,
    closed: std.ArrayList(Piece) = .empty,

    /// Set on the number of every piece queued, so the app can tell a
    /// meeting's answers from a dictation's.
    pub const id_bit: u64 = 1 << 63;

    /// A stream may trail the clock by this much before the difference is
    /// counted as time in which it did not run.
    const slack_ms = 500;

    const Waiting = struct { id: u64, speaker: Speaker, start_ms: u64, end_ms: u64 };

    /// Begins a meeting at `now`: its folder and its manifest.
    pub fn begin(gpa: std.mem.Allocator, store: *Store, engine: *engine_mod.Engine, now: i64, title: []const u8) !Session {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var m = try store.create(arena.allocator(), now, title);
        m.id = try gpa.dupe(u8, m.id);
        errdefer gpa.free(m.id);
        m.title = try gpa.dupe(u8, m.title);
        return .{ .gpa = gpa, .store = store, .engine = engine, .manifest = m };
    }

    pub fn deinit(s: *Session) void {
        for (&s.streams) |*seg| seg.deinit(s.gpa);
        for (s.closed.items) |p| s.gpa.free(p.samples);
        s.closed.deinit(s.gpa);
        s.waiting.deinit(s.gpa);
        s.gpa.free(s.manifest.id);
        s.gpa.free(s.manifest.title);
    }

    /// Sound heard from `speaker`, `elapsed_ms` into the meeting as it ends.
    /// A stream that has fallen behind the clock did not run for a while:
    /// the time is skipped, so its turns stay where they were said.
    pub fn feed(s: *Session, speaker: Speaker, samples: []const f32, elapsed_ms: u64) void {
        if (s.ended or samples.len == 0) return;
        const seg = &s.streams[@backingInt(speaker)];
        const began = (elapsed_ms * sample_rate / 1000) -| samples.len;
        const at = seg.position();
        const slack = slack_ms * sample_rate / 1000;
        // Between pieces at once; in the middle of one only when far behind.
        if (at + slack < began and (seg.voiced == 0 or at + 10 * slack < began)) seg.gap(s.gpa, began - at, &s.closed) catch {};
        seg.feed(s.gpa, samples, &s.closed) catch {};
        s.queue(speaker);
    }

    /// The recording stopped `elapsed_ms` in: what each stream was in the
    /// middle of closes, and the manifest says the last pieces are being
    /// written.
    pub fn end(s: *Session, now: i64, elapsed_ms: u64) void {
        if (s.ended) return;
        for (&s.streams, 0..) |*seg, i| {
            seg.flush(s.gpa, &s.closed) catch {};
            s.queue(@fromBackingInt(@intCast(i)));
        }
        s.ended = true;
        s.manifest.ended = now;
        s.manifest.duration_ms = elapsed_ms;
        s.manifest.state = .finishing;
        if (!s.finished()) s.store.save(s.manifest) catch {};
    }

    /// An answer from the engine. True when it was one of this meeting's
    /// pieces (and so not a dictation); its words, if any, are now a turn.
    pub fn wrote(s: *Session, r: engine_mod.Result) bool {
        const w = for (s.waiting.items, 0..) |x, i| {
            if (x.id == r.id) break s.waiting.orderedRemove(i);
        } else return false;
        if (r.failed) return true;
        const tidy = text.tidy(s.gpa, r.text) catch return true;
        defer s.gpa.free(tidy);
        const list = text.parseReplacements(s.gpa, s.replacements) catch &.{};
        defer s.gpa.free(list);
        const words = text.replace(s.gpa, tidy, list) catch return true;
        defer s.gpa.free(words);
        if (words.len == 0) return true;
        s.store.append(s.manifest.id, .{ .start_ms = w.start_ms, .end_ms = w.end_ms, .speaker = w.speaker, .text = words }) catch return true;
        s.turns += 1;
        return true;
    }

    /// Whether the meeting is over and every piece has been answered. The
    /// first time it is, the manifest is written as done.
    pub fn finished(s: *Session) bool {
        if (!s.ended or s.waiting.items.len > 0) return false;
        if (s.manifest.state != .done) {
            s.manifest.state = .done;
            s.store.save(s.manifest) catch {};
        }
        return true;
    }

    /// Hands the pieces that closed to the engine, which owns their samples.
    fn queue(s: *Session, speaker: Speaker) void {
        for (s.closed.items) |p| {
            const id = id_bit | s.next;
            s.waiting.append(s.gpa, .{ .id = id, .speaker = speaker, .start_ms = p.start_ms, .end_ms = p.end_ms }) catch {
                s.gpa.free(p.samples);
                continue;
            };
            s.next += 1;
            s.engine.transcribe(id, p.samples);
        }
        s.closed.clearRetainingCapacity();
    }
};

const testing = std.testing;

/// Appends `ms` of a voice (a steady tone) or of quiet (`level` 0, or a hum).
fn say(list: *std.ArrayList(f32), ms: u32, level: f32) !void {
    const start = list.items.len;
    try list.appendNTimes(testing.allocator, 0, samplesIn(ms));
    for (list.items[start..], start..) |*x, i| x.* = if (i % 2 == 0) level else -level;
}

fn free(pieces: *std.ArrayList(Piece)) void {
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
    // 200 ms of lead, the second of sound, and half the pause.
    try testing.expectEqual(samplesIn(200 + 1000 + 750), out.items[0].samples.len);
    try testing.expectEqual(@as(u64, samplesIn(3300)), s.position());
}

test "after 10 s a 400 ms pause cuts, in its middle; after 18 s a 300 ms one does" {
    const gpa = testing.allocator;
    var heard: std.ArrayList(f32) = .empty;
    defer heard.deinit(gpa);
    try say(&heard, 200, 0);
    try say(&heard, 6000, 0.1);
    try say(&heard, 400, 0); // too early to cut at
    try say(&heard, 5000, 0.1);
    try say(&heard, 400, 0); // here
    try say(&heard, 12_000, 0.1);
    try say(&heard, 300, 0); // 12.2 s into the piece: 300 ms is not enough yet
    try say(&heard, 7000, 0.1);
    try say(&heard, 300, 0); // 19.5 s into it: now it is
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
    try testing.expectEqual(@as(u64, 11_600), out.items[0].end_ms);
    try testing.expectEqual(samplesIn(11_800), out.items[0].samples.len);
    // The next begins with the pause's other half.
    try testing.expectEqual(@as(u64, 12_000), out.items[1].start_ms);
    try testing.expectEqual(@as(u64, 31_300), out.items[1].end_ms);
    try testing.expectEqual(samplesIn(200 + 12_000 + 300 + 7000 + 150), out.items[1].samples.len);
    try s.flush(gpa, &out);
    try testing.expectEqual(@as(usize, 3), out.items.len);
    try testing.expectEqual(@as(u64, 31_600), out.items[2].start_ms);
    try testing.expectEqual(@as(u64, 32_100), out.items[2].end_ms);
}

test "no piece is longer than the model takes, and silence is never one" {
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
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expectEqual(samplesIn(120_000), out.items[0].samples.len);
    try s.flush(gpa, &out);
    try testing.expectEqual(@as(usize, 2), out.items.len);
    try testing.expectEqual(@as(u64, 120_000), out.items[1].start_ms);

    // A minute of nothing, a click, and more nothing: no piece, no memory.
    heard.clearRetainingCapacity();
    try say(&heard, 60_000, 0);
    try say(&heard, 40, 0.3);
    try say(&heard, 5000, 0);
    var quiet: Segmenter = .{};
    defer quiet.deinit(gpa);
    try quiet.feed(gpa, heard.items, &out);
    try quiet.flush(gpa, &out);
    try testing.expectEqual(@as(usize, 2), out.items.len);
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

/// A model that writes how long each piece was, or what a test tells it to.
const Fake = struct {
    io: std.Io,
    woken: std.Io.Semaphore = .{ .permits = 0 },
    say: ?[]const u8 = null,

    fn backend(x: *Fake) engine_mod.Backend {
        return .{ .ctx = x, .load = load, .transcribe = transcribe, .unload = unload };
    }
    fn load(_: *anyopaque, _: [:0]const u8) anyerror!void {}
    fn unload(_: *anyopaque) void {}
    fn transcribe(ctx: *anyopaque, gpa: std.mem.Allocator, samples: []const f32) anyerror![]u8 {
        const x: *Fake = @ptrCast(@alignCast(ctx));
        if (x.say) |words| return gpa.dupe(u8, words);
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
    try testing.expectEqualStrings("caught 1950 ms", turns[0].text);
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
