//! Meetings on disk: a folder each under the app's data folder,
//!
//!   meetings/<id>/manifest.json     id, title, started, ended, duration_ms, state
//!   meetings/<id>/transcript.jsonl  a turn a line: start_ms, end_ms, speaker, text,
//!                                   and voice when theirs were told apart
//!
//! written as the meeting goes (a turn is appended the moment it is
//! transcribed, so a crash loses nothing already written) and read back
//! whole. The audio itself is not kept. What a read returns is allocated
//! with the allocator given, which is meant to be an arena.
const std = @import("std");

pub const Speaker = enum {
    /// The microphone.
    you,
    /// The Mac's sound: everyone else on the call.
    them,

    pub fn label(s: Speaker) []const u8 {
        return if (s == .you) "You" else "Them";
    }
};

pub const Turn = struct {
    /// From the meeting's start to the first and the last sound of the turn.
    start_ms: u64 = 0,
    end_ms: u64 = 0,
    speaker: Speaker = .you,
    text: []const u8 = "",
    /// Which of the people on the other side spoke, counted from one in
    /// the order they were first heard; null when voices were not told
    /// apart, or this one could not be.
    voice: ?u8 = null,

    /// "You", "Them", or "Speaker 2" when their voice is known.
    pub fn name(t: Turn, buf: *[16]u8) []const u8 {
        const v = t.voice orelse return t.speaker.label();
        return if (t.speaker == .them) std.fmt.bufPrint(buf, "Speaker {d}", .{v}) catch "Them" else "You";
    }
};

/// How a turn is written as JSON: a voice not known is left out.
pub const as_json: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };

pub const State = enum {
    recording,
    /// Stopped; the last pieces are still being written.
    finishing,
    done,
    /// The app ended while it was being recorded.
    interrupted,
};

pub const Manifest = struct {
    id: []const u8 = "",
    title: []const u8 = "",
    /// Seconds since 1970.
    started: i64 = 0,
    ended: i64 = 0,
    duration_ms: u64 = 0,
    state: State = .recording,
};

/// A turn found by `search`, with the meeting it is in.
pub const Hit = struct {
    id: []const u8,
    title: []const u8,
    started: i64,
    turn: Turn,
};

/// Ids are made here (digits and a dash) and come back from outside (the
/// command line, an MCP call): nothing that could name another folder.
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 40) return false;
    for (id) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return false;
    return true;
}

