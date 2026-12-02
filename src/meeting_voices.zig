//! Whose voice each stretch of the other side is. The Mac's sound is
//! everyone else on the call in one stream; a small network (CAM++, run by
//! nanoattention's voice module) turns a stretch of speech into a direction,
//! and stretches that point the same way are one person.
//!
//! `Voices` keeps the people of one meeting: a stretch joins the voice it
//! is most like, begins a new one when it is like none, and is left
//! unnamed when it is neither. `tell` takes one piece of their sound: it
//! listens along it a second and a half at a time, cuts it where the voice
//! changes (at the quietest moment there), and says who each part is. A
//! part that is no one's stays apart from its neighbours: better a turn
//! with no name than one under the wrong name.
//! `Teller` does that on a thread of its own, as the engine transcribes on
//! its own: the piece goes in, comes back in parts, and each part is then
//! transcribed and written under its voice.
//!
//! Nothing is kept: a voice is a number within one meeting, in the order
//! the voices were first heard, and is forgotten when the meeting ends.
const std = @import("std");
const voice = @import("voice");

pub const sample_rate = voice.sample_rate;
pub const Embedding = voice.Embedding;

/// What turns sound into a voice's direction: the network, or a test's stand-in.
pub const Ear = struct {
    ctx: *const anyopaque,
    func: *const fn (ctx: *const anyopaque, gpa: std.mem.Allocator, pcm: []const f32) anyerror!Embedding,

    fn embed(e: Ear, gpa: std.mem.Allocator, pcm: []const f32) !Embedding {
        return e.func(e.ctx, gpa, pcm);
    }

    pub fn of(m: *const voice.Embedder) Ear {
        return .{ .ctx = m, .func = struct {
            fn f(ctx: *const anyopaque, gpa: std.mem.Allocator, pcm: []const f32) anyerror!Embedding {
                const x: *const voice.Embedder = @ptrCast(@alignCast(ctx));
                return x.embed(gpa, pcm);
            }
        }.f };
    }
};

/// The people heard in one meeting.
pub const Voices = struct {
    /// Each voice: its stretches' directions, added up.
    sums: [max]Embedding = undefined,
    n: u8 = 0,
    /// Stretches that were neither a known voice nor clearly a new one.
    unsure: [6]Embedding = undefined,
    unsure_n: u8 = 0,

    pub const max = 12;
    /// As alike as this, a stretch is the voice; less alike than `apart`
    /// to every voice, it is someone new. Between the two it is no one's,
    /// and is kept: a later stretch as alike to it as `pair`, and more
    /// alike to it than to anyone known by `margin`, makes the two a new
    /// voice. A stretch under a second and a half says less: it must be
    /// as alike as `short`, and begins nothing.
    ///
    /// Measured on the Mac's own voices in a made-up call: one voice's
    /// stretches are 0.77 to 0.93 alike (0.66 for a word or two), two
    /// voices' 0.05 to 0.36, and two much the same (both women, one
    /// maker) 0.54 to 0.70. People on a real call will sit closer together.
    const join: f32 = 0.58;
    const apart: f32 = 0.40;
    const pair: f32 = 0.60;
    const margin: f32 = 0.15;
    const short: f32 = 0.60;

    /// The voice `e` is, or null when that cannot be said.
    pub fn place(v: *Voices, e: *const Embedding, long: bool) ?u8 {
        var best: f32 = -1;
        var who: u8 = 0;
        for (v.sums[0..v.n], 0..) |*sum, i| {
            const alike = likeness(e, sum);
            if (trace) std.debug.print("    like voice {d}: {d:.2}\n", .{ i + 1, alike });
            if (alike > best) {
                best = alike;
                who = @intCast(i);
            }
        }
        // Someone not placed before, heard again: far more like that
        // stretch than like anyone known, the two are a new voice.
        if (long) for (v.unsure[0..v.unsure_n], 0..) |*u, i| {
            const alike = voice.cosine(u, e);
            if (trace) std.debug.print("    like one not placed: {d:.2}\n", .{alike});
            if (alike < pair or alike < best + margin) continue;
            const new = v.begin(u) orelse break;
            for (&v.sums[new], e) |*s, x| s.* += x;
            v.unsure[i] = v.unsure[v.unsure_n - 1];
            v.unsure_n -= 1;
            return new;
        };
        if (v.n > 0 and best >= (if (long) join else short)) {
            if (long) for (&v.sums[who], e) |*s, x| {
                s.* += x;
            };
            return who;
        }
        if (!long) return null;
        if (best < apart) return v.begin(e);
        // The oldest makes room.
        if (v.unsure_n == v.unsure.len) {
            std.mem.copyForwards(Embedding, v.unsure[0 .. v.unsure.len - 1], v.unsure[1..]);
            v.unsure_n -= 1;
        }
        v.unsure[v.unsure_n] = e.*;
        v.unsure_n += 1;
        return null;
    }

    fn begin(v: *Voices, e: *const Embedding) ?u8 {
        if (v.n == max) return null;
        v.sums[v.n] = e.*;
        v.n += 1;
        return v.n - 1;
    }

    fn likeness(e: *const Embedding, sum: *const Embedding) f32 {
        var dot: f64 = 0;
        var norm: f64 = 0;
        for (e, sum) |x, y| {
            dot += @as(f64, x) * y;
            norm += @as(f64, y) * y;
        }
        return @floatCast(dot / @sqrt(@max(norm, 1e-12)));
    }
};

