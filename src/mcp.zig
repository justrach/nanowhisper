//! `nanowhisper mcp`: a Model Context Protocol server over stdio, so an
//! agent can read what was dictated on this Mac and what was said in the
//! meetings recorded on it, and have a recording transcribed, with the
//! same model, without the app running. Read-only apart from the
//! transcription it is asked for; nothing leaves the Mac.
//!
//! One JSON-RPC message a line, in and out. Tools:
//!   list_dictations     the newest dictations, optionally filtered
//!   search_dictations   dictations whose text contains a phrase
//!   get_dictation       one dictation in full
//!   transcribe_file     the words in a WAV file
//!   list_meetings, search_transcripts, get_transcript (mcp_meetings.zig)
const std = @import("std");
const History = @import("history.zig").History;
const Entry = @import("history.zig").Entry;
const meetings = @import("mcp_meetings.zig");

const versions = [_][]const u8{ "2025-06-18", "2025-03-26", "2024-11-05" };

/// The answer to tools/list. Written a tool a line here; sent as one
/// line, as every message on stdio must be.
const tools_json = oneLine(
    \\{"tools":[
    \\{"name":"list_dictations","title":"List dictations","description":"Dictations made with nanowhisper on this Mac, newest first: id, when, how long, and the text. Optionally only those containing `query`.","inputSchema":{"type":"object","properties":{"query":{"type":"string","description":"Only dictations containing this text (any capitals)."},"limit":{"type":"integer","minimum":1,"maximum":200,"default":20}}},"annotations":{"readOnlyHint":true}},
    \\{"name":"search_dictations","title":"Search dictations","description":"Dictations whose text contains `query` (any capitals), newest first.","inputSchema":{"type":"object","properties":{"query":{"type":"string"},"limit":{"type":"integer","minimum":1,"maximum":50,"default":10}},"required":["query"]},"annotations":{"readOnlyHint":true}},
    \\{"name":"get_dictation","title":"Get a dictation","description":"One dictation in full: the text as pasted, what the model first wrote if it differs, when, the speech model, how long it was spoken for and how long it took to write.","inputSchema":{"type":"object","properties":{"id":{"type":"integer"}},"required":["id"]},"annotations":{"readOnlyHint":true}},
    \\{"name":"transcribe_file","title":"Transcribe a recording","description":"The words spoken in a WAV file on this Mac, transcribed locally with nanowhisper's speech model (English).","inputSchema":{"type":"object","properties":{"path":{"type":"string","description":"Absolute path of a .wav file."}},"required":["path"]},"annotations":{"readOnlyHint":true}},
    \\
++ meetings.tools_json ++
    \\
    \\]}
);

fn oneLine(comptime json: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(json.len * 4);
        var out: [json.len]u8 = undefined;
        var n: usize = 0;
        for (json) |ch| if (ch != '\n') {
            out[n] = ch;
            n += 1;
        };
        const done = out[0..n].*;
        return &done;
    }
}