pub const Store = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// The `meetings` folder. Owned. Made by the first meeting, not before.
    root: []u8,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, data_dir: []const u8) !Store {
        return .{ .gpa = gpa, .io = io, .root = try std.fs.path.join(gpa, &.{ data_dir, "meetings" }) };
    }

    pub fn deinit(s: *Store) void {
        s.gpa.free(s.root);
    }

    /// A new meeting begun at `now`: its folder, and its manifest written.
    /// The id is the start in UTC ("20261201-183105"), with a suffix if a
    /// meeting already began in that second.
    pub fn create(s: *Store, a: std.mem.Allocator, now: i64, title: []const u8) !Manifest {
        const secs: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, now)) };
        const day = secs.getEpochDay().calculateYearDay();
        const month = day.calculateMonthDay();
        const time = secs.getDaySeconds();
        const base = try std.fmt.allocPrint(a, "{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}", .{
            day.year, month.month.numeric(), @as(u32, month.day_index) + 1, time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(),
        });
        var id: []const u8 = base;
        var n: u32 = 2;
        while (true) : (n += 1) {
            const folder = try s.path(a, id, "");
            if (std.Io.Dir.cwd().access(s.io, folder, .{})) |_| {
                id = try std.fmt.allocPrint(a, "{s}-{d}", .{ base, n });
            } else |_| {
                try std.Io.Dir.cwd().createDirPath(s.io, folder);
                break;
            }
        }
        const m: Manifest = .{ .id = id, .title = try a.dupe(u8, title), .started = now, .ended = now };
        try s.save(m);
        return m;
    }

    /// Writes the meeting's manifest over the one there.
    pub fn save(s: *Store, m: Manifest) !void {
        if (!validId(m.id)) return error.NoMeeting;
        const p = try s.path(s.gpa, m.id, "manifest.json");
        defer s.gpa.free(p);
        const json = try std.json.Stringify.valueAlloc(s.gpa, m, .{ .whitespace = .indent_2 });
        defer s.gpa.free(json);
        try std.Io.Dir.cwd().writeFile(s.io, .{ .sub_path = p, .data = json });
    }

    /// Adds a turn to the end of the meeting's transcript.
    pub fn append(s: *Store, id: []const u8, turn: Turn) !void {
        if (!validId(id)) return error.NoMeeting;
        const p = try s.path(s.gpa, id, "transcript.jsonl");
        defer s.gpa.free(p);
        const line = try std.json.Stringify.valueAlloc(s.gpa, turn, as_json);
        defer s.gpa.free(line);
        const f = try std.Io.Dir.cwd().createFile(s.io, p, .{ .truncate = false });
        defer f.close(s.io);
        var buf: [1024]u8 = undefined;
        var w = f.writer(s.io, &buf);
        try w.seekTo(try f.length(s.io));
        try w.interface.print("{s}\n", .{line});
        try w.interface.flush();
    }

    /// Every meeting's manifest, the newest first. Empty when there are none.
    pub fn list(s: *Store, a: std.mem.Allocator) ![]Manifest {
        var out: std.ArrayList(Manifest) = .empty;
        var dir = std.Io.Dir.cwd().openDir(s.io, s.root, .{ .iterate = true }) catch return out.items;
        defer dir.close(s.io);
        var it = dir.iterate();
        while (it.next(s.io) catch null) |entry| {
            if (entry.kind != .directory or !validId(entry.name)) continue;
            try out.append(a, s.manifest(a, entry.name) catch continue);
        }
        std.mem.sort(Manifest, out.items, {}, struct {
            fn newer(_: void, x: Manifest, y: Manifest) bool {
                return if (x.started != y.started) x.started > y.started else std.mem.order(u8, x.id, y.id) == .gt;
            }
        }.newer);
        return out.items;
    }

    pub fn manifest(s: *Store, a: std.mem.Allocator, id: []const u8) !Manifest {
        if (!validId(id)) return error.NoMeeting;
        const p = try s.path(a, id, "manifest.json");
        const bytes = std.Io.Dir.cwd().readFileAlloc(s.io, p, a, .limited(1 << 20)) catch return error.NoMeeting;
        var m = std.json.parseFromSliceLeaky(Manifest, a, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return error.NoMeeting;
        // The folder's name is the id, whatever the file says.
        m.id = try a.dupe(u8, id);
        return m;
    }

    /// The meeting's turns in the order they were spoken. (They are written
    /// in the order they were transcribed, which two voices can swap.)
    pub fn turns(s: *Store, a: std.mem.Allocator, id: []const u8) ![]Turn {
        if (!validId(id)) return error.NoMeeting;
        var out: std.ArrayList(Turn) = .empty;
        const p = try s.path(a, id, "transcript.jsonl");
        const bytes = std.Io.Dir.cwd().readFileAlloc(s.io, p, a, .limited(256 << 20)) catch return out.items;
        var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            const t = std.json.parseFromSliceLeaky(Turn, a, line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
            try out.append(a, t);
        }
        std.mem.sort(Turn, out.items, {}, struct {
            fn earlier(_: void, x: Turn, y: Turn) bool {
                return x.start_ms < y.start_ms;
            }
        }.earlier);
        return out.items;
    }

    /// The turns whose text contains `query` (in any capitals), the newest
    /// meeting first and each meeting's in order; `limit` at most, and only
    /// in the meeting `only` when that is given.
    pub fn search(s: *Store, a: std.mem.Allocator, query: []const u8, only: ?[]const u8, limit: usize) ![]Hit {
        var out: std.ArrayList(Hit) = .empty;
        const q = std.mem.trim(u8, query, " ");
        if (q.len == 0) return out.items;
        for (try s.list(a)) |m| {
            if (only) |id| if (!std.mem.eql(u8, id, m.id)) continue;
            for (try s.turns(a, m.id)) |t| {
                if (std.ascii.findIgnoreCase(t.text, q) == null) continue;
                if (out.items.len >= limit) return out.items;
                try out.append(a, .{ .id = m.id, .title = m.title, .started = m.started, .turn = t });
            }
        }
        return out.items;
    }

    /// Deletes the meeting: its folder and all in it.
    pub fn remove(s: *Store, id: []const u8) void {
        if (!validId(id)) return;
        const p = s.path(s.gpa, id, "") catch return;
        defer s.gpa.free(p);
        std.Io.Dir.cwd().deleteTree(s.io, p) catch {};
    }

    /// At launch: a meeting still marked as being recorded was cut short
    /// by the app ending. It ends where its last turn does.
    pub fn recover(s: *Store) void {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        for (s.list(a) catch return) |found| {
            if (found.state != .recording and found.state != .finishing) continue;
            var m = found;
            const said = s.turns(a, m.id) catch &.{};
            if (m.duration_ms == 0 and said.len > 0) m.duration_ms = said[said.len - 1].end_ms;
            if (m.ended <= m.started) m.ended = m.started + @as(i64, @intCast(m.duration_ms / 1000));
            m.state = .interrupted;
            s.save(m) catch {};
        }
    }

    fn path(s: *Store, a: std.mem.Allocator, id: []const u8, file: []const u8) ![]u8 {
        return if (file.len == 0) std.fs.path.join(a, &.{ s.root, id }) else std.fs.path.join(a, &.{ s.root, id, file });
    }
};