/// A part of a piece, in its samples, and whose voice it is.
pub const Part = struct { from: usize, to: usize, voice: ?u8 };

const frame = sample_rate / 50;
/// What is listened to at once, and how far on the next listen begins.
const window = sample_rate * 3 / 2;
const hop = sample_rate / 2;
/// Two listens less alike than this, with nothing shared, may be two
/// people (measured as above: one voice's are 0.53 to 0.82 alike, two
/// voices' 0.08 to 0.40). A cut too many costs little: see `tell`.
const change: f32 = 0.45;
/// Set by `meetings replay`: what was heard along each piece, on stderr.
pub var trace = false;

/// `pcm`, one piece of the other side, in parts by voice: appended to `out`.
pub fn tell(ear: Ear, gpa: std.mem.Allocator, v: *Voices, pcm: []const f32, out: *std.ArrayList(Part)) !void {
    const loud = try loudFrames(gpa, pcm);
    defer gpa.free(loud);
    var cuts: std.ArrayList(usize) = .empty;
    defer cuts.deinit(gpa);
    if (pcm.len >= 2 * window) try changes(ear, gpa, pcm, loud, &cuts);
    try cuts.append(gpa, pcm.len);
    const first = out.items.len;
    var from: usize = 0;
    for (cuts.items) |to| {
        defer from = to;
        const who = hear(ear, gpa, v, pcm[from..to], loud[from / frame .. @min(loud.len, (to + frame - 1) / frame)]);
        if (trace) std.debug.print("  theirs, {d}-{d} ms of the piece: voice {d} (0: no one known)\n", .{ from * 1000 / sample_rate, to * 1000 / sample_rate, if (who) |w| @as(u32, w) + 1 else 0 });
        // A cut with the same voice on both sides was no change of voice.
        if (out.items.len > first) {
            const last = &out.items[out.items.len - 1];
            if (std.meta.eql(last.voice, who)) {
                last.to = to;
                continue;
            }
        }
        try out.append(gpa, .{ .from = from, .to = to, .voice = who });
    }
}