/// What the server answers from. `transcribe` is null where no model is
/// to be had (tests): the tool then says so.
pub const Server = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// The history file; read afresh for each call, never written.
    history_path: ?[]const u8,
    /// The app's data folder, where the meetings are; read, never written.
    data_dir: ?[]const u8 = null,
    version: []const u8,
    transcribe: ?Transcribe = null,

    pub const Transcribe = struct {
        ctx: *anyopaque,
        /// The words in the WAV at `path`, allocated with `gpa`.
        func: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator, path: []const u8) anyerror![]u8,
    };

    /// Reads requests from stdin until it closes, answering on stdout.
    pub fn serve(s: *Server) !void {
        var in = std.Io.File.stdin().readerStreaming(s.io, &.{});
        var out_buf: [4096]u8 = undefined;
        var out = std.Io.File.stdout().writerStreaming(s.io, &out_buf);
        var pending: std.ArrayList(u8) = .empty;
        defer pending.deinit(s.gpa);
        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = in.interface.readSliceShort(&chunk) catch break;
            if (n == 0) break;
            try pending.appendSlice(s.gpa, chunk[0..n]);
            while (std.mem.findScalar(u8, pending.items, '\n')) |end| {
                const line = std.mem.trim(u8, pending.items[0..end], " \r\t");
                if (line.len > 0) if (try s.handle(line)) |reply| {
                    defer s.gpa.free(reply);
                    try out.interface.writeAll(reply);
                    try out.interface.writeByte('\n');
                    try out.interface.flush();
                };
                pending.replaceRangeAssumeCapacity(0, end + 1, &.{});
            }
        }
    }

    /// One message in, its answer out (the caller frees it); null for a
    /// notification, which gets none.
    pub fn handle(s: *Server, line: []const u8) !?[]u8 {
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const msg = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch
            return try s.failure(a, .null, -32700, "Parse error");
        if (msg != .object) return try s.failure(a, .null, -32600, "Invalid Request");
        const id = msg.object.get("id") orelse {
            // A notification (initialized, cancelled): nothing to say.
            return null;
        };
        const method = if (msg.object.get("method")) |m| (if (m == .string) m.string else "") else "";
        const params = msg.object.get("params") orelse std.json.Value{ .null = {} };

        if (std.mem.eql(u8, method, "initialize")) {
            var version: []const u8 = versions[0];
            if (params == .object) if (params.object.get("protocolVersion")) |v| if (v == .string) {
                for (versions) |known| if (std.mem.eql(u8, known, v.string)) {
                    version = known;
                };
            };
            // Written out: an empty capability is an object, `{}`.
            return try s.result(a, id, try std.fmt.allocPrint(a,
                \\{{"protocolVersion":"{s}","capabilities":{{"tools":{{}}}},"serverInfo":{{"name":"nanowhisper","title":"nanowhisper","version":{f}}},"instructions":"Dictations made on this Mac with nanowhisper, transcripts of the meetings recorded with it (You is the microphone, Them is what the Mac played), and local transcription of WAV files. Everything stays on the Mac."}}
            , .{ version, std.json.fmt(s.version, .{}) }));
        }
        if (std.mem.eql(u8, method, "ping")) return try s.result(a, id, "{}");
        if (std.mem.eql(u8, method, "tools/list")) return try s.result(a, id, tools_json);
        if (std.mem.eql(u8, method, "tools/call")) {
            if (params != .object) return try s.failure(a, id, -32602, "Invalid params");
            const name = if (params.object.get("name")) |n| (if (n == .string) n.string else "") else "";
            const args = params.object.get("arguments") orelse std.json.Value{ .null = {} };
            var failed = false;
            const text = s.call(a, name, args) catch |err| blk: {
                failed = true;
                break :blk switch (err) {
                    error.UnknownTool => return try s.failure(a, id, -32602, "Unknown tool"),
                    error.BadArguments => "That tool's arguments are missing or of the wrong kind.",
                    error.NotFound => "No dictation has that id.",
                    error.NoMeeting => "No meeting has that id: list_meetings gives them.",
                    error.NoModel => "nanowhisper has no speech model yet: open the app once to download it.",
                    else => try std.fmt.allocPrint(a, "It failed: {s}.", .{@errorName(err)}),
                };
            };
            return try s.result(a, id, try std.json.Stringify.valueAlloc(a, .{
                .content = &[_]struct { type: []const u8, text: []const u8 }{.{ .type = "text", .text = text }},
                .isError = failed,
            }, .{}));
        }
        return try s.failure(a, id, -32601, "Method not found");
    }

    fn call(s: *Server, a: std.mem.Allocator, name: []const u8, args: std.json.Value) ![]const u8 {
        if (try meetings.call(a, s.io, s.data_dir, name, args)) |text| return text;
        const listing = std.mem.eql(u8, name, "list_dictations");
        const searching = std.mem.eql(u8, name, "search_dictations");
        if (listing or searching) {
            const query = string(args, "query") orelse if (searching) return error.BadArguments else "";
            const most: i64 = if (listing) 200 else 50;
            const usual: i64 = if (listing) 20 else 10;
            const limit = std.math.clamp(integer(args, "limit") orelse usual, 1, most);
            var h = History.open(a, s.io, s.history_path, 0, null);
            var matches: std.ArrayList(u32) = .empty;
            try h.search(a, query, &matches);
            if (matches.items.len == 0) return if (query.len > 0) "No dictation contains that." else "No dictations yet.";
            var out: std.Io.Writer.Allocating = .init(a);
            const shown = @min(matches.items.len, @as(usize, @intCast(limit)));
            for (matches.items[0..shown]) |i| {
                const e = h.entries.items[i];
                try out.writer.print("[{d}] {s}", .{ e.id, when(a, e.at) });
                if (e.seconds > 0) try out.writer.print(" · {d:.1} s", .{e.seconds});
                try out.writer.print("\n{s}\n\n", .{e.text});
            }
            if (shown < matches.items.len) try out.writer.print("({d} more: raise `limit`.)\n", .{matches.items.len - shown});
            return out.written();
        }
        if (std.mem.eql(u8, name, "get_dictation")) {
            const id = integer(args, "id") orelse return error.BadArguments;
            var h = History.open(a, s.io, s.history_path, 0, null);
            const e: Entry = h.find(std.math.cast(u64, id) orelse return error.NotFound) orelse return error.NotFound;
            var out: std.Io.Writer.Allocating = .init(a);
            try out.writer.print("{s}\n\nWhen: {s}\n", .{ e.text, when(a, e.at) });
            if (e.raw.len > 0) try out.writer.print("As the model wrote it: {s}\n", .{e.raw});
            if (e.model.len > 0) try out.writer.print("Speech model: {s}\n", .{e.model});
            if (e.seconds > 0) try out.writer.print("Spoken for: {d:.1} s\n", .{e.seconds});
            if (e.ms > 0) try out.writer.print("Written in: {d} ms\n", .{e.ms});
            return out.written();
        }
        if (std.mem.eql(u8, name, "transcribe_file")) {
            const path = string(args, "path") orelse return error.BadArguments;
            const t = s.transcribe orelse return error.NoModel;
            // The arena outlives the answer; the words are copied into it.
            const words = try t.func(t.ctx, s.gpa, path);
            defer s.gpa.free(words);
            return if (words.len > 0) try a.dupe(u8, words) else "(No speech in that recording.)";
        }
        return error.UnknownTool;
    }

    fn result(s: *Server, a: std.mem.Allocator, id: std.json.Value, json: []const u8) ![]u8 {
        _ = a;
        return std.fmt.allocPrint(s.gpa, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":{s}}}", .{ std.json.fmt(id, .{}), json });
    }

    fn failure(s: *Server, a: std.mem.Allocator, id: std.json.Value, code: i32, message: []const u8) ![]u8 {
        _ = a;
        return std.fmt.allocPrint(s.gpa, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"error\":{{\"code\":{d},\"message\":{f}}}}}", .{ std.json.fmt(id, .{}), code, std.json.fmt(message, .{}) });
    }
};

