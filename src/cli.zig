//! The command line, which needs no running app: `transcribe FILE.wav`
//! (a recording's words, with the same model and tidying as dictation),
//! `history` (past dictations), `meetings` (recorded calls and their
//! transcripts), and the model `mcp` transcribes with.
const std = @import("std");
const asr = @import("parakeet");
const text = @import("text.zig");
const mcp = @import("mcp.zig");
const History = @import("history.zig").History;
const meeting_store = @import("meeting_store.zig");

const usage =
    \\usage: nanowhisper transcribe FILE.wav [--model CHECKPOINT] [--raw]
    \\
    \\  --model   a Parakeet checkpoint folder (default: the app's, or $NANOWHISPER_MODEL)
    \\  --raw     the model's words as they came, untidied
    \\
;

/// Runs the command in `args` (after the program's name); the exit code.
/// `default_model` is the checkpoint the app would use, if it has one.
pub fn run(gpa: std.mem.Allocator, io: std.Io, args: []const []const u8, default_model: ?[]const u8) u8 {
    var file: ?[]const u8 = null;
    var model_path: ?[]const u8 = default_model;
    var raw = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--raw")) {
            raw = true;
        } else if (std.mem.eql(u8, a, "--model") and i + 1 < args.len) {
            i += 1;
            model_path = args[i];
        } else if (file == null and !std.mem.startsWith(u8, a, "--")) {
            file = a;
        } else return fail("{s}", .{usage});
    }
    const path = file orelse return fail("{s}", .{usage});
    const checkpoint = model_path orelse return fail("nanowhisper: no model yet: open the app to download it, or pass --model CHECKPOINT\n", .{});

    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 30)) catch |err|
        return fail("nanowhisper: {s}: {s}\n", .{ path, @errorName(err) });
    defer gpa.free(bytes);
    const samples = asr.wav.decode(gpa, bytes) catch |err|
        return fail("nanowhisper: {s}: {s} (a WAV file is expected)\n", .{ path, @errorName(err) });
    defer gpa.free(samples);

    const model = asr.Model.load(gpa, io, checkpoint) catch |err|
        return fail("nanowhisper: {s}: {s}\n", .{ checkpoint, @errorName(err) });
    defer model.deinit();
    const result = model.transcribe(gpa, samples, .{}) catch |err|
        return fail("nanowhisper: {s}\n", .{@errorName(err)});
    defer result.deinit(gpa);
    const out = if (raw) gpa.dupe(u8, result.text) catch return 1 else text.tidy(gpa, result.text) catch return 1;
    defer gpa.free(out);

    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buf);
    stdout.interface.print("{s}\n", .{out}) catch return 1;
    stdout.interface.flush() catch return 1;
    return 0;
}

const history_usage =
    \\usage: nanowhisper history [--grep TEXT] [--limit N] [--json]
    \\
;

/// `nanowhisper history`: past dictations, newest first.
pub fn history(gpa: std.mem.Allocator, io: std.Io, args: []const []const u8, history_path: []const u8) u8 {
    var grep: []const u8 = "";
    var limit: usize = 20;
    var json = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, a, "--grep") and i + 1 < args.len) {
            i += 1;
            grep = args[i];
        } else if (std.mem.eql(u8, a, "--limit") and i + 1 < args.len) {
            i += 1;
            limit = std.fmt.parseInt(usize, args[i], 10) catch return fail("{s}", .{history_usage});
        } else return fail("{s}", .{history_usage});
    }
    var h = History.open(gpa, io, history_path, 0, null);
    defer h.deinit();
    var matches: std.ArrayList(u32) = .empty;
    defer matches.deinit(gpa);
    h.search(gpa, grep, &matches) catch return 1;
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buf);
    const o = &stdout.interface;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (matches.items[0..@min(limit, matches.items.len)]) |at| {
        const e = h.entries.items[at];
        if (json) {
            o.print("{f}\n", .{std.json.fmt(e, .{})}) catch return 1;
        } else {
            o.print("{s}  {s}\n", .{ mcp.when(arena.allocator(), e.at), e.text }) catch return 1;
        }
    }
    o.flush() catch return 1;
    return 0;
}

const meetings_usage =
    \\usage: nanowhisper meetings list [--json]
    \\       nanowhisper meetings show ID [--json]
    \\
;

/// `nanowhisper meetings`: the meetings recorded, newest first, or one's
/// transcript in the order spoken. With --json, a JSON object a line.
pub fn meetings(gpa: std.mem.Allocator, io: std.Io, args: []const []const u8, data_dir: []const u8) u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var json = false;
    var words: std.ArrayList([]const u8) = .empty;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--json")) json = true else if (!std.mem.startsWith(u8, arg, "--")) words.append(a, arg) catch return 1 else return fail("{s}", .{meetings_usage});
    }
    var store = meeting_store.Store.init(a, io, data_dir) catch return 1;
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buf);
    const o = &stdout.interface;
    if (words.items.len == 1 and std.mem.eql(u8, words.items[0], "list")) {
        for (store.list(a) catch return 1) |m| {
            var clock: [16]u8 = undefined;
            if (json) {
                o.print("{f}\n", .{std.json.fmt(m, .{})}) catch return 1;
            } else o.print("{s}  {s}  {s: >7}  {s}{s}\n", .{ m.id, mcp.when(a, m.started), meeting_store.clock(&clock, m.duration_ms), m.title, switch (m.state) {
                .done => "",
                .recording, .finishing => "  (being recorded)",
                .interrupted => "  (cut short)",
            } }) catch return 1;
        }
    } else if (words.items.len == 2 and std.mem.eql(u8, words.items[0], "show")) {
        const id = words.items[1];
        const m = store.manifest(a, id) catch return fail("nanowhisper: no meeting has the id \"{s}\" (`nanowhisper meetings list` gives them)\n", .{id});
        if (!json) o.print("{s}\n{s}\n\n", .{ m.title, mcp.when(a, m.started) }) catch return 1;
        for (store.turns(a, id) catch return 1) |t| {
            if (json) o.print("{f}\n", .{std.json.fmt(t, meeting_store.as_json)}) catch return 1 else meeting_store.writeTurn(o, t) catch return 1;
        }
    } else return fail("{s}", .{meetings_usage});
    o.flush() catch return 1;
    return 0;
}

/// The speech model, loaded the first time something is to be transcribed
/// and kept: what `mcp`'s transcribe_file runs.
pub const LazyModel = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    checkpoint: ?[]const u8,
    model: ?*asr.Model = null,

    pub fn deinit(l: *LazyModel) void {
        if (l.model) |m| m.deinit();
    }

    pub fn transcribe(ctx: *anyopaque, gpa: std.mem.Allocator, path: []const u8) anyerror![]u8 {
        const l: *LazyModel = @ptrCast(@alignCast(ctx));
        const bytes = try std.Io.Dir.cwd().readFileAlloc(l.io, path, gpa, .limited(1 << 30));
        defer gpa.free(bytes);
        const samples = try asr.wav.decode(gpa, bytes);
        defer gpa.free(samples);
        if (l.model == null) l.model = try asr.Model.load(l.gpa, l.io, l.checkpoint orelse return error.NoModel);
        const result = try l.model.?.transcribe(gpa, samples, .{});
        defer result.deinit(gpa);
        return text.tidy(gpa, result.text);
    }
};

fn fail(comptime fmt: []const u8, args: anytype) u8 {
    std.debug.print(fmt, args);
    return 2;
}