/// Who speaks in `pcm`: its pauses left out, the rest heard at once.
fn hear(ear: Ear, gpa: std.mem.Allocator, v: *Voices, pcm: []const f32, loud: []const bool) ?u8 {
    const speech = gpa.alloc(f32, pcm.len) catch return null;
    defer gpa.free(speech);
    var n: usize = 0;
    var i: usize = 0;
    while (i < loud.len) {
        var j = i;
        while (j < loud.len and loud[j] == loud[i]) j += 1;
        // A breath between words stays; a pause does not.
        if (loud[i] or j - i < 10) {
            const a = @min(pcm.len, i * frame);
            const b = @min(pcm.len, j * frame);
            @memcpy(speech[n..][0 .. b - a], pcm[a..b]);
            n += b - a;
        }
        i = j;
    }
    if (n < voice.min_samples) return null;
    const e = ear.embed(gpa, speech[0..n]) catch return null;
    return v.place(&e, n >= window);
}

/// Where in `pcm` the voice changes: a listen and the next that shares
/// nothing with it (a pause may lie between) are not alike. The cut is the
/// quietest moment between the two.
fn changes(ear: Ear, gpa: std.mem.Allocator, pcm: []const f32, loud: []const bool, cuts: *std.ArrayList(usize)) !void {
    const count = (pcm.len - window) / hop + 1;
    const heard = try gpa.alloc(?Embedding, count);
    defer gpa.free(heard);
    for (heard, 0..) |*h, i| {
        var spoken: usize = 0;
        for (loud[i * hop / frame ..][0 .. window / frame]) |l| spoken += @intFromBool(l);
        h.* = if (spoken * 2 >= window / frame) ear.embed(gpa, pcm[i * hop ..][0..window]) catch null else null;
    }
    const Found = struct { from: usize, to: usize, alike: f32 };
    var found: std.ArrayList(Found) = .empty;
    defer found.deinit(gpa);
    const step = window / hop;
    for (heard, 0..) |h, i| {
        const a = h orelse continue;
        var j = i + step;
        while (j < count and j <= i + 2 * step and heard[j] == null) j += 1;
        if (j >= count or j > i + 2 * step) continue;
        const alike = voice.cosine(&a, &heard[j].?);
        if (trace) std.debug.print("  theirs, {d} ms against {d} ms: {d:.2} alike\n", .{ i * hop * 1000 / sample_rate, j * hop * 1000 / sample_rate, alike });
        if (alike < change) try found.append(gpa, .{ .from = i * hop + window, .to = j * hop, .alike = alike });
    }
    // The clearest changes first; one near another already taken is the same one.
    std.mem.sort(Found, found.items, {}, struct {
        fn less(_: void, x: Found, y: Found) bool {
            return x.alike < y.alike;
        }
    }.less);
    for (found.items) |f| {
        const at = quietest(pcm, f.from -| hop / 2, @min(pcm.len, f.to + hop / 2));
        if (at < window / 2 or at + window / 2 > pcm.len) continue;
        for (cuts.items) |c| {
            if (@max(c, at) - @min(c, at) < window) break;
        } else try cuts.append(gpa, at);
    }
    std.mem.sort(usize, cuts.items, {}, std.sort.asc(usize));
}

/// The middle of the quietest fiftieth of a second in `pcm[from..to]`.
fn quietest(pcm: []const f32, from: usize, to: usize) usize {
    var at = from;
    var least: f32 = std.math.inf(f32);
    var i = from;
    while (i + frame <= to) : (i += frame / 2) {
        var sum: f32 = 0;
        for (pcm[i..][0..frame]) |x| sum += x * x;
        if (sum < least) {
            least = sum;
            at = i;
        }
    }
    return @min(to, at + frame / 2);
}

/// Each fiftieth of a second of `pcm`: whether it is sound, against the
/// loudest of the piece.
fn loudFrames(gpa: std.mem.Allocator, pcm: []const f32) ![]bool {
    const count = (pcm.len + frame - 1) / frame;
    const level = try gpa.alloc(f32, count);
    defer gpa.free(level);
    var peak: f32 = -100;
    for (level, 0..) |*l, i| {
        const part = pcm[i * frame .. @min(pcm.len, (i + 1) * frame)];
        var sum: f32 = 0;
        for (part) |x| sum += x * x;
        l.* = 10 * @log10(sum / @as(f32, @floatFromInt(part.len)) + 1e-10);
        peak = @max(peak, l.*);
    }
    const loud = try gpa.alloc(bool, count);
    for (loud, level) |*b, l| b.* = l >= @max(peak - 35, -60);
    return loud;
}