pub fn string(args: std.json.Value, key: []const u8) ?[]const u8 {
    if (args != .object) return null;
    const v = args.object.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

pub fn integer(args: std.json.Value, key: []const u8) ?i64 {
    if (args != .object) return null;
    const v = args.object.get(key) orelse return null;
    return switch (v) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => null,
    };
}

const Tm = extern struct { sec: c_int, min: c_int, hour: c_int, mday: c_int, mon: c_int, year: c_int, wday: c_int, yday: c_int, isdst: c_int, gmtoff: c_long, zone: ?[*:0]const u8 };
extern "c" fn localtime_r(t: *const std.c.time_t, out: *Tm) ?*Tm;

/// "2026-12-01 18:31", in the Mac's own time zone.
pub fn when(a: std.mem.Allocator, at: i64) []const u8 {
    var tm: Tm = undefined;
    const t: std.c.time_t = @intCast(at);
    _ = localtime_r(&t, &tm) orelse return "";
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
        @as(u32, @intCast(tm.year + 1900)), @as(u32, @intCast(tm.mon + 1)), @as(u32, @intCast(tm.mday)), @as(u32, @intCast(tm.hour)), @as(u32, @intCast(tm.min)),
    }) catch "";
}

const testing = std.testing;

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) == null) {
        std.debug.print("\n{s}\n  lacks\n{s}\n", .{ haystack, needle });
        return error.TestExpectedContains;
    }
}

