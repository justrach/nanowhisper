//! Past dictations: what was pasted, what the model first wrote, when, and
//! how long it took. One JSON object a line in a file in the app's data
//! folder, read whole at launch; entries older than the retention chosen
//! in Settings are dropped as it is read and as each new one is added.
const std = @import("std");

pub const Entry = struct {
    id: u64 = 0,
    /// Seconds since 1970.
    at: i64 = 0,
    /// As pasted.
    text: []const u8 = "",
    /// As the model wrote it, when tidying or replacements changed it.
    raw: []const u8 = "",
    /// How long the take was.
    seconds: f32 = 0,
    /// From the key's release to the paste, in milliseconds.
    ms: u32 = 0,
    model: []const u8 = "",
};

/// The most entries kept, whatever the retention.
pub const max_entries = 10_000;

pub const History = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// The file; null keeps history for the run only (tests).
    path: ?[]u8 = null,
    /// Oldest first. Each entry's strings are its own.
    entries: std.ArrayList(Entry) = .empty,
    next_id: u64 = 1,
    /// Goes up with every change: what a view cached of it is stale.
    revision: u64 = 0,

    /// Reads the file at `path` (missing is empty), dropping what is older
    /// than `keep` seconds before `now`.
    pub fn open(gpa: std.mem.Allocator, io: std.Io, path: ?[]const u8, now: i64, keep: ?i64) History {
        var h: History = .{ .gpa = gpa, .io = io };
        const p = path orelse return h;
        h.path = gpa.dupe(u8, p) catch return h;
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(64 << 20)) catch return h;
        defer gpa.free(bytes);
        var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            const parsed = std.json.parseFromSlice(Entry, gpa, line, .{ .ignore_unknown_fields = true }) catch continue;
            defer parsed.deinit();
            h.store(parsed.value) catch break;
        }
        if (h.prune(now, keep)) h.rewrite();
        return h;
    }

    pub fn deinit(h: *History) void {
        for (h.entries.items) |e| h.free(e);
        h.entries.deinit(h.gpa);
        if (h.path) |p| h.gpa.free(p);
    }

    /// Adds a dictation made at `now` (its `id` and `at` are set here) and
    /// drops what `keep` no longer covers. With a retention of 0, nothing
    /// is kept at all.
    pub fn add(h: *History, entry: Entry, now: i64, keep: ?i64) void {
        if (keep != null and keep.? == 0) {
            if (h.entries.items.len > 0) h.clear();
            return;
        }
        var e = entry;
        e.at = now;
        h.store(e) catch return;
        if (h.prune(now, keep)) h.rewrite() else h.append(h.entries.items[h.entries.items.len - 1]);
    }

    pub fn remove(h: *History, id: u64) void {
        for (h.entries.items, 0..) |e, i| if (e.id == id) {
            h.free(h.entries.orderedRemove(i));
            h.revision += 1;
            h.rewrite();
            return;
        };
    }

    pub fn clear(h: *History) void {
        for (h.entries.items) |e| h.free(e);
        h.entries.clearRetainingCapacity();
        h.revision += 1;
        h.rewrite();
    }

    /// The newest entry, if any.
    pub fn last(h: *const History) ?Entry {
        const n = h.entries.items.len;
        return if (n > 0) h.entries.items[n - 1] else null;
    }

    pub fn find(h: *const History, id: u64) ?Entry {
        for (h.entries.items) |e| if (e.id == id) return e;
        return null;
    }

    /// The entries whose text contains `query` (in any capitals), newest
    /// first, as indices into `entries`. All of them for an empty query.
    pub fn search(h: *const History, gpa: std.mem.Allocator, query: []const u8, out: *std.ArrayList(u32)) !void {
        out.clearRetainingCapacity();
        const q = std.mem.trim(u8, query, " ");
        var i = h.entries.items.len;
        while (i > 0) {
            i -= 1;
            if (q.len == 0 or std.ascii.findIgnoreCase(h.entries.items[i].text, q) != null) try out.append(gpa, @intCast(i));
        }
    }

    /// Whether anything was dropped.
    fn prune(h: *History, now: i64, keep_seconds: ?i64) bool {
        var drop: usize = 0;
        if (keep_seconds) |k| {
            while (drop < h.entries.items.len and h.entries.items[drop].at < now - k) drop += 1;
        }
        if (h.entries.items.len - drop > max_entries) drop = h.entries.items.len - max_entries;
        if (drop == 0) return false;
        for (h.entries.items[0..drop]) |e| h.free(e);
        h.entries.replaceRangeAssumeCapacity(0, drop, &.{});
        h.revision += 1;
        return true;
    }

    fn store(h: *History, e: Entry) !void {
        var own = e;
        own.id = h.next_id;
        own.text = try h.gpa.dupe(u8, e.text);
        errdefer h.gpa.free(own.text);
        own.raw = try h.gpa.dupe(u8, e.raw);
        errdefer h.gpa.free(own.raw);
        own.model = try h.gpa.dupe(u8, e.model);
        errdefer h.gpa.free(own.model);
        try h.entries.append(h.gpa, own);
        h.next_id += 1;
        h.revision += 1;
    }

    fn free(h: *History, e: Entry) void {
        h.gpa.free(e.text);
        h.gpa.free(e.raw);
        h.gpa.free(e.model);
    }

    fn append(h: *History, e: Entry) void {
        const p = h.path orelse return;
        const line = std.json.Stringify.valueAlloc(h.gpa, e, .{}) catch return;
        defer h.gpa.free(line);
        const f = std.Io.Dir.cwd().createFile(h.io, p, .{ .truncate = false }) catch return;
        defer f.close(h.io);
        var buf: [1024]u8 = undefined;
        var w = f.writer(h.io, &buf);
        w.seekTo(f.length(h.io) catch return) catch return;
        w.interface.print("{s}\n", .{line}) catch return;
        w.interface.flush() catch {};
    }

    fn rewrite(h: *History) void {
        const p = h.path orelse return;
        var all: std.Io.Writer.Allocating = .init(h.gpa);
        defer all.deinit();
        for (h.entries.items) |e| {
            std.json.Stringify.value(e, .{}, &all.writer) catch return;
            all.writer.writeByte('\n') catch return;
        }
        std.Io.Dir.cwd().writeFile(h.io, .{ .sub_path = p, .data = all.written() }) catch {};
    }
};