pub const Status = enum(u8) { empty, loading, ready, failed };

/// A piece back from the teller: its samples (the taker's now) and its parts.
pub const Answer = struct {
    id: u64,
    samples: []f32,
    parts: []Part,

    pub fn deinit(a: Answer, gpa: std.mem.Allocator) void {
        gpa.free(a.samples);
        gpa.free(a.parts);
    }
};

pub const Notify = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque) void,
};

const Job = union(enum) {
    load: []u8,
    unload,
    /// A new meeting: no voice is known.
    forget,
    ask: struct { id: u64, samples: []f32 },
};

/// The network on a thread of its own. The main thread queues pieces
/// (`ask`) and is told (`notify`) when one is ready to `take`; they come
/// back in the order they went in.
pub const Teller = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    notify: ?Notify = null,
    mu: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    jobs: std.ArrayList(Job) = .empty,
    answers: std.ArrayList(Answer) = .empty,
    quit: bool = false,
    thread: ?std.Thread = null,
    status: std.atomic.Value(Status) = .init(.empty),

    /// Starts the thread. The teller must not move afterwards.
    pub fn start(t: *Teller) !void {
        t.thread = try std.Thread.spawn(.{ .stack_size = 16 << 20 }, run, .{t});
    }

    pub fn stop(t: *Teller) void {
        if (t.thread) |thread| {
            t.mu.lockUncancelable(t.io);
            t.quit = true;
            t.cv.signal(t.io);
            t.mu.unlock(t.io);
            thread.join();
        }
        t.thread = null;
        for (t.jobs.items) |j| t.drop(j);
        t.jobs.deinit(t.gpa);
        for (t.answers.items) |a| a.deinit(t.gpa);
        t.answers.deinit(t.gpa);
    }

    /// Loads the checkpoint folder at `path`.
    pub fn load(t: *Teller, path: []const u8) void {
        const copy = t.gpa.dupe(u8, path) catch return;
        t.status.store(.loading, .release);
        t.push(.{ .load = copy });
    }

    pub fn unload(t: *Teller) void {
        if (t.status.load(.acquire) != .empty) t.push(.unload);
    }

    pub fn ready(t: *const Teller) bool {
        return t.status.load(.acquire) == .ready;
    }

    pub fn forget(t: *Teller) void {
        t.push(.forget);
    }

    /// Queues a piece. `samples` becomes the teller's (allocated with its
    /// `gpa`) and comes back in the answer, under the same `id`.
    pub fn ask(t: *Teller, id: u64, samples: []f32) void {
        t.push(.{ .ask = .{ .id = id, .samples = samples } });
    }

    pub fn take(t: *Teller) ?Answer {
        t.mu.lockUncancelable(t.io);
        defer t.mu.unlock(t.io);
        if (t.answers.items.len == 0) return null;
        return t.answers.orderedRemove(0);
    }

    fn push(t: *Teller, job: Job) void {
        t.mu.lockUncancelable(t.io);
        defer t.mu.unlock(t.io);
        t.jobs.append(t.gpa, job) catch return t.drop(job);
        t.cv.signal(t.io);
    }

    fn drop(t: *Teller, job: Job) void {
        switch (job) {
            .load => |p| t.gpa.free(p),
            .ask => |a| t.gpa.free(a.samples),
            .unload, .forget => {},
        }
    }

    fn run(t: *Teller) void {
        var model: ?*voice.Embedder = null;
        defer if (model) |m| m.deinit();
        var voices: Voices = .{};
        while (true) {
            t.mu.lockUncancelable(t.io);
            while (t.jobs.items.len == 0 and !t.quit) t.cv.waitUncancelable(t.io, &t.mu);
            if (t.quit) return t.mu.unlock(t.io);
            const job = t.jobs.orderedRemove(0);
            t.mu.unlock(t.io);
            switch (job) {
                .load => |path| {
                    defer t.gpa.free(path);
                    if (model) |m| m.deinit();
                    model = voice.Embedder.load(t.gpa, t.io, path) catch null;
                    t.status.store(if (model != null) .ready else .failed, .release);
                },
                .unload => {
                    if (model) |m| m.deinit();
                    model = null;
                    t.status.store(.empty, .release);
                },
                .forget => {
                    voices = .{};
                    continue;
                },
                .ask => |a| {
                    // Whatever goes wrong, the piece goes back: as one part, no one's.
                    var parts: std.ArrayList(Part) = .empty;
                    if (model) |m| tell(.of(m), t.gpa, &voices, a.samples, &parts) catch parts.clearRetainingCapacity();
                    if (parts.items.len == 0) parts.append(t.gpa, .{ .from = 0, .to = a.samples.len, .voice = null }) catch {};
                    const answer: Answer = .{ .id = a.id, .samples = a.samples, .parts = parts.toOwnedSlice(t.gpa) catch &.{} };
                    t.mu.lockUncancelable(t.io);
                    t.answers.append(t.gpa, answer) catch answer.deinit(t.gpa);
                    t.mu.unlock(t.io);
                },
            }
            if (t.notify) |n| n.func(n.ctx);
        }
    }
};

