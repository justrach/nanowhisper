//! The speech models on offer and where they live: Parakeet checkpoints
//! (a folder each: config.json and model.safetensors) in the app's data
//! folder. One is fetched once, as the file NVIDIA's model is published in
//! for transcribe.cpp, checked against its known SHA-256, and re-containered
//! by nanoattention's converter into the form its kernels map. Or any such
//! folder the user points at. After the download nothing leaves this Mac.
const std = @import("std");
const asr = @import("parakeet");

pub const Model = struct {
    /// The checkpoint folder's name.
    id: []const u8,
    title: []const u8,
    about: []const u8,
    /// The download's size in megabytes, about.
    mb: u32,
    /// The published GGUF, pinned to a revision, and its SHA-256.
    url: []const u8,
    sha256: []const u8,
};

pub const catalog = [_]Model{
    .{
        .id = "parakeet-unified-en-0.6b",
        .title = "Parakeet Unified English",
        .about = "NVIDIA's 0.6B English model. Writes capitals and punctuation, and runs about 70 times faster than you speak.",
        .mb = 698,
        .url = "https://huggingface.co/handy-computer/parakeet-unified-en-0.6b-gguf/resolve/7e948f21b7bdbac698d3318db9d350f1096f3b6c/parakeet-unified-en-0.6b-Q8_0.gguf",
        .sha256 = "4b50b6dd862bf6e346929aaf4f5eaacec003bfa3f56462d6c874b41ef2f38795",
    },
};

pub const recommended = 0;

pub fn find(id: []const u8) ?usize {
    for (catalog, 0..) |m, i| if (std.mem.eql(u8, m.id, id)) return i;
    return null;
}

/// A model chosen by its folder rather than from the catalog.
pub fn isFile(id: []const u8) bool {
    return id.len > 0 and id[0] == '/';
}

pub const Phase = enum(u8) { idle, running, done, failed, canceled };

/// Called from the download's thread as it ends.
pub const Notify = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque) void,
};

