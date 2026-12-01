//! The model, on a thread of its own: loading it takes seconds and a take
//! takes a moment, and the window must not wait for either. The main
//! thread queues work (`load`, `transcribe`) and is told (`Notify`) when
//! the status changed or a transcript is ready to `take`.
//!
//! What computes is a `Backend`: nanoattention's Parakeet (parakeet.zig),
//! or a canned answer in tests.
const std = @import("std");

pub const Backend = struct {
    ctx: *anyopaque,
    /// Reads the model at `path`, replacing the one loaded.
    load: *const fn (ctx: *anyopaque, path: [:0]const u8) anyerror!void,
    /// The words in `samples` (16 kHz, one channel), allocated with `gpa`.
    transcribe: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator, samples: []const f32) anyerror![]u8,
    /// Frees the model. Called on the engine's thread, as `load` is: a
    /// model's GPU objects stay with the thread that made them.
    unload: *const fn (ctx: *anyopaque) void,
};

pub const Status = enum(u8) {
    /// No model asked for yet.
    empty,
    loading,
    ready,
    /// The file could not be loaded.
    failed,
};

/// Called from the engine's thread: hop to the main one and look.
pub const Notify = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque) void,
};

pub const Result = struct {
    /// The take's number, as given to `transcribe`.
    id: u64,
    /// The model's words, untidied; the taker frees them with the engine's `gpa`.
    text: []u8,
    failed: bool = false,
};

const Job = union(enum) {
    load: [:0]u8,
    take: struct { id: u64, samples: []f32 },
};

pub const Engine = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    backend: Backend,
    notify: ?Notify = null,
    mu: std.Io.Mutex = .init,
    cv: std.Io.Condition = .init,
    jobs: std.ArrayList(Job) = .empty,
    results: std.ArrayList(Result) = .empty,
    quit: bool = false,
    thread: ?std.Thread = null,
    status: std.atomic.Value(Status) = .init(.empty),
    /// Takes queued or being written.
    pending: std.atomic.Value(u32) = .init(0),

    /// Starts the thread. The engine must not move afterwards.
    pub fn start(e: *Engine) !void {
        e.thread = try std.Thread.spawn(.{ .stack_size = 16 << 20 }, run, .{e});
    }

    /// Finishes the job in hand, drops the rest, and frees the model.
    pub fn stop(e: *Engine) void {
        const t = e.thread orelse return;
        e.mu.lockUncancelable(e.io);
        e.quit = true;
        e.cv.signal(e.io);
        e.mu.unlock(e.io);
        t.join();
        e.thread = null;
        for (e.jobs.items) |j| e.drop(j);
        e.jobs.deinit(e.gpa);
        for (e.results.items) |r| e.gpa.free(r.text);
        e.results.deinit(e.gpa);
    }

    /// Loads the model file at `path` once the work in hand is done.
    pub fn load(e: *Engine, path: []const u8) void {
        const copy = e.gpa.dupeSentinel(u8, path, 0) catch return;
        e.status.store(.loading, .release);
        e.push(.{ .load = copy });
    }

    /// Queues a take. `samples` becomes the engine's (allocated with its
    /// `gpa`); the answer comes back through `take` under the same `id`.
    pub fn transcribe(e: *Engine, id: u64, samples: []f32) void {
        _ = e.pending.fetchAdd(1, .acq_rel);
        e.push(.{ .take = .{ .id = id, .samples = samples } });
    }

    /// The next finished transcript, if one waits. Main thread.
    pub fn take(e: *Engine) ?Result {
        e.mu.lockUncancelable(e.io);
        defer e.mu.unlock(e.io);
        if (e.results.items.len == 0) return null;
        return e.results.orderedRemove(0);
    }

    fn push(e: *Engine, job: Job) void {
        e.mu.lockUncancelable(e.io);
        defer e.mu.unlock(e.io);
        e.jobs.append(e.gpa, job) catch return e.drop(job);
        e.cv.signal(e.io);
    }

    fn drop(e: *Engine, job: Job) void {
        switch (job) {
            .load => |p| e.gpa.free(p),
            .take => |t| e.gpa.free(t.samples),
        }
    }

    fn run(e: *Engine) void {
        while (true) {
            e.mu.lockUncancelable(e.io);
            while (e.jobs.items.len == 0 and !e.quit) e.cv.waitUncancelable(e.io, &e.mu);
            if (e.quit) {
                e.mu.unlock(e.io);
                return e.backend.unload(e.backend.ctx);
            }
            const job = e.jobs.orderedRemove(0);
            e.mu.unlock(e.io);
            defer e.drop(job);
            switch (job) {
                .load => |path| {
                    const ok = if (e.backend.load(e.backend.ctx, path)) |_| true else |_| false;
                    e.status.store(if (ok) .ready else .failed, .release);
                },
                .take => |t| {
                    var result: Result = .{ .id = t.id, .text = &.{} };
                    if (e.backend.transcribe(e.backend.ctx, e.gpa, t.samples)) |text| {
                        result.text = text;
                    } else |_| result.failed = true;
                    e.mu.lockUncancelable(e.io);
                    e.results.append(e.gpa, result) catch e.gpa.free(result.text);
                    e.mu.unlock(e.io);
                    _ = e.pending.fetchSub(1, .acq_rel);
                },
            }
            if (e.notify) |n| n.func(n.ctx);
        }
    }
};

