//! The meetings side of `nanowhisper mcp`: three tools that only read the
//! meetings folder (meeting_store.zig), so an agent can find a call, look
//! for what was said in any of them, and read one a stretch at a time.
//!
//!   list_meetings       the newest meetings: id, title, when, how long
//!   search_transcripts  turns containing a phrase, in every meeting or one
//!   get_transcript      a meeting's turns: a time range, one speaker, in
//!                       pages of `max_chars` followed by a cursor
const std = @import("std");
const mcp = @import("mcp.zig");
const store_mod = @import("meeting_store.zig");
const Store = store_mod.Store;
const Manifest = store_mod.Manifest;

/// The tools' entries for tools/list, after the dictation ones.
pub const tools_json =
    \\{"name":"list_meetings","title":"List meetings","description":"Meetings recorded with nanowhisper on this Mac, newest first: id, title, when it began, how long it ran, how many turns were written, and whether it is still being recorded.","inputSchema":{"type":"object","properties":{"limit":{"type":"integer","minimum":1,"maximum":200,"default":20}}},"annotations":{"readOnlyHint":true}},
    \\{"name":"search_transcripts","title":"Search meeting transcripts","description":"Turns of meeting transcripts whose text contains `query` (any capitals), newest meeting first, each with its meeting's id, its time into the meeting and who spoke: You (the microphone) or Them (what the Mac played; Speaker 1, Speaker 2 and so on where their voices were told apart).","inputSchema":{"type":"object","properties":{"query":{"type":"string"},"meeting_id":{"type":"string","description":"Search this meeting only."},"limit":{"type":"integer","minimum":1,"maximum":100,"default":20}},"required":["query"]},"annotations":{"readOnlyHint":true}},
    \\{"name":"get_transcript","title":"Get a meeting's transcript","description":"A meeting's transcript as timed turns, `[m:ss] You: ...` or `[m:ss] Them: ...` (`Speaker 2: ...` where their voices were told apart), in the order spoken. Optionally only a stretch of it (`from_seconds`, `to_seconds` into the meeting) or one speaker. Long transcripts come `max_chars` at a time: the answer ends with the `cursor` to pass for the next part.","inputSchema":{"type":"object","properties":{"meeting_id":{"type":"string"},"from_seconds":{"type":"number","minimum":0},"to_seconds":{"type":"number","minimum":0},"speaker":{"type":"string","enum":["you","them","all"],"default":"all"},"max_chars":{"type":"integer","minimum":200,"maximum":100000,"default":8000},"cursor":{"type":"integer","minimum":0,"description":"From an earlier answer: where to go on."}},"required":["meeting_id"]},"annotations":{"readOnlyHint":true}}
;

/// Answers one of the tools above from the meetings under `data_dir`;
/// null when `name` is not one of them. Allocates with `a`, an arena.
pub fn call(a: std.mem.Allocator, io: std.Io, data_dir: ?[]const u8, name: []const u8, args: std.json.Value) !?[]const u8 {
    const listing = std.mem.eql(u8, name, "list_meetings");
    const searching = std.mem.eql(u8, name, "search_transcripts");
    const reading = std.mem.eql(u8, name, "get_transcript");
    if (!listing and !searching and !reading) return null;
    var store = try Store.init(a, io, data_dir orelse return if (reading) error.NoMeeting else "No meetings yet.");
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;

    if (listing) {
        const limit: usize = @intCast(std.math.clamp(mcp.integer(args, "limit") orelse 20, 1, 200));
        const all = try store.list(a);
        if (all.len == 0) return "No meetings yet.";
        for (all[0..@min(limit, all.len)]) |m| {
            try headline(a, w, m, (try store.turns(a, m.id)).len);
        }
        if (limit < all.len) try w.print("({d} more: raise `limit`.)\n", .{all.len - limit});
        return out.written();
    }

    if (searching) {
        const query = mcp.string(args, "query") orelse return error.BadArguments;
        const only = mcp.string(args, "meeting_id");
        if (only) |id| _ = try store.manifest(a, id);
        const limit: usize = @intCast(std.math.clamp(mcp.integer(args, "limit") orelse 20, 1, 100));
        // One more than asked for, to say whether there are more.
        const hits = try store.search(a, query, only, limit + 1);
        if (hits.len == 0) return "No meeting's transcript contains that.";
        var last: []const u8 = "";
        for (hits[0..@min(limit, hits.len)]) |h| {
            if (!std.mem.eql(u8, last, h.id)) try w.print("{s}[{s}] {s} · {s}\n", .{ if (last.len > 0) "\n" else "", h.id, h.title, mcp.when(a, h.started) });
            last = h.id;
            try store_mod.writeTurn(w, h.turn);
        }
        if (hits.len > limit) try w.writeAll("\n(More match: raise `limit`, or search one meeting with `meeting_id`.)\n");
        return out.written();
    }

    const id = mcp.string(args, "meeting_id") orelse return error.BadArguments;
    const m = try store.manifest(a, id);
    const turns = try store.turns(a, id);
    const from_ms = milliseconds(args, "from_seconds") orelse 0;
    const to_ms = milliseconds(args, "to_seconds") orelse std.math.maxInt(u64);
    const who = mcp.string(args, "speaker") orelse "all";
    const only: ?store_mod.Speaker = if (std.mem.eql(u8, who, "all")) null else std.meta.stringToEnum(store_mod.Speaker, who) orelse return error.BadArguments;
    const most: usize = @intCast(std.math.clamp(mcp.integer(args, "max_chars") orelse 8000, 200, 100_000));
    const begin = std.math.cast(usize, mcp.integer(args, "cursor") orelse 0) orelse return error.BadArguments;

    try headline(a, w, m, turns.len);
    const head = out.written().len;
    var shown: usize = 0;
    var i: usize = @min(begin, turns.len);
    while (i < turns.len) : (i += 1) {
        const t = turns[i];
        if (t.end_ms < from_ms or t.start_ms > to_ms) continue;
        if (only) |speaker| if (t.speaker != speaker) continue;
        const before = out.written().len;
        try store_mod.writeTurn(w, t);
        // A page holds at least one turn, however long: the cursor moves.
        if (shown > 0 and out.written().len - head > most) {
            out.shrinkRetainingCapacity(before);
            try w.print("(More: call again with `cursor` {d}.)\n", .{i});
            return out.written();
        }
        shown += 1;
    }
    if (shown == 0) try w.writeAll(if (turns.len == 0) "(Nothing was said in this meeting.)\n" else "(No turns there.)\n");
    return out.written();
}

