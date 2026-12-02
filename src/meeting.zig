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
//! too can be taken out of yours. Their side may first be told apart by
//! voice (meeting_voices.zig): a piece of theirs then comes back in parts,
//! one for each person who spoke in it, and each is written under its voice.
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
const voices = @import("meeting_voices.zig");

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
    /// Tells the other side's voices apart, when the app has it on. Not
    /// owned; it must use the same `gpa`.
    teller: ?*voices.Teller = null,
    /// Their pieces the teller has.
    sorting: std.ArrayList(Sorting) = .empty,
    /// The number each voice is written under: they count from one, in the
    /// order their words were first written.
    shown: [voices.Voices.max]u8 = @splat(0),
    speakers: u8 = 0,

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

    const Waiting = struct { id: u64, speaker: Speaker, start_ms: u64, end_ms: u64, remote: bool = false, undecided: bool = false, voice: ?u8 = null };
    const Said = struct { start_ms: u64, end_ms: u64, text: []u8, undecided: bool = false, voice: ?u8 = null };
    const Sorting = struct { id: u64, start_ms: u64, end_ms: u64, at: u64 };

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
        s.sorting.deinit(s.gpa);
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
        const it: Said = .{ .start_ms = w.start_ms, .end_ms = w.end_ms, .text = words, .undecided = w.undecided, .voice = w.voice };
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
        var turn: Turn = .{ .start_ms = it.start_ms, .end_ms = it.end_ms, .speaker = speaker, .text = it.text };
        if (it.voice) |v| {
            if (s.shown[v] == 0) {
                s.speakers += 1;
                s.shown[v] = s.speakers;
            }
            turn.voice = s.shown[v];
        }
        s.store.append(s.manifest.id, turn) catch return;
        s.turns += 1;
    }

    /// A piece of theirs back from the teller. True when it was this
    /// meeting's: each part goes to the engine, to be written under its
    /// voice. The answer stays the caller's.
    pub fn told(s: *Session, a: voices.Answer) bool {
        const p = for (s.sorting.items, 0..) |x, i| {
            if (x.id == a.id) break s.sorting.orderedRemove(i);
        } else return false;
        for (a.parts) |part| {
            const start_ms = @max(p.start_ms, ms(p.at + part.from));
            const end_ms = @min(p.end_ms, ms(p.at + part.to));
            if (end_ms <= start_ms) continue;
            const samples = s.gpa.dupe(f32, a.samples[part.from..part.to]) catch continue;
            s.send(.{ .id = 0, .speaker = .them, .start_ms = start_ms, .end_ms = end_ms, .voice = part.voice }, samples);
        }
        s.settle();
        return true;
    }

    /// Whether the meeting is over and every piece has been answered. The
    /// first time it is, the manifest is written as done.
    pub fn finished(s: *Session) bool {
        if (!s.ended or s.waiting.items.len > 0 or s.sorting.items.len > 0 or s.held.items.len > 0 or s.said.items.len > 0) return false;
        if (s.manifest.state != .done) {
            s.manifest.state = .done;
            s.store.save(s.manifest) catch {};
        }
        return true;
    }

    /// The pieces that closed: theirs go to the engine, which owns their
    /// samples (by way of the teller, if voices are told apart: `told`);
    /// yours wait to be judged (`settle`).
    fn queue(s: *Session, speaker: Speaker) void {
        for (s.closed.items) |p| {
            if (speaker == .you) {
                s.held.append(s.gpa, p) catch s.gpa.free(p.samples);
            } else if (s.teller != null and s.teller.?.ready()) {
                s.sorting.append(s.gpa, .{ .id = s.next, .start_ms = p.start_ms, .end_ms = p.end_ms, .at = p.at }) catch {
                    s.gpa.free(p.samples);
                    continue;
                };
                s.next += 1;
                s.teller.?.ask(s.next - 1, p.samples);
            } else s.send(.{ .id = 0, .speaker = .them, .start_ms = p.start_ms, .end_ms = p.end_ms }, p.samples);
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
        for (s.sorting.items) |p| if (p.start_ms < upto_ms) return false;
        if (s.ended) return true;
        if (!s.theyReached(upto_ms)) return false;
        const seg = &s.streams[1];
        return seg.voiced == 0 or ms(seg.origin + seg.first) >= upto_ms;
    }
};