const testing = std.testing;

/// A direction a little off axis `k`: one person's voice, a little different each time.
fn toward(k: usize, off: usize) Embedding {
    var e: Embedding = @splat(0);
    e[k] = 0.95;
    e[100 + off] = @sqrt(1.0 - 0.95 * 0.95);
    return e;
}

/// Halfway between two voices: like both, and like neither enough.
fn between(a: usize, b: usize, off: usize) Embedding {
    var e: Embedding = @splat(0);
    e[a] = 0.5;
    e[b] = 0.5;
    e[100 + off] = @sqrt(0.5);
    return e;
}

test "a stretch joins the voice it is like, begins one when it is like none, and waits when it is neither" {
    var v: Voices = .{};
    try testing.expectEqual(@as(?u8, 0), v.place(&toward(0, 0), true));
    try testing.expectEqual(@as(?u8, 0), v.place(&toward(0, 1), true));
    try testing.expectEqual(@as(?u8, 1), v.place(&toward(1, 2), true));
    try testing.expectEqual(@as(?u8, 0), v.place(&toward(0, 3), true));
    // A word or two: named only when it is plainly someone known, and no one new.
    try testing.expectEqual(@as(?u8, 1), v.place(&toward(1, 4), false));
    try testing.expectEqual(@as(?u8, null), v.place(&toward(2, 5), false));
    try testing.expectEqual(@as(u8, 2), v.n);
    // Like the first voice, not enough to be it: no one, until the same is heard again.
    var third = between(0, 5, 6);
    try testing.expectEqual(@as(?u8, null), v.place(&third, true));
    third[107] = 0.05;
    try testing.expectEqual(@as(?u8, 2), v.place(&third, true));
    try testing.expectEqual(@as(?u8, 2), v.place(&third, true));
    try testing.expectEqual(@as(?u8, 1), v.place(&toward(1, 8), true));
    // No more than `max` people are told apart.
    for (3..Voices.max) |k| try testing.expectEqual(@as(?u8, @intCast(k)), v.place(&toward(10 + k, 0), true));
    try testing.expectEqual(@as(?u8, null), v.place(&toward(40, 0), true));
}

/// A stand-in for the network: a voice is how loud its sound is, to the
/// nearest of a few levels, and a listen across two voices is some of each.
const FakeEar = struct {
    fn embed(_: *const anyopaque, _: std.mem.Allocator, pcm: []const f32) anyerror!Embedding {
        if (pcm.len < voice.min_samples) return error.TooShort;
        var e: Embedding = @splat(0);
        for (pcm) |x| {
            const level: usize = @intFromFloat(@round(@abs(x) * 10));
            if (level > 0) e[level] += 1;
        }
        var norm: f32 = 0;
        for (e) |x| norm += x * x;
        if (norm == 0) return error.TooShort;
        for (&e) |*x| x.* /= @sqrt(norm);
        return e;
    }
    const nothing: u8 = 0;
    const ear: Ear = .{ .ctx = &nothing, .func = embed };
};

