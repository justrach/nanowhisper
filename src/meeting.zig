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
//! which pieces the engine has, and the turns that came back. Your side is
//! kept apart from theirs coming out of the speakers (meeting_echo.zig): a
//! piece of the microphone that is all them is never transcribed, and your
//! words wait for theirs, so that a sentence of theirs the microphone heard
//! too can be taken out of yours.
const std = @import("std");
const engine_mod = @import("engine.zig");
const text = @import("text.zig");
const store_mod = @import("meeting_store.zig");

pub const Speaker = store_mod.Speaker;
pub const Turn = store_mod.Turn;
pub const Store = store_mod.Store;
pub const Manifest = store_mod.Manifest;

const cut_mod = @import("meeting_cut.zig");
const echo = @import("meeting_echo.zig");
const words_mod = @import("meeting_words.zig");

pub const sample_rate = cut_mod.sample_rate;
/// `meetings replay` sets this: what each piece of yours was judged to be, on stderr.
pub var trace = false;
pub const Limits = cut_mod.Limits;
pub const Piece = cut_mod.Piece;
pub const Segmenter = cut_mod.Segmenter;
const samplesIn = cut_mod.samplesIn;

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
    /// How loud each stream has been, to tell your voice from theirs in the room.
    heard: echo.Envelope = .{},
    /// Your pieces, waiting for the other side's sound around them to be in.
    held: std.ArrayList(Piece) = .empty,
    /// Your words, waiting for the other side's words around them.
    said: std.ArrayList(Said) = .empty,
    /// What the other side said, for comparing yours with. Texts owned.
    theirs: std.ArrayList(Said) = .empty,
    /// Pieces of the microphone that were the other side and nothing else.
    echoes: u32 = 0,

    /// Set on the number of every piece queued, so the app can tell a
    /// meeting's answers from a dictation's.
    pub const id_bit: u64 = 1 << 63;

    /// A stream may trail the clock by this much before the difference is
    /// counted as time in which it did not run.
    const slack_ms = 500;

    /// The other side's sound must be in this far past a piece of yours
    /// before it is judged, and their words this far around yours before
    /// yours are written; a stream this far behind the other is not running.
    const hold_ms = 700;
    const near_ms = 1500;
    const stalled_ms = 5000;
    /// As many words in a row, the same as theirs, are theirs.
    const echo_run = 4;

    const Waiting = struct { id: u64, speaker: Speaker, start_ms: u64, end_ms: u64, remote: bool = false, undecided: bool = false };
    const Said = struct { start_ms: u64, end_ms: u64, text: []u8, undecided: bool = false };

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
        for (s.held.items) |p| s.gpa.free(p.samples);
        s.held.deinit(s.gpa);
        for (s.said.items) |x| s.gpa.free(x.text);
        s.said.deinit(s.gpa);
        for (s.theirs.items) |x| s.gpa.free(x.text);
        s.theirs.deinit(s.gpa);
        s.heard.deinit(s.gpa);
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
        (if (speaker == .you) &s.heard.mic else &s.heard.sys).feed(s.gpa, seg.position(), samples) catch {};
        seg.feed(s.gpa, samples, &s.closed) catch {};
        s.queue(speaker);
        s.settle();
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
        s.settle();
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
        defer s.settle();
        if (r.failed) return true;
        const tidy = text.tidy(s.gpa, r.text) catch return true;
        defer s.gpa.free(tidy);
        const list = text.parseReplacements(s.gpa, s.replacements) catch &.{};
        defer s.gpa.free(list);
        const words = text.replace(s.gpa, tidy, list) catch return true;
        if (words.len == 0) {
            s.gpa.free(words);
            return true;
        }
        const it: Said = .{ .start_ms = w.start_ms, .end_ms = w.end_ms, .text = words, .undecided = w.undecided };
        if (w.speaker == .you and w.remote) {
            // The other side was speaking meanwhile: your words wait for theirs.
            s.said.append(s.gpa, it) catch s.gpa.free(words);
            return true;
        }
        s.write(w.speaker, it);
        if (w.speaker == .them) s.theirs.append(s.gpa, it) catch s.gpa.free(words) else s.gpa.free(words);
        return true;
    }

    fn write(s: *Session, speaker: Speaker, it: Said) void {
        s.store.append(s.manifest.id, .{ .start_ms = it.start_ms, .end_ms = it.end_ms, .speaker = speaker, .text = it.text }) catch return;
        s.turns += 1;
    }

    /// Whether the meeting is over and every piece has been answered. The
    /// first time it is, the manifest is written as done.
    pub fn finished(s: *Session) bool {
        if (!s.ended or s.waiting.items.len > 0 or s.held.items.len > 0 or s.said.items.len > 0) return false;
        if (s.manifest.state != .done) {
            s.manifest.state = .done;
            s.store.save(s.manifest) catch {};
        }
        return true;
    }

    /// The pieces that closed: theirs go to the engine, which owns their
    /// samples; yours wait to be judged (`settle`).
    fn queue(s: *Session, speaker: Speaker) void {
        for (s.closed.items) |p| {
            if (speaker == .you) s.held.append(s.gpa, p) catch s.gpa.free(p.samples) else s.send(.{ .id = 0, .speaker = .them, .start_ms = p.start_ms, .end_ms = p.end_ms }, p.samples);
        }
        s.closed.clearRetainingCapacity();
    }

    fn send(s: *Session, waiting: Waiting, samples: []f32) void {
        var w = waiting;
        w.id = id_bit | s.next;
        s.waiting.append(s.gpa, w) catch return s.gpa.free(samples);
        s.next += 1;
        s.engine.transcribe(w.id, samples);
    }

    fn ms(samples: u64) u64 {
        return samples * 1000 / sample_rate;
    }

    /// Whether the other side's stream has got `past_ms` (or the meeting is
    /// over, or that stream is not running at all).
    fn theyReached(s: *const Session, past_ms: u64) bool {
        const mine = ms(s.streams[0].position());
        const their = ms(s.streams[1].position());
        return s.ended or their >= past_ms or (mine >= past_ms and their + stalled_ms < mine);
    }

    /// What can now be decided. Your pieces whose surroundings the other
    /// side's sound has reached are judged (`consider`). Your
    /// words the other side's words have caught up with are written, less
    /// any sentence of theirs among them.
    fn settle(s: *Session) void {
        var i: usize = 0;
        while (i < s.held.items.len) {
            const p = s.held.items[i];
            if (!(ms(s.streams[0].position()) >= p.end_ms + hold_ms or s.ended) or !s.theyReached(p.end_ms + hold_ms)) {
                i += 1;
                continue;
            }
            _ = s.held.orderedRemove(i);
            s.consider(p);
        }

        i = 0;
        while (i < s.said.items.len) {
            const mine = s.said.items[i];
            if (!s.theirsWritten(mine.end_ms + near_ms)) {
                i += 1;
                continue;
            }
            _ = s.said.orderedRemove(i);
            defer s.gpa.free(mine.text);
            var around: std.ArrayList(u8) = .empty;
            defer around.deinit(s.gpa);
            for (s.theirs.items) |t| {
                if (t.end_ms + near_ms < mine.start_ms or t.start_ms > mine.end_ms + near_ms) continue;
                around.print(s.gpa, "{s} ", .{t.text}) catch {};
            }
            if (around.items.len == 0) {
                s.write(.you, mine);
                continue;
            }
            // Their sentences among your words go; what is left is yours if it is
            // more than a word or two, and not mostly their words still.
            const left = words_mod.withoutTheirs(s.gpa, mine.text, around.items, echo_run) catch continue;
            defer s.gpa.free(left);
            const tidy = text.tidy(s.gpa, left) catch continue;
            defer s.gpa.free(tidy);
            const before = words_mod.count(s.gpa, mine.text) catch 0;
            const after = words_mod.count(s.gpa, tidy) catch 0;
            const share = words_mod.overlap(s.gpa, tidy, around.items) catch 0;
            if (trace) std.debug.print("  yours {d}-{d} ms heard as \"{s}\": {d} of {d} words left, {d:.2} of them theirs too, undecided {}\n", .{ mine.start_ms, mine.end_ms, mine.text, after, before, share, mine.undecided });
            if (after == 0 or (after < before and after < 3) or (mine.undecided and share >= 0.6)) {
                s.echoes += 1;
                continue;
            }
            s.write(.you, .{ .start_ms = mine.start_ms, .end_ms = mine.end_ms, .text = tidy });
        }
    }

    /// One piece of yours: cut where the other side starts or stops
    /// speaking, and each part judged. A part that is all theirs is dropped;
    /// the others go to the engine.
    fn consider(s: *Session, p: Piece) void {
        defer s.gpa.free(p.samples);
        // Frames are counted from the stream's start, the piece's samples from its own.
        const skip: usize = @intCast((echo.frame - p.at % echo.frame) % echo.frame);
        const first: usize = @intCast((p.at + skip) / echo.frame);
        const frames = (p.samples.len -| skip) / echo.frame;
        var cuts: std.ArrayList(usize) = .empty;
        defer cuts.deinit(s.gpa);
        s.heard.turns(s.gpa, first, first + frames, &cuts) catch {};
        cuts.append(s.gpa, first + frames) catch return;
        var from = first;
        var done: usize = 0;
        for (cuts.items, 0..) |to, n| {
            defer from = to;
            const stop = if (n + 1 == cuts.items.len) p.samples.len else skip + (to - first) * echo.frame;
            defer done = stop;
            const j = s.heard.judge(s.gpa, from, to) catch echo.Judged{ .verdict = .local };
            const start_ms = @max(p.start_ms, ms(p.at + done));
            const end_ms = @min(p.end_ms, ms(p.at + stop));
            if (trace) std.debug.print("  yours {d}-{d} ms: {s} (sound in {d} frames, yours {d}, most in a second {d}, theirs playing in {d})\n", .{ start_ms, end_ms, @tagName(j.verdict), j.active, j.local, j.burst, j.remote });
            if (j.verdict == .bleed or end_ms <= start_ms or j.active == 0) {
                if (j.verdict == .bleed) s.echoes += 1;
                continue;
            }
            const part = s.gpa.dupe(f32, p.samples[done..stop]) catch continue;
            s.send(.{ .id = 0, .speaker = .you, .start_ms = start_ms, .end_ms = end_ms, .remote = j.remote > 0, .undecided = j.verdict == .undecided }, part);
        }
    }

    /// Whether everything the other side said before `upto_ms` is written:
    /// none of it is still with the engine, or still being said.
    fn theirsWritten(s: *const Session, upto_ms: u64) bool {
        for (s.waiting.items) |w| if (w.speaker == .them and w.start_ms < upto_ms) return false;
        if (s.ended) return true;
        if (!s.theyReached(upto_ms)) return false;
        const seg = &s.streams[1];
        return seg.voiced == 0 or ms(seg.origin + seg.first) >= upto_ms;
    }
};

const testing = std.testing;
const say = cut_mod.say;
const free = cut_mod.free;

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
