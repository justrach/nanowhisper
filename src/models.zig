//! The models on offer and where they live: checkpoints (a folder each:
//! config.json and model.safetensors) in the app's data folder. The
//! speech model is fetched once, as the file NVIDIA's model is published in
//! for transcribe.cpp, checked against its known SHA-256, and re-containered
//! by nanoattention's converter into the form its kernels map; or it is any
//! such folder the user points at. The clean-up model's files are fetched
//! as they are published, each checked the same way; the voice model's
//! one file is re-containered as the speech model's is. After the
//! downloads nothing leaves this Mac.
const std = @import("std");
const asr = @import("parakeet");
const voice = @import("voice");

pub const Kind = enum { speech, cleanup, voices };

/// One of a model's published files, and its SHA-256.
pub const File = struct { name: []const u8, sha256: []const u8 };

pub const Model = struct {
    kind: Kind = .speech,
    /// The checkpoint folder's name.
    id: []const u8,
    title: []const u8,
    about: []const u8,
    /// The download's size in megabytes, about.
    mb: u32,
    /// The one published file (a GGUF for speech, an ONNX file for voices),
    /// pinned, and its SHA-256; or, with `files`, the folder they are
    /// published in (ending in a slash).
    url: []const u8,
    sha256: []const u8 = "",
    files: []const File = &.{},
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
    .{
        .kind = .cleanup,
        .id = "lfm3-1.7b-mlx-4bit",
        .title = "LFM3 1.7B",
        .about = "Liquid AI's small language model, to tidy what you dictated: fillers out, punctuation right. Free to use, except commercially by organisations with $10M or more in yearly revenue (LFM Open License).",
        .mb = 945,
        .url = "https://huggingface.co/LiquidAI/LFM3-1.7B-MLX-4bit/resolve/91f34088d6946482cbcae11b85d4657093618c34/",
        .files = &.{
            .{ .name = "config.json", .sha256 = "7df2ea819f9a31b770192a0a9dc1b7953a7dd8c41b816cc3905bbec99ef332bd" },
            .{ .name = "tokenizer.json", .sha256 = "41927bd314d17d7d7fadb44e10cd0919f7b71528d7741596d8cbd15c6945ec44" },
            .{ .name = "model.safetensors", .sha256 = "1be5bf672013cd91aa62148f77c5eea8d2784a95845d5fe826e08c7b84823815" },
        },
    },
    .{
        .kind = .voices,
        .id = "campplus-voices",
        .title = "CAM++ voices",
        .about = "Tells the people on the other side of a meeting apart by their voices. From 3D-Speaker (Alibaba DAMO Academy), Apache-2.0.",
        .mb = 27,
        .url = "https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx",
        .sha256 = "53cab20ba8f2eb2f6e2d89ecc18e88ef3222169b61b4419cbc13666744a4574b",
    },
};

/// The speech model offered first, the clean-up model, and the voice model.
pub const recommended = 0;
pub const cleanup = 1;
pub const voices = 2;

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
        const m = catalog[l.downloading];
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        var have: u64 = 0;
        if (m.files.len == 0) {
            const part = std.fmt.bufPrint(&buf, "{s}/{s}.part", .{ l.dir, m.id }) catch return 0;
            have = (std.Io.Dir.cwd().statFile(l.io, part, .{}) catch return 0).size;
        } else for (m.files) |f| {
            // Whole, or still arriving.
            for ([_][]const u8{ "", ".part" }) |suffix| {
                const file = std.fmt.bufPrint(&buf, "{s}/{s}.new/{s}{s}", .{ l.dir, m.id, f.name, suffix }) catch continue;
                if (std.Io.Dir.cwd().statFile(l.io, file, .{})) |st| have += st.size else |_| {}
            }
        }
        const want = @as(f32, @floatFromInt(m.mb)) * 1024 * 1024;
        return @min(0.99, @as(f32, @floatFromInt(have)) / want);
    }

    fn fetch(l: *Library) void {
        const ok = l.fetchModel() catch false;
        // A cancel stays a cancel, however curl ended.
        if (l.phase.load(.acquire) == .running) l.phase.store(if (ok) .done else .failed, .release);
        l.pid.store(0, .release);
        if (l.notify) |n| n.func(n.ctx);
    }

    /// Fetches `url` to `dest` and checks it; false when it did not arrive whole.
    fn fetchFile(l: *Library, url: []const u8, dest: []const u8, sha256: []const u8) !bool {
        var child = try std.process.spawn(l.io, .{
            .argv = &.{ "/usr/bin/curl", "-fsSL", "--proto", "=https", "--tlsv1.2", "--connect-timeout", "20", "-o", dest, url },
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
        return sameHash(l.io, dest, sha256);
    }

    /// Fetch, check, convert: the checkpoint folder appears only whole.
    fn fetchModel(l: *Library) !bool {
        const m = catalog[l.downloading];
        const final = try l.path(l.gpa, m.id);
        defer l.gpa.free(final);
        // Made beside its place, then moved there.
        const staging = try std.fmt.allocPrint(l.gpa, "{s}.new", .{final});
        defer l.gpa.free(staging);
        std.Io.Dir.cwd().deleteTree(l.io, staging) catch {};
        errdefer std.Io.Dir.cwd().deleteTree(l.io, staging) catch {};

        if (m.files.len == 0) {
            const part = try std.fmt.allocPrint(l.gpa, "{s}.part", .{final});
            defer l.gpa.free(part);
            defer std.Io.Dir.deleteFileAbsolute(l.io, part) catch {};
            if (!try l.fetchFile(m.url, part, m.sha256)) return false;
            if (m.kind == .voices) try voice.convert(l.gpa, l.io, part, staging) else try asr.convert(l.gpa, l.io, part, staging);
        } else {
            try std.Io.Dir.cwd().createDirPath(l.io, staging);
            for (m.files) |f| {
                const url = try std.fmt.allocPrint(l.gpa, "{s}{s}", .{ m.url, f.name });
                defer l.gpa.free(url);
                const part = try std.fmt.allocPrint(l.gpa, "{s}/{s}.part", .{ staging, f.name });
                defer l.gpa.free(part);
                const whole = try std.fmt.allocPrint(l.gpa, "{s}/{s}", .{ staging, f.name });
                defer l.gpa.free(whole);
                if (!try l.fetchFile(url, part, f.sha256)) {
                    std.Io.Dir.cwd().deleteTree(l.io, staging) catch {};
                    return false;
                }
                try std.Io.Dir.renameAbsolute(part, whole, l.io);
            }
        }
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