pub const Library = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// The folder the models are kept in. Owned.
    dir: []u8,
    notify: ?Notify = null,
    /// The download in hand: one at a time.
    phase: std.atomic.Value(Phase) = .init(.idle),
    downloading: usize = 0,
    pid: std.atomic.Value(i32) = .init(0),
    thread: ?std.Thread = null,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, data_dir: []const u8) !Library {
        const dir = try std.fs.path.join(gpa, &.{ data_dir, "models" });
        std.Io.Dir.cwd().createDirPath(io, dir) catch {};
        return .{ .gpa = gpa, .io = io, .dir = dir };
    }

    pub fn deinit(l: *Library) void {
        l.cancel();
        if (l.thread) |t| t.join();
        l.gpa.free(l.dir);
    }

    /// Where a model's checkpoint is: the catalog's in the models folder,
    /// a chosen folder where it is. The caller frees it.
    pub fn path(l: *const Library, gpa: std.mem.Allocator, id: []const u8) ![]u8 {
        if (isFile(id)) return gpa.dupe(u8, id);
        return std.fs.path.join(gpa, &.{ l.dir, id });
    }

    /// Whether the model's checkpoint is there to load: its weights and
    /// its config.
    pub fn installed(l: *const Library, id: []const u8) bool {
        if (id.len == 0) return false;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const folder = if (isFile(id)) id else std.fmt.bufPrint(&buf, "{s}/{s}", .{ l.dir, id }) catch return false;
        var file: [std.fs.max_path_bytes]u8 = undefined;
        const weights = std.fmt.bufPrint(&file, "{s}/model.safetensors", .{folder}) catch return false;
        const st = std.Io.Dir.cwd().statFile(l.io, weights, .{}) catch return false;
        if (st.kind != .file or st.size < 1 << 20) return false;
        const config = std.fmt.bufPrint(&file, "{s}/config.json", .{folder}) catch return false;
        std.Io.Dir.cwd().access(l.io, config, .{}) catch return false;
        return true;
    }

    /// Starts fetching catalog entry `index`. False while another runs.
    pub fn download(l: *Library, index: usize) bool {
        if (l.phase.load(.acquire) == .running) return false;
        if (l.thread) |t| t.join();
        l.thread = null;
        l.downloading = index;
        l.phase.store(.running, .release);
        l.thread = std.Thread.spawn(.{}, fetch, .{l}) catch {
            l.phase.store(.failed, .release);
            return false;
        };
        return true;
    }

    /// Stops the download in hand; what was fetched is thrown away.
    pub fn cancel(l: *Library) void {
        if (l.phase.load(.acquire) != .running) return;
        l.phase.store(.canceled, .release);
        const pid = l.pid.load(.acquire);
        if (pid > 0) _ = std.c.kill(pid, std.c.SIG.TERM);
    }

    /// How much of the download is here, 0 to 1 (by the catalog's size,
    /// so about).
    pub fn progress(l: *const Library) f32 {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const part = std.fmt.bufPrint(&buf, "{s}/{s}.gguf.part", .{ l.dir, catalog[l.downloading].id }) catch return 0;
        const st = std.Io.Dir.cwd().statFile(l.io, part, .{}) catch return 0;
        const want = @as(f32, @floatFromInt(catalog[l.downloading].mb)) * 1024 * 1024;
        return @min(0.99, @as(f32, @floatFromInt(st.size)) / want);
    }

    fn fetch(l: *Library) void {
        const ok = l.fetchModel() catch false;
        // A cancel stays a cancel, however curl ended.
        if (l.phase.load(.acquire) == .running) l.phase.store(if (ok) .done else .failed, .release);
        l.pid.store(0, .release);
        if (l.notify) |n| n.func(n.ctx);
    }

    /// Fetch, check, convert: the checkpoint folder appears only whole.
    fn fetchModel(l: *Library) !bool {
        const m = catalog[l.downloading];
        const final = try l.path(l.gpa, m.id);
        defer l.gpa.free(final);
        const part = try std.fmt.allocPrint(l.gpa, "{s}.gguf.part", .{final});
        defer l.gpa.free(part);
        defer std.Io.Dir.deleteFileAbsolute(l.io, part) catch {};

        var child = try std.process.spawn(l.io, .{
            .argv = &.{ "/usr/bin/curl", "-fsSL", "--proto", "=https", "--tlsv1.2", "--connect-timeout", "20", "-o", part, m.url },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        l.pid.store(@intCast(child.id.?), .release);
        // Canceled as curl started: it would not have been told.
        if (l.phase.load(.acquire) == .canceled) _ = std.c.kill(child.id.?, std.c.SIG.TERM);
        const term = try child.wait(l.io);
        if (term != .exited or term.exited != 0) return false;
        if (l.phase.load(.acquire) != .running) return false;
        if (!try sameHash(l.io, part, m.sha256)) return false;

        // Converted beside its place, then moved there.
        const staging = try std.fmt.allocPrint(l.gpa, "{s}.new", .{final});
        defer l.gpa.free(staging);
        std.Io.Dir.cwd().deleteTree(l.io, staging) catch {};
        errdefer std.Io.Dir.cwd().deleteTree(l.io, staging) catch {};
        try asr.convert(l.gpa, l.io, part, staging);
        std.Io.Dir.cwd().deleteTree(l.io, final) catch {};
        try std.Io.Dir.renameAbsolute(staging, final, l.io);
        return true;
    }
};

/// Whether the file's SHA-256 is `want` (hex, lowercase).
fn sameHash(io: std.Io, file_path: []const u8, want: []const u8) !bool {
    const file = try std.Io.Dir.cwd().openFile(io, file_path, .{});
    defer file.close(io);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [1 << 16]u8 = undefined;
    var reader = file.readerStreaming(io, &.{});
    while (true) {
        const n = reader.interface.readSliceShort(&buf) catch return false;
        if (n == 0) break;
        hasher.update(buf[0..n]);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.mem.eql(u8, &hex, want);
}

const testing = std.testing;

test "a checkpoint is a folder with its weights and its config" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(dir);
    var l = try Library.init(gpa, testing.io, dir);
    defer l.deinit();

    const id = catalog[recommended].id;
    const p = try l.path(gpa, id);
    defer gpa.free(p);
    try testing.expect(std.mem.endsWith(u8, p, "/models/parakeet-unified-en-0.6b"));
    try testing.expect(!l.installed(id));
    try testing.expect(!l.installed(""));

    try std.Io.Dir.cwd().createDirPath(testing.io, p);
    const weights = try std.fs.path.join(gpa, &.{ p, "model.safetensors" });
    defer gpa.free(weights);
    const config = try std.fs.path.join(gpa, &.{ p, "config.json" });
    defer gpa.free(config);
    // Weights are megabytes: a stub is not a model, nor are weights without a config.
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = weights, .data = "stub" });
    try testing.expect(!l.installed(id));
    const big = try gpa.alloc(u8, (1 << 20) + 1);
    defer gpa.free(big);
    @memset(big, 0);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = weights, .data = big });
    try testing.expect(!l.installed(id));
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = config, .data = "{}" });
    try testing.expect(l.installed(id));
    // The same folder, chosen by hand.
    try testing.expect(l.installed(p));
    try testing.expect(isFile(p));
    try testing.expectEqual(@as(?usize, recommended), find(id));
}

test "a download is checked against its published hash" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(dir);
    const file = try std.fs.path.join(gpa, &.{ dir, "abc" });
    defer gpa.free(file);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = file, .data = "abc" });
    try testing.expect(try sameHash(testing.io, file, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"));
    try testing.expect(!try sameHash(testing.io, file, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ae"));
}