/// "4:07", or "1:02:03" past the hour.
pub fn clock(buf: []u8, ms: u64) []const u8 {
    const s = ms / 1000;
    return if (s >= 3600)
        std.fmt.bufPrint(buf, "{d}:{d:0>2}:{d:0>2}", .{ s / 3600, s / 60 % 60, s % 60 }) catch ""
    else
        std.fmt.bufPrint(buf, "{d}:{d:0>2}", .{ s / 60, s % 60 }) catch "";
}

/// A turn as a line of text: "[4:07] You: Sounds good."
pub fn writeTurn(w: *std.Io.Writer, t: Turn) !void {
    var buf: [16]u8 = undefined;
    var who: [16]u8 = undefined;
    try w.print("[{s}] {s}: {s}\n", .{ clock(&buf, t.start_ms), t.name(&who), t.text });
}

const testing = std.testing;

fn tmpStore(tmp: *std.testing.TmpDir) !Store {
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    return Store.init(testing.allocator, testing.io, dir);
}

test "a meeting is written as it goes and read back in the order spoken" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = try tmpStore(&tmp);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Nothing yet, and no folder made by looking.
    try testing.expectEqual(@as(usize, 0), (try s.list(a)).len);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, s.root, .{}));

    var m = try s.create(a, 1_796_150_465, "Weekly \"sync\"");
    try testing.expectEqualStrings("20261201-184105", m.id);
    // Transcribed out of order: the reply was shorter and came back first.
    try s.append(m.id, .{ .start_ms = 4200, .end_ms = 5100, .speaker = .you, .text = "Sounds good." });
    try s.append(m.id, .{ .start_ms = 300, .end_ms = 3900, .speaker = .them, .text = "Shall we start with the \"Zig\" port?\nIt builds." });
    m.state = .done;
    m.ended = m.started + 6;
    m.duration_ms = 6000;
    try s.save(m);

    const back = try s.manifest(a, m.id);
    try testing.expectEqualStrings("Weekly \"sync\"", back.title);
    try testing.expectEqual(State.done, back.state);
    try testing.expectEqual(@as(u64, 6000), back.duration_ms);
    const said = try s.turns(a, m.id);
    try testing.expectEqual(@as(usize, 2), said.len);
    try testing.expectEqual(Speaker.them, said[0].speaker);
    try testing.expectEqualStrings("Shall we start with the \"Zig\" port?\nIt builds.", said[0].text);
    try testing.expectEqual(@as(u64, 4200), said[1].start_ms);

    // The file is what the README says: a JSON object a line, speakers by name.
    const p = try s.path(a, m.id, "transcript.jsonl");
    const raw = try std.Io.Dir.cwd().readFileAlloc(testing.io, p, a, .limited(1 << 20));
    try testing.expect(std.mem.startsWith(u8, raw, "{\"start_ms\":4200,\"end_ms\":5100,\"speaker\":\"you\",\"text\":\"Sounds good.\"}\n"));

    // A voice told apart is written with its turn, and read back.
    try s.append(m.id, .{ .start_ms = 6000, .end_ms = 7000, .speaker = .them, .text = "Next.", .voice = 2 });
    const again = try s.turns(a, m.id);
    try testing.expectEqual(@as(?u8, 2), again[2].voice);
    try testing.expectEqual(@as(?u8, null), again[0].voice);
    const now = try std.Io.Dir.cwd().readFileAlloc(testing.io, p, a, .limited(1 << 20));
    try testing.expect(std.mem.endsWith(u8, now, "\"text\":\"Next.\",\"voice\":2}\n"));
}