/// "[20261201-183105] Standup · 2026-12-01 18:31 · 4:07 · 12 turns"
fn headline(a: std.mem.Allocator, w: *std.Io.Writer, m: Manifest, turns: usize) !void {
    var buf: [16]u8 = undefined;
    try w.print("[{s}] {s} · {s} · {s} · {d} {s}", .{ m.id, m.title, mcp.when(a, m.started), store_mod.clock(&buf, m.duration_ms), turns, if (turns == 1) "turn" else "turns" });
    try w.writeAll(switch (m.state) {
        .done => "\n",
        .recording => " · being recorded\n",
        .finishing => " · its last turns are being written\n",
        .interrupted => " · cut short\n",
    });
}

fn milliseconds(args: std.json.Value, key: []const u8) ?u64 {
    if (args != .object) return null;
    const seconds: f64 = switch (args.object.get(key) orelse return null) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => return null,
    };
    return if (seconds <= 0) 0 else @intFromFloat(@min(seconds, 1e9) * 1000);
}

const testing = std.testing;

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) == null) {
        std.debug.print("\n{s}\n  lacks\n{s}\n", .{ haystack, needle });
        return error.TestExpectedContains;
    }
}

/// The text of a tools/call answer.
fn ask(s: *mcp.Server, a: std.mem.Allocator, comptime name: []const u8, comptime arguments: []const u8) ![]const u8 {
    const reply = (try s.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"" ++ name ++ "\",\"arguments\":" ++ arguments ++ "}}")).?;
    defer s.gpa.free(reply);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, reply, .{});
    return parsed.object.get("result").?.object.get("content").?.array.items[0].object.get("text").?.string;
}