const testing = std.testing;

/// A model that answers with what it was asked: the path it loaded and
/// the number of samples.
const Echo = struct {
    loaded: [64]u8 = undefined,
    loaded_len: usize = 0,
    woken: std.Io.Semaphore = .{ .permits = 0 },
    io: std.Io,

    fn backend(x: *Echo) Backend {
        return .{ .ctx = x, .load = load, .transcribe = transcribe, .unload = unload };
    }

    fn load(ctx: *anyopaque, path: [:0]const u8) anyerror!void {
        const x: *Echo = @ptrCast(@alignCast(ctx));
        if (std.mem.endsWith(u8, path, ".missing")) return error.ModelLoadFailed;
        @memcpy(x.loaded[0..path.len], path);
        x.loaded_len = path.len;
    }

    fn transcribe(ctx: *anyopaque, gpa: std.mem.Allocator, samples: []const f32) anyerror![]u8 {
        const x: *Echo = @ptrCast(@alignCast(ctx));
        if (x.loaded_len == 0) return error.NoModel;
        return std.fmt.allocPrint(gpa, "{s} heard {d}", .{ x.loaded[0..x.loaded_len], samples.len });
    }

    fn unload(_: *anyopaque) void {}

    fn wake(ctx: *anyopaque) void {
        const x: *Echo = @ptrCast(@alignCast(ctx));
        x.woken.post(x.io);
    }
};

test "work is done in order on the engine's thread and answered by number" {
    const gpa = testing.allocator;
    var echo: Echo = .{ .io = testing.io };
    var e: Engine = .{ .gpa = gpa, .io = testing.io, .backend = echo.backend(), .notify = .{ .ctx = &echo, .func = Echo.wake } };
    try e.start();
    defer e.stop();
    try testing.expectEqual(Status.empty, e.status.load(.acquire));

    // A take before any model fails, and says so.
    e.transcribe(1, try gpa.alloc(f32, 10));
    echo.woken.waitUncancelable(testing.io);
    const none = e.take().?;
    try testing.expect(none.failed);
    try testing.expectEqual(@as(u64, 1), none.id);

    e.load("parakeet");
    e.transcribe(2, try gpa.alloc(f32, 320));
    echo.woken.waitUncancelable(testing.io);
    echo.woken.waitUncancelable(testing.io);
    try testing.expectEqual(Status.ready, e.status.load(.acquire));
    const got = e.take().?;
    defer gpa.free(got.text);
    try testing.expectEqual(@as(u64, 2), got.id);
    try testing.expectEqualStrings("parakeet heard 320", got.text);
    try testing.expectEqual(@as(?Result, null), e.take());
    try testing.expectEqual(@as(u32, 0), e.pending.load(.acquire));

    e.load("gone.missing");
    echo.woken.waitUncancelable(testing.io);
    try testing.expectEqual(Status.failed, e.status.load(.acquire));
}