test "meetings list newest first, search in any capitals, and delete" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = try tmpStore(&tmp);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const old = try s.create(a, 1_796_000_000, "Planning");
    try s.append(old.id, .{ .start_ms = 0, .end_ms = 900, .speaker = .them, .text = "The budget is due Friday." });
    try s.append(old.id, .{ .start_ms = 1000, .end_ms = 1900, .speaker = .you, .text = "I'll send the BUDGET tonight." });
    const new = try s.create(a, 1_796_100_000, "Standup");
    try s.append(new.id, .{ .start_ms = 0, .end_ms = 900, .speaker = .you, .text = "Nothing blocking." });
    // Two begun in one second are still two.
    const twin = try s.create(a, 1_796_100_000, "Standup again");
    try testing.expect(!std.mem.eql(u8, new.id, twin.id));
    try testing.expect(validId(twin.id));

    const all = try s.list(a);
    try testing.expectEqual(@as(usize, 3), all.len);
    try testing.expectEqualStrings("Planning", all[2].title);

    const hits = try s.search(a, "budget", null, 10);
    try testing.expectEqual(@as(usize, 2), hits.len);
    try testing.expectEqualStrings("Planning", hits[0].title);
    try testing.expectEqual(Speaker.you, hits[1].turn.speaker);
    try testing.expectEqual(@as(usize, 1), (try s.search(a, "budget", null, 1)).len);
    try testing.expectEqual(@as(usize, 0), (try s.search(a, "budget", new.id, 10)).len);
    try testing.expectEqual(@as(usize, 0), (try s.search(a, "  ", null, 10)).len);

    s.remove(old.id);
    try testing.expectEqual(@as(usize, 2), (try s.list(a)).len);
    try testing.expectError(error.NoMeeting, s.manifest(a, old.id));
}

test "an id from outside cannot name another folder" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = try tmpStore(&tmp);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(!validId("../history") and !validId("") and !validId("a/b") and !validId("."));
    try testing.expectError(error.NoMeeting, s.manifest(a, ".."));
    try testing.expectError(error.NoMeeting, s.turns(a, "../.."));
    try testing.expectError(error.NoMeeting, s.append("../x", .{}));
    s.remove("..");
    try tmp.dir.access(testing.io, ".", .{});
}

test "a meeting the app died in is marked as cut short, where its last turn ends" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = try tmpStore(&tmp);
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try s.create(a, 1_796_000_000, "Cut short");
    try s.append(m.id, .{ .start_ms = 1000, .end_ms = 62_500, .speaker = .them, .text = "And then" });
    s.recover();
    const back = try s.manifest(a, m.id);
    try testing.expectEqual(State.interrupted, back.state);
    try testing.expectEqual(@as(u64, 62_500), back.duration_ms);
    try testing.expectEqual(@as(i64, 1_796_000_062), back.ended);
}

test "the clock" {
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("0:00", clock(&buf, 999));
    try testing.expectEqualStrings("4:07", clock(&buf, 247_300));
    try testing.expectEqualStrings("1:02:03", clock(&buf, 3_723_000));
    var line: std.Io.Writer.Allocating = .init(testing.allocator);
    defer line.deinit();
    try writeTurn(&line.writer, .{ .start_ms = 247_300, .end_ms = 249_000, .speaker = .them, .text = "Sounds good." });
    try testing.expectEqualStrings("[4:07] Them: Sounds good.\n", line.written());
    try writeTurn(&line.writer, .{ .start_ms = 250_000, .end_ms = 251_000, .speaker = .them, .text = "Agreed.", .voice = 2 });
    try testing.expect(std.mem.endsWith(u8, line.written(), "[4:10] Speaker 2: Agreed.\n"));
}