test "meetings are listed, searched and read a stretch at a time, and only read" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(dir);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var s: mcp.Server = .{ .gpa = gpa, .io = testing.io, .history_path = null, .data_dir = dir, .version = "0.1.0" };
    try testing.expectEqualStrings("No meetings yet.", try ask(&s, a, "list_meetings", "{}"));

    var store = try Store.init(gpa, testing.io, dir);
    defer store.deinit();
    var old = try store.create(a, 1_796_000_000, "Planning");
    try store.append(old.id, .{ .start_ms = 1000, .end_ms = 3000, .speaker = .them, .text = "The budget is due Friday." });
    old.state = .done;
    old.duration_ms = 61_000;
    try store.save(old);
    const new = try store.create(a, 1_796_100_000, "Standup");
    const lines = [_]store_mod.Turn{
        .{ .start_ms = 500, .end_ms = 3500, .speaker = .them, .text = "Anything in the way of the \"Zig\" port?" },
        .{ .start_ms = 4000, .end_ms = 6000, .speaker = .you, .text = "Nothing blocking." },
        .{ .start_ms = 65_000, .end_ms = 69_000, .speaker = .them, .text = "Then the budget: who has it?" },
        .{ .start_ms = 70_000, .end_ms = 71_000, .speaker = .you, .text = "I do. I will send it tonight, once the numbers from the last quarter are in and checked." },
    };
    for (lines) |t| try store.append(new.id, t);

    const listed = try ask(&s, a, "list_meetings", "{}");
    try expectContains(listed, "] Standup · ");
    try expectContains(listed, " · 4 turns · being recorded\n");
    try expectContains(listed, " · 1:01 · 1 turn\n");
    try testing.expect(std.mem.find(u8, listed, "Standup").? < std.mem.find(u8, listed, "Planning").?);
    try expectContains(try ask(&s, a, "list_meetings", "{\"limit\":1}"), "(1 more: raise `limit`.)");

    const found = try ask(&s, a, "search_transcripts", "{\"query\":\"BUDGET\"}");
    try expectContains(found, "] Standup · ");
    try expectContains(found, "[1:05] Them: Then the budget: who has it?\n");
    try expectContains(found, "[0:01] Them: The budget is due Friday.\n");
    try testing.expect(std.mem.find(u8, found, "Nothing blocking") == null);
    const narrowed = try ask(&s, a, "search_transcripts", "{\"query\":\"budget\",\"meeting_id\":\"" ++ "20261130-005320" ++ "\"}");
    try testing.expectEqualStrings("20261130-005320", old.id);
    try testing.expect(std.mem.find(u8, narrowed, "Standup") == null);
    try expectContains(try ask(&s, a, "search_transcripts", "{\"query\":\"budget\",\"limit\":1}"), "(More match");
    try testing.expectEqualStrings("No meeting's transcript contains that.", try ask(&s, a, "search_transcripts", "{\"query\":\"llama\"}"));

    const id = "20261201-044000";
    try testing.expectEqualStrings(id, new.id);
    const whole = try ask(&s, a, "get_transcript", "{\"meeting_id\":\"" ++ id ++ "\"}");
    try expectContains(whole, "[0:00] Them: Anything in the way of the \"Zig\" port?\n[0:04] You: Nothing blocking.\n[1:05] Them:");
    try testing.expect(std.mem.find(u8, whole, "cursor") == null);
    // One speaker; a stretch of time (a turn that reaches into it counts).
    const yours = try ask(&s, a, "get_transcript", "{\"meeting_id\":\"" ++ id ++ "\",\"speaker\":\"you\"}");
    try expectContains(yours, "[1:10] You: I do.");
    try testing.expect(std.mem.find(u8, yours, "Them:") == null);
    const late = try ask(&s, a, "get_transcript", "{\"meeting_id\":\"" ++ id ++ "\",\"from_seconds\":60,\"to_seconds\":69.5}");
    try expectContains(late, "[1:05] Them:");
    try testing.expect(std.mem.find(u8, late, "[0:04]") == null and std.mem.find(u8, late, "[1:10]") == null);
    try expectContains(try ask(&s, a, "get_transcript", "{\"meeting_id\":\"" ++ id ++ "\",\"from_seconds\":600}"), "(No turns there.)");

    // A page at a time: each ends with where the next begins.
    const first = try ask(&s, a, "get_transcript", "{\"meeting_id\":\"" ++ id ++ "\",\"max_chars\":200,\"cursor\":0}");
    try expectContains(first, "[1:05] Them:");
    try expectContains(first, "(More: call again with `cursor` 3.)");
    try testing.expect(std.mem.find(u8, first, "I do.") == null);
    const second = try ask(&s, a, "get_transcript", "{\"meeting_id\":\"" ++ id ++ "\",\"max_chars\":200,\"cursor\":3}");
    try expectContains(second, "[1:10] You: I do.");
    try testing.expect(std.mem.find(u8, second, "cursor") == null and std.mem.find(u8, second, "[1:05]") == null);

    // What is not there, and what is not an id.
    for ([_][]const u8{
        (try s.handle("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"get_transcript\",\"arguments\":{\"meeting_id\":\"20200101-000000\"}}}")).?,
        (try s.handle("{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{\"name\":\"get_transcript\",\"arguments\":{\"meeting_id\":\"../../history\"}}}")).?,
        (try s.handle("{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"get_transcript\",\"arguments\":{\"meeting_id\":\"" ++ id ++ "\",\"speaker\":\"everyone\"}}}")).?,
    }) |reply| {
        defer gpa.free(reply);
        try expectContains(reply, "\"isError\":true");
    }
    // Nothing was written by any of it.
    try testing.expectEqual(@as(usize, 2), (try store.list(a)).len);
    try testing.expectEqual(store_mod.State.recording, (try store.manifest(a, id)).state);
    try testing.expectEqual(@as(usize, 4), (try store.turns(a, id)).len);
}
