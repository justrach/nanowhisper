//! The speech model: NVIDIA Parakeet in nanoattention's Metal kernels,
//! linked into the app. A checkpoint is a folder (config.json and
//! model.safetensors) mapped once and kept; a take is its samples in, its
//! words out, all on this Mac. Calls block: the engine makes them on its
//! thread.
const std = @import("std");
const asr = @import("parakeet");
const engine = @import("engine.zig");

pub const Parakeet = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    model: ?*asr.Model = null,

    pub fn backend(x: *Parakeet) engine.Backend {
        return .{ .ctx = x, .load = load, .transcribe = transcribe, .unload = unload };
    }

    fn load(ctx: *anyopaque, path: [:0]const u8) anyerror!void {
        const x: *Parakeet = @ptrCast(@alignCast(ctx));
        unload(ctx);
        const model = try asr.Model.load(x.gpa, x.io, path);
        x.model = model;
        // A second and a half of silence through it: Metal builds each
        // kernel on its first use, and the first dictation should not wait.
        const quiet = try x.gpa.alloc(f32, asr.sample_rate * 3 / 2);
        defer x.gpa.free(quiet);
        @memset(quiet, 0);
        if (model.transcribe(x.gpa, quiet, .{})) |warm| warm.deinit(x.gpa) else |_| {}
    }

    fn transcribe(ctx: *anyopaque, gpa: std.mem.Allocator, samples: []const f32) anyerror![]u8 {
        const x: *Parakeet = @ptrCast(@alignCast(ctx));
        const model = x.model orelse return error.NoModel;
        const result = try model.transcribe(gpa, samples, .{});
        gpa.free(result.tokens);
        return result.text;
    }

    fn unload(ctx: *anyopaque) void {
        const x: *Parakeet = @ptrCast(@alignCast(ctx));
        if (x.model) |m| m.deinit();
        x.model = null;
    }
};