fn sound(list: *std.ArrayList(f32), ms: usize, level: f32) !void {
    const n = ms * sample_rate / 1000;
    for (0..n) |i| try list.append(testing.allocator, if (i % 2 == 0) level else -level);
}

test "a piece is cut where the voice changes, at the quiet between, and each part named" {
    const gpa = testing.allocator;
    var pcm: std.ArrayList(f32) = .empty;
    defer pcm.deinit(gpa);
    // One voice for four seconds, a breath, another for three and a half.
    try sound(&pcm, 4000, 0.1);
    try sound(&pcm, 200, 0);
    try sound(&pcm, 3500, 0.3);
    var v: Voices = .{};
    var parts: std.ArrayList(Part) = .empty;
    defer parts.deinit(gpa);
    try tell(FakeEar.ear, gpa, &v, pcm.items, &parts);
    try testing.expectEqual(@as(usize, 2), parts.items.len);
    try testing.expectEqual(@as(?u8, 0), parts.items[0].voice);
    try testing.expectEqual(@as(?u8, 1), parts.items[1].voice);
    // The cut is in the breath.
    const cut = parts.items[0].to * 1000 / sample_rate;
    try testing.expect(cut >= 4000 and cut <= 4200);
    try testing.expectEqual(parts.items[0].to, parts.items[1].from);
    try testing.expectEqual(pcm.items.len, parts.items[1].to);

    // The first voice again, alone, with a pause in it: one part, the same voice.
    pcm.clearRetainingCapacity();
    try sound(&pcm, 2000, 0.1);
    try sound(&pcm, 900, 0);
    try sound(&pcm, 2500, 0.1);
    parts.clearRetainingCapacity();
    try tell(FakeEar.ear, gpa, &v, pcm.items, &parts);
    try testing.expectEqual(@as(usize, 1), parts.items.len);
    try testing.expectEqual(@as(?u8, 0), parts.items[0].voice);

    // A word: too little to say whose.
    pcm.clearRetainingCapacity();
    try sound(&pcm, 300, 0.3);
    parts.clearRetainingCapacity();
    try tell(FakeEar.ear, gpa, &v, pcm.items, &parts);
    try testing.expectEqual(@as(usize, 1), parts.items.len);
    try testing.expectEqual(@as(?u8, null), parts.items[0].voice);
}

test "the teller gives every piece back, in parts or whole" {
    const gpa = testing.allocator;
    const Woken = struct {
        io: std.Io,
        sem: std.Io.Semaphore = .{ .permits = 0 },
        fn wake(ctx: *anyopaque) void {
            const w: *@This() = @ptrCast(@alignCast(ctx));
            w.sem.post(w.io);
        }
    };
    var woken: Woken = .{ .io = testing.io };
    var t: Teller = .{ .gpa = gpa, .io = testing.io, .notify = .{ .ctx = &woken, .func = Woken.wake } };
    try t.start();
    defer t.stop();
    // No model: the piece comes back as it went, no one's.
    try testing.expect(!t.ready());
    const samples = try gpa.alloc(f32, sample_rate);
    @memset(samples, 0.1);
    t.forget();
    t.ask(7, samples);
    woken.sem.waitUncancelable(testing.io);
    const a = t.take().?;
    defer a.deinit(gpa);
    try testing.expectEqual(@as(u64, 7), a.id);
    try testing.expectEqual(@as(usize, 1), a.parts.len);
    try testing.expectEqual(@as(usize, sample_rate), a.parts[0].to);
    try testing.expectEqual(@as(?u8, null), a.parts[0].voice);
    try testing.expectEqual(@as(?Answer, null), t.take());
}