const testing = std.testing;

fn tmpFile(tmp: *std.testing.TmpDir, buf: []u8) ![]const u8 {
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    return std.fmt.bufPrint(buf, "{s}/history.jsonl", .{dir});
}

test "history is written as it grows and read back at launch" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmpFile(&tmp, &buf);
    {
        var h = History.open(gpa, testing.io, path, 1000, null);
        defer h.deinit();
        h.add(.{ .text = "First \"quoted\" line", .raw = " first quoted line", .seconds = 2.5, .ms = 420, .model = "base.en" }, 1000, null);
        h.add(.{ .text = "Second\nline" }, 1060, null);
        try testing.expectEqual(@as(usize, 2), h.entries.items.len);
    }
    var h = History.open(gpa, testing.io, path, 2000, null);
    defer h.deinit();
    try testing.expectEqual(@as(usize, 2), h.entries.items.len);
    try testing.expectEqualStrings("First \"quoted\" line", h.entries.items[0].text);
    try testing.expectEqualStrings("base.en", h.entries.items[0].model);
    try testing.expectEqual(@as(u32, 420), h.entries.items[0].ms);
    try testing.expectEqualStrings("Second\nline", h.last().?.text);
    try testing.expectEqual(@as(i64, 1060), h.last().?.at);

    // Removing one rewrites the file.
    h.remove(h.entries.items[0].id);
    var again = History.open(gpa, testing.io, path, 2000, null);
    defer again.deinit();
    try testing.expectEqual(@as(usize, 1), again.entries.items.len);
}

test "retention drops what is too old, and Off keeps nothing" {
    const gpa = testing.allocator;
    var h = History.open(gpa, testing.io, null, 0, null);
    defer h.deinit();
    const day = 24 * 3600;
    h.add(.{ .text = "old" }, 0, day);
    h.add(.{ .text = "newer" }, day / 2, day);
    try testing.expectEqual(@as(usize, 2), h.entries.items.len);
    h.add(.{ .text = "newest" }, day + 10, day);
    try testing.expectEqual(@as(usize, 2), h.entries.items.len);
    try testing.expectEqualStrings("newer", h.entries.items[0].text);
    h.add(.{ .text = "unkept" }, day + 20, 0);
    try testing.expectEqual(@as(usize, 0), h.entries.items.len);
}

test "search: any capitals, newest first" {
    const gpa = testing.allocator;
    var h = History.open(gpa, testing.io, null, 0, null);
    defer h.deinit();
    h.add(.{ .text = "Email Sam about the Zig talk" }, 1, null);
    h.add(.{ .text = "Buy oat milk" }, 2, null);
    h.add(.{ .text = "zig build test passes" }, 3, null);
    var out: std.ArrayList(u32) = .empty;
    defer out.deinit(gpa);
    try h.search(gpa, "ZIG", &out);
    try testing.expectEqualSlices(u32, &.{ 2, 0 }, out.items);
    try h.search(gpa, "  ", &out);
    try testing.expectEqualSlices(u32, &.{ 2, 1, 0 }, out.items);
    try h.search(gpa, "nothing like it", &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);
}