test "the handshake, the tool list, and what is not a method" {
    var s: Server = .{ .gpa = testing.allocator, .io = testing.io, .history_path = null, .version = "0.1.0" };
    const hello = (try s.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-03-26\",\"capabilities\":{},\"clientInfo\":{\"name\":\"t\",\"version\":\"1\"}}}")).?;
    defer testing.allocator.free(hello);
    try expectContains(hello, "\"id\":1");
    try expectContains(hello, "\"protocolVersion\":\"2025-03-26\"");
    try expectContains(hello, "\"name\":\"nanowhisper\"");
    try expectContains(hello, "\"capabilities\":{\"tools\":{}}");
    // A notification is not answered.
    try testing.expectEqual(@as(?[]u8, null), try s.handle("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}"));
    const tools = (try s.handle("{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"method\":\"tools/list\"}")).?;
    defer testing.allocator.free(tools);
    try expectContains(tools, "\"id\":\"a\"");
    try expectContains(tools, "\"name\":\"search_dictations\"");
    // The tool list is one valid JSON document.
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, tools, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 7), parsed.value.object.get("result").?.object.get("tools").?.array.items.len);
    try expectContains(tools, "\"name\":\"get_transcript\"");
    // And one line: a message on stdio ends at its first newline.
    try testing.expect(std.mem.findScalar(u8, tools, '\n') == null);
    try testing.expect(std.mem.findScalar(u8, hello, '\n') == null);
    const unknown = (try s.handle("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"resources/list\"}")).?;
    defer testing.allocator.free(unknown);
    try expectContains(unknown, "\"code\":-32601");
    const garbage = (try s.handle("not json")).?;
    defer testing.allocator.free(garbage);
    try expectContains(garbage, "\"code\":-32700");
}

test "dictations are listed, searched and read from the history file" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(dir);
    const path = try std.fs.path.join(gpa, &.{ dir, "history.jsonl" });
    defer gpa.free(path);
    {
        var h = History.open(gpa, testing.io, path, 0, null);
        defer h.deinit();
        h.add(.{ .text = "Email Sam about the \"Zig\" talk", .raw = "email sam about the zig talk", .seconds = 3.2, .ms = 140, .model = "Parakeet Unified English" }, 1_800_000_000, null);
        h.add(.{ .text = "Buy oat milk" }, 1_800_000_600, null);
    }
    var s: Server = .{ .gpa = gpa, .io = testing.io, .history_path = path, .version = "0.1.0" };
    const listed = (try s.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"list_dictations\",\"arguments\":{}}}")).?;
    defer gpa.free(listed);
    try expectContains(listed, "[2] ");
    try expectContains(listed, "Buy oat milk");
    try expectContains(listed, "\"isError\":false");
    // Newest first.
    try testing.expect(std.mem.find(u8, listed, "Buy oat milk").? < std.mem.find(u8, listed, "Email Sam").?);

    const found = (try s.handle("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"search_dictations\",\"arguments\":{\"query\":\"zig\"}}}")).?;
    defer gpa.free(found);
    try expectContains(found, "Email Sam");
    try testing.expect(std.mem.find(u8, found, "oat milk") == null);

    const one = (try s.handle("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"get_dictation\",\"arguments\":{\"id\":1}}}")).?;
    defer gpa.free(one);
    try expectContains(one, "Speech model: Parakeet Unified English");
    try expectContains(one, "Written in: 140 ms");

    const missing = (try s.handle("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"get_dictation\",\"arguments\":{\"id\":99}}}")).?;
    defer gpa.free(missing);
    try expectContains(missing, "\"isError\":true");
    const no_model = (try s.handle("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"transcribe_file\",\"arguments\":{\"path\":\"/tmp/x.wav\"}}}")).?;
    defer gpa.free(no_model);
    try expectContains(no_model, "no speech model yet");
    // The history file is as it was: the server only reads.
    var h = History.open(gpa, testing.io, path, 0, null);
    defer h.deinit();
    try testing.expectEqual(@as(usize, 2), h.entries.items.len);
}
