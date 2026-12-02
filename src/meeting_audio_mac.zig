//! A meeting's two streams of sound, both as the speech model wants them
//! (16 kHz, one channel, floats):
//!
//! `Microphone` is your side: an AudioQueue of its own beside dictation's,
//! which goes on working during a meeting.
//!
//! `SystemAudio` is the other side: everything the Mac plays, taken with a
//! Core Audio process tap (macOS 14.2 and later). A tap is read through an
//! aggregate device made for it, private to this process: the tap is one
//! of its inputs, and the Mac's output device gives it its clock. Its IO
//! procedure runs on Core Audio's real-time thread, where the channels are
//! mixed to one and left, at the device's rate, in a buffer made
//! beforehand; `drain`, on the main thread, brings them to 16 kHz. The
//! first use asks for the system's permission to record the Mac's sound
//! (NSAudioCaptureUsageDescription); until it is given, the tap is silent.
//!
//! Neither wakes anything: whoever records drains both, a few times a second.
const std = @import("std");
const nanoui = @import("nanoui");
const objc = nanoui.objc;
const audio = @import("audio_mac.zig");
const Resampler = @import("resample.zig").Resampler;

pub const sample_rate = 16000;

// ----- Core Audio, as audio_mac.zig declares it -----

const StreamDescription = extern struct {
    sample_rate: f64,
    format_id: u32,
    format_flags: u32,
    bytes_per_packet: u32,
    frames_per_packet: u32,
    bytes_per_frame: u32,
    channels_per_frame: u32,
    bits_per_channel: u32,
    reserved: u32 = 0,
};

const QueueBuffer = extern struct {
    capacity: u32,
    data: [*]u8,
    byte_size: u32,
    user_data: ?*anyopaque,
    packet_capacity: u32,
    packets: ?*anyopaque,
    packet_count: u32,
};

const Queue = *opaque {};
const InputCallback = *const fn (user: ?*anyopaque, queue: Queue, buffer: *QueueBuffer, start: ?*const anyopaque, packets: u32, descs: ?*const anyopaque) callconv(.c) void;

extern "c" fn AudioQueueNewInput(format: *const StreamDescription, callback: InputCallback, user: ?*anyopaque, run_loop: ?*anyopaque, mode: ?*anyopaque, flags: u32, out: *?Queue) i32;
extern "c" fn AudioQueueAllocateBuffer(queue: Queue, bytes: u32, out: *?*QueueBuffer) i32;
extern "c" fn AudioQueueEnqueueBuffer(queue: Queue, buffer: *QueueBuffer, packets: u32, descs: ?*const anyopaque) i32;
extern "c" fn AudioQueueStart(queue: Queue, start: ?*const anyopaque) i32;
extern "c" fn AudioQueueStop(queue: Queue, immediate: bool) i32;
extern "c" fn AudioQueueDispose(queue: Queue, immediate: bool) i32;
extern "c" fn AudioQueueSetProperty(queue: Queue, id: u32, data: *const anyopaque, size: u32) i32;

const Address = extern struct { selector: u32, scope: u32 = fourcc("glob"), element: u32 = 0 };
extern "c" fn AudioObjectGetPropertyData(object: u32, address: *const Address, qualifier_size: u32, qualifier: ?*const anyopaque, size: *u32, data: *anyopaque) i32;
extern "c" fn CFRelease(ref: *anyopaque) void;

/// One of an AudioBufferList's buffers: `channels` interleaved in `data`.
pub const Buffer = extern struct { channels: u32, byte_size: u32, data: ?[*]const u8 };
const BufferList = extern struct { count: u32, buffers: [1]Buffer };
const IoProc = *const fn (device: u32, now: ?*const anyopaque, input: ?*const BufferList, input_time: ?*const anyopaque, output: ?*anyopaque, output_time: ?*const anyopaque, user: ?*anyopaque) callconv(.c) i32;

extern "c" fn AudioHardwareCreateAggregateDevice(description: objc.Object, out: *u32) i32;
extern "c" fn AudioHardwareDestroyAggregateDevice(device: u32) i32;
extern "c" fn AudioDeviceCreateIOProcID(device: u32, proc: IoProc, user: ?*anyopaque, out: *?*anyopaque) i32;
extern "c" fn AudioDeviceDestroyIOProcID(device: u32, proc: *anyopaque) i32;
extern "c" fn AudioDeviceStart(device: u32, proc: ?*anyopaque) i32;
extern "c" fn AudioDeviceStop(device: u32, proc: ?*anyopaque) i32;

// The tap's own calls and class came with macOS 14.2: looked up as the
// program runs, so that it still opens on a Mac without them.
extern "c" fn dlsym(handle: ?*anyopaque, symbol: [*:0]const u8) ?*anyopaque;
extern "c" fn objc_getClass(name: [*:0]const u8) ?objc.Class;
extern "c" fn getpid() c_int;
const CreateTap = *const fn (description: objc.Object, out: *u32) callconv(.c) i32;
const DestroyTap = *const fn (tap: u32) callconv(.c) i32;

// A lock a thread without an `Io` can take (the queue's, Core Audio's).
extern "c" fn os_unfair_lock_lock(lock: *u32) void;
extern "c" fn os_unfair_lock_unlock(lock: *u32) void;

const system_object: u32 = 1;

/// Your side of a meeting. Buffers arrive on the queue's own thread and
/// wait, under a lock, for `drain`.
pub const Microphone = struct {
    gpa: std.mem.Allocator = std.heap.c_allocator,
    queue: ?Queue = null,
    lock: u32 = 0,
    samples: std.ArrayList(f32) = .empty,
    /// The queue is open; buffers that arrive after it closes are dropped.
    running: std.atomic.Value(bool) = .init(false),
    /// Something above silence has been heard since `start`.
    heard: std.atomic.Value(bool) = .init(false),
    /// How loud the last buffer was, 0 to 1 (`audio.loudness`): for a meter.
    level: std.atomic.Value(f32) = .init(0),

    /// More than this waiting means nobody is draining: the oldest goes.
    const most = sample_rate * 60;
    const frames_per_buffer = 1024;

    pub fn start(m: *Microphone) !void {
        if (m.queue != null) return;
        const format: StreamDescription = .{
            .sample_rate = sample_rate,
            .format_id = fourcc("lpcm"),
            .format_flags = 1 | 8, // float, packed
            .bytes_per_packet = 4,
            .frames_per_packet = 1,
            .bytes_per_frame = 4,
            .channels_per_frame = 1,
            .bits_per_channel = 32,
        };
        var queue: ?Queue = null;
        if (AudioQueueNewInput(&format, &onBuffer, m, null, null, 0, &queue) != 0) return error.NoMicrophone;
        const q = queue orelse return error.NoMicrophone;
        errdefer _ = AudioQueueDispose(q, true);
        // As dictation does: a Bluetooth headset's microphone is telephone
        // quality, and using it drags what the headset plays down with it.
        if (audio.builtInInsteadOfBluetooth()) |uid| {
            defer CFRelease(uid);
            _ = AudioQueueSetProperty(q, fourcc("aqcd"), @ptrCast(&uid), @sizeOf(*anyopaque));
        }
        for (0..3) |_| {
            var buf: ?*QueueBuffer = null;
            if (AudioQueueAllocateBuffer(q, frames_per_buffer * 4, &buf) != 0) return error.NoMicrophone;
            if (AudioQueueEnqueueBuffer(q, buf.?, 0, null) != 0) return error.NoMicrophone;
        }
        m.heard.store(false, .release);
        m.running.store(true, .release);
        errdefer m.running.store(false, .release);
        if (AudioQueueStart(q, null) != 0) return error.NoMicrophone;
        m.queue = q;
    }

    pub fn stop(m: *Microphone) void {
        const q = m.queue orelse return;
        m.queue = null;
        // Synchronous: no buffer arrives once this returns.
        _ = AudioQueueStop(q, true);
        m.running.store(false, .release);
        m.level.store(0, .release);
        _ = AudioQueueDispose(q, true);
    }

    pub fn isRunning(m: *const Microphone) bool {
        return m.queue != null;
    }

    /// Moves what was heard since the last call onto `out` (with `gpa`).
    pub fn drain(m: *Microphone, out: *std.ArrayList(f32)) !void {
        os_unfair_lock_lock(&m.lock);
        defer os_unfair_lock_unlock(&m.lock);
        defer m.samples.clearRetainingCapacity();
        try out.appendSlice(m.gpa, m.samples.items);
    }

    pub fn deinit(m: *Microphone) void {
        m.stop();
        m.samples.deinit(m.gpa);
    }

    fn onBuffer(user: ?*anyopaque, queue: Queue, buffer: *QueueBuffer, _: ?*const anyopaque, _: u32, _: ?*const anyopaque) callconv(.c) void {
        const m: *Microphone = @ptrCast(@alignCast(user.?));
        if (!m.running.load(.acquire)) return;
        const heard: [*]align(1) const f32 = @ptrCast(buffer.data);
        m.take(heard[0 .. buffer.byte_size / 4]);
        _ = AudioQueueEnqueueBuffer(queue, buffer, 0, null);
    }

    fn take(m: *Microphone, heard: []align(1) const f32) void {
        const loud = audio.loudness(heard);
        if (loud > 0) m.heard.store(true, .release);
        m.level.store(loud, .release);
        os_unfair_lock_lock(&m.lock);
        defer os_unfair_lock_unlock(&m.lock);
        if (m.samples.items.len + heard.len > most) m.samples.clearRetainingCapacity();
        m.samples.ensureUnusedCapacity(m.gpa, heard.len) catch return;
        for (heard) |s| m.samples.appendAssumeCapacity(s);
    }
};

/// The other side of a meeting: what the Mac plays.
pub const SystemAudio = struct {
    gpa: std.mem.Allocator = std.heap.c_allocator,
    tap: u32 = 0,
    device: u32 = 0,
    proc: ?*anyopaque = null,
    destroy_tap: ?DestroyTap = null,
    lock: u32 = 0,
    /// One channel at the device's rate, waiting for `drain`. Made by
    /// `start`: the IO procedure must not ask for memory.
    waiting: []f32 = &.{},
    waiting_len: usize = 0,
    /// The main thread's copy of `waiting`, to resample outside the lock.
    taken: []f32 = &.{},
    resampler: ?Resampler = null,
    /// The tap's channels: the last ones of the device's input.
    channels: u32 = 2,
    running: std.atomic.Value(bool) = .init(false),
    /// Something above silence has been played since `start`.
    heard: std.atomic.Value(bool) = .init(false),
    /// How loud the last buffer was, 0 to 1 (`audio.loudness`): for a meter.
    level: std.atomic.Value(f32) = .init(0),
    /// What the tap says it delivers, what the device it is read through says
    /// its rate is, and what actually arrived (`meetings probe`).
    rate: f64 = 0,
    device_rate: f64 = 0,
    frames_seen: u64 = 0,
    frames_dropped: u64 = 0,
    calls: u64 = 0,
    first_buffers: u32 = 0,
    first_channels: [4]u32 = @splat(0),
    first_frames: [4]u32 = @splat(0),

    /// Whether this macOS has process taps at all.
    pub fn supported() bool {
        return dlsym(rtld_default, "AudioHardwareCreateProcessTap") != null and objc_getClass("CATapDescription") != null;
    }

    pub fn start(s: *SystemAudio) !void {
        if (s.proc != null) return;
        s.release();
        const create: CreateTap = @ptrCast(@alignCast(dlsym(rtld_default, "AudioHardwareCreateProcessTap") orelse return error.Unsupported));
        const destroy: DestroyTap = @ptrCast(@alignCast(dlsym(rtld_default, "AudioHardwareDestroyProcessTap") orelse return error.Unsupported));
        const description_class = objc_getClass("CATapDescription") orelse return error.Unsupported;
        const pool = objc.Pool.push();
        defer pool.pop();

        // Everything the Mac plays, in stereo, but for nanowhisper's own
        // sounds; heard by this process alone, and not silenced for others.
        var excluded = objc.msg(objc.Object, objc.class("NSArray"), "array", .{});
        if (ownProcess()) |id| excluded = objc.msg(objc.Object, objc.class("NSArray"), "arrayWithObject:", .{objc.msg(objc.Object, objc.class("NSNumber"), "numberWithUnsignedInt:", .{id})});
        const description = objc.msg(?objc.Object, objc.msg(objc.Object, description_class, "alloc", .{}), "initStereoGlobalTapButExcludeProcesses:", .{excluded}) orelse return error.Unsupported;
        defer objc.release(description);
        objc.msg(void, description, "setName:", .{objc.nsString("nanowhisper meeting")});
        objc.msg(void, description, "setPrivate:", .{objc.YES});
        objc.msg(void, description, "setMuteBehavior:", .{@as(objc.NSInteger, 0)});
        const tap_uid = objc.msg(objc.Object, objc.msg(objc.Object, description, "UUID", .{}), "UUIDString", .{});

        var tap: u32 = 0;
        if (create(description, &tap) != 0 or tap == 0) return error.NoSystemAudio;
        errdefer _ = destroy(tap);

        // The device the tap is read through: the Mac's output as its
        // clock, the tap as its input (kAudioAggregateDevice...Key).
        const output_uid = outputUid() orelse return error.NoSystemAudio;
        defer CFRelease(output_uid);
        const yes = objc.msg(objc.Object, objc.class("NSNumber"), "numberWithBool:", .{objc.YES});
        const no = objc.msg(objc.Object, objc.class("NSNumber"), "numberWithBool:", .{objc.NO});
        const sub = dictionary();
        put(sub, "uid", output_uid);
        const sub_tap = dictionary();
        put(sub_tap, "uid", tap_uid);
        put(sub_tap, "drift", yes);
        const composition = dictionary();
        put(composition, "name", objc.nsString("nanowhisper meeting"));
        put(composition, "uid", objc.msg(objc.Object, objc.msg(objc.Object, objc.class("NSUUID"), "UUID", .{}), "UUIDString", .{}));
        put(composition, "master", output_uid);
        put(composition, "private", yes);
        put(composition, "stacked", no);
        put(composition, "tapautostart", yes);
        put(composition, "subdevices", objc.msg(objc.Object, objc.class("NSArray"), "arrayWithObject:", .{sub}));
        put(composition, "taps", objc.msg(objc.Object, objc.class("NSArray"), "arrayWithObject:", .{sub_tap}));
        var device: u32 = 0;
        if (AudioHardwareCreateAggregateDevice(composition, &device) != 0 or device == 0) return error.NoSystemAudio;
        errdefer _ = AudioHardwareDestroyAggregateDevice(device);

        // kAudioTapPropertyFormat: what the tap delivers.
        var format: StreamDescription = undefined;
        var size: u32 = @sizeOf(StreamDescription);
        if (AudioObjectGetPropertyData(tap, &.{ .selector = fourcc("tfmt") }, 0, null, &size, &format) != 0) return error.NoSystemAudio;
        // Linear PCM in 32-bit floats is what a tap gives; anything else is not read.
        if (format.format_id != fourcc("lpcm") or format.format_flags & 1 == 0 or format.bits_per_channel != 32) return error.NoSystemAudio;
        if (format.sample_rate < 8000 or format.sample_rate > 384_000) return error.NoSystemAudio;

        // Five seconds may wait: more than that and nobody is draining.
        const room: usize = @intFromFloat(format.sample_rate * 5);
        s.waiting = try s.gpa.alloc(f32, room);
        errdefer s.release();
        s.taken = try s.gpa.alloc(f32, room);
        s.resampler = try Resampler.init(s.gpa, format.sample_rate);
        s.waiting_len = 0;
        s.channels = @max(1, format.channels_per_frame);
        s.rate = format.sample_rate;
        // kAudioDevicePropertyNominalSampleRate.
        var nominal: f64 = 0;
        size = @sizeOf(f64);
        if (AudioObjectGetPropertyData(device, &.{ .selector = fourcc("nsrt") }, 0, null, &size, &nominal) == 0) s.device_rate = nominal;
        s.frames_seen = 0;
        s.frames_dropped = 0;
        s.calls = 0;
        s.heard.store(false, .release);

        var proc: ?*anyopaque = null;
        if (AudioDeviceCreateIOProcID(device, &onInput, s, &proc) != 0 or proc == null) return error.NoSystemAudio;
        errdefer _ = AudioDeviceDestroyIOProcID(device, proc.?);
        s.running.store(true, .release);
        errdefer s.running.store(false, .release);
        if (AudioDeviceStart(device, proc) != 0) return error.NoSystemAudio;
        s.tap = tap;
        s.device = device;
        s.proc = proc;
        s.destroy_tap = destroy;
    }

    pub fn stop(s: *SystemAudio) void {
        const proc = s.proc orelse return;
        s.proc = null;
        // No call of the IO procedure is under way once this returns.
        _ = AudioDeviceStop(s.device, proc);
        s.running.store(false, .release);
        s.level.store(0, .release);
        _ = AudioDeviceDestroyIOProcID(s.device, proc);
        _ = AudioHardwareDestroyAggregateDevice(s.device);
        if (s.destroy_tap) |destroy| _ = destroy(s.tap);
    }

    pub fn isRunning(s: *const SystemAudio) bool {
        return s.proc != null;
    }

    /// Brings what was played since the last call to 16 kHz, onto `out`
    /// (with `gpa`). Once more after `stop`, for the last of it.
    pub fn drain(s: *SystemAudio, out: *std.ArrayList(f32)) !void {
        const r = &(s.resampler orelse return);
        os_unfair_lock_lock(&s.lock);
        const n = s.waiting_len;
        @memcpy(s.taken[0..n], s.waiting[0..n]);
        s.waiting_len = 0;
        os_unfair_lock_unlock(&s.lock);
        try r.feed(s.taken[0..n], out);
    }

    pub fn deinit(s: *SystemAudio) void {
        s.stop();
        s.release();
    }

    fn release(s: *SystemAudio) void {
        if (s.resampler) |*r| r.deinit();
        s.resampler = null;
        s.gpa.free(s.waiting);
        s.gpa.free(s.taken);
        s.waiting = &.{};
        s.taken = &.{};
        s.waiting_len = 0;
    }

    /// On Core Audio's real-time thread, a few hundred frames at a time.
    fn onInput(_: u32, _: ?*const anyopaque, input: ?*const BufferList, _: ?*const anyopaque, _: ?*anyopaque, _: ?*const anyopaque, user: ?*anyopaque) callconv(.c) i32 {
        const s: *SystemAudio = @ptrCast(@alignCast(user.?));
        const list = input orelse return 0;
        if (!s.running.load(.acquire)) return 0;
        const buffers: [*]const Buffer = @ptrCast(&list.buffers);
        os_unfair_lock_lock(&s.lock);
        defer os_unfair_lock_unlock(&s.lock);
        if (s.calls == 0) {
            s.first_buffers = list.count;
            for (buffers[0..@min(list.count, 4)], 0..) |b, i| {
                s.first_channels[i] = b.channels;
                s.first_frames[i] = if (b.channels == 0) 0 else b.byte_size / 4 / b.channels;
            }
        }
        s.calls += 1;
        const mixed = mix(buffers[0..list.count], s.channels, s.waiting[s.waiting_len..]);
        const offered = if (list.count == 0 or buffers[list.count - 1].channels == 0) 0 else buffers[list.count - 1].byte_size / 4 / buffers[list.count - 1].channels;
        s.frames_seen += mixed;
        s.frames_dropped += offered -| mixed;
        const loud = audio.loudness(s.waiting[s.waiting_len..][0..mixed]);
        if (loud > 0) s.heard.store(true, .release);
        s.level.store(loud, .release);
        s.waiting_len += mixed;
        return 0;
    }
};

/// Mixes the last `channels` channels of `buffers` (the tap's: a device's
/// own inputs come before its taps') to one, into `out`. Each buffer
/// holds its channels interleaved, or is one channel of several buffers.
/// Returns the frames written: as many as the buffers hold and `out` has
/// room for.
pub fn mix(buffers: []const Buffer, channels: u32, out: []f32) usize {
    var total: u32 = 0;
    for (buffers) |b| total += b.channels;
    const skip = total -| channels;
    var frames: usize = out.len;
    var seen: u32 = 0;
    for (buffers) |b| {
        seen += b.channels;
        if (seen <= skip or b.channels == 0) continue;
        frames = @min(frames, if (b.data == null) 0 else b.byte_size / 4 / b.channels);
    }
    if (total == skip) return 0;
    @memset(out[0..frames], 0);
    seen = 0;
    for (buffers) |b| {
        const data: [*]align(1) const f32 = @ptrCast(b.data orelse continue);
        for (0..b.channels) |ch| {
            defer seen += 1;
            if (seen < skip) continue;
            for (out[0..frames], 0..) |*x, i| x.* += data[i * b.channels + ch];
        }
    }
    const scale = 1 / @as(f32, @floatFromInt(total - skip));
    for (out[0..frames]) |*x| x.* *= scale;
    return frames;
}

/// This process as Core Audio numbers it, to leave its sounds out of the tap.
fn ownProcess() ?u32 {
    var pid: c_int = getpid();
    var object: u32 = 0;
    var size: u32 = @sizeOf(u32);
    // kAudioHardwarePropertyTranslatePIDToProcessObject.
    if (AudioObjectGetPropertyData(system_object, &.{ .selector = fourcc("id2p") }, @sizeOf(c_int), &pid, &size, &object) != 0) return null;
    return if (object != 0) object else null;
}

/// The UID (a CFString the caller releases) of the device the Mac plays through.
fn outputUid() ?objc.Object {
    for ([_]u32{ fourcc("dOut"), fourcc("sOut") }) |selector| {
        var device: u32 = 0;
        var size: u32 = @sizeOf(u32);
        if (AudioObjectGetPropertyData(system_object, &.{ .selector = selector }, 0, null, &size, &device) != 0 or device == 0) continue;
        var uid: ?objc.Object = null;
        size = @sizeOf(?objc.Object);
        if (AudioObjectGetPropertyData(device, &.{ .selector = fourcc("uid ") }, 0, null, &size, @ptrCast(&uid)) != 0) continue;
        if (uid) |u| return u;
    }
    return null;
}

fn dictionary() objc.Object {
    return objc.msg(objc.Object, objc.class("NSMutableDictionary"), "dictionary", .{});
}

fn put(dict: objc.Object, comptime key: []const u8, value: objc.Object) void {
    objc.msg(void, dict, "setObject:forKey:", .{ value, objc.nsString(key) });
}

/// RTLD_DEFAULT: every image the program has loaded.
const rtld_default: ?*anyopaque = @ptrFromInt(@as(usize, @bitCast(@as(isize, -2))));

fn fourcc(comptime s: *const [4]u8) u32 {
    return std.mem.readInt(u32, s, .big);
}

const testing = std.testing;

test "the tap's channels are mixed to one, whatever shape the buffers have" {
    // Stereo, interleaved in one buffer.
    const stereo = [_]f32{ 0.2, 0.4, -1.0, 0.0, 0.5, 0.5 };
    var out: [8]f32 = undefined;
    const one = [_]Buffer{.{ .channels = 2, .byte_size = @sizeOf(@TypeOf(stereo)), .data = @ptrCast(&stereo) }};
    try testing.expectEqual(@as(usize, 3), mix(&one, 2, &out));
    try testing.expectApproxEqAbs(@as(f32, 0.3), out[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, -0.5), out[1], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.5), out[2], 1e-6);

    // A buffer a channel, after one that is the output device's own input:
    // only the tap's two are heard.
    const own = [_]f32{ 9, 9, 9 };
    const left = [_]f32{ 0.2, -1.0, 0.5 };
    const right = [_]f32{ 0.4, 0.0, 0.5 };
    const three = [_]Buffer{
        .{ .channels = 1, .byte_size = 12, .data = @ptrCast(&own) },
        .{ .channels = 1, .byte_size = 12, .data = @ptrCast(&left) },
        .{ .channels = 1, .byte_size = 12, .data = @ptrCast(&right) },
    };
    try testing.expectEqual(@as(usize, 3), mix(&three, 2, &out));
    try testing.expectApproxEqAbs(@as(f32, 0.3), out[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, -0.5), out[1], 1e-6);

    // No more than there is room for, and nothing from nothing.
    try testing.expectEqual(@as(usize, 2), mix(&one, 2, out[0..2]));
    try testing.expectEqual(@as(usize, 0), mix(&.{}, 2, &out));
    const empty = [_]Buffer{.{ .channels = 2, .byte_size = 0, .data = null }};
    try testing.expectEqual(@as(usize, 0), mix(&empty, 2, &out));
}

test "the microphone's buffers wait for whoever drains them" {
    const gpa = testing.allocator;
    var m: Microphone = .{ .gpa = gpa };
    defer m.samples.deinit(gpa);
    m.take(&.{ 0, 0, 0 });
    try testing.expect(!m.heard.load(.acquire));
    m.take(&.{ 0.1, -0.1 });
    try testing.expect(m.heard.load(.acquire));
    var out: std.ArrayList(f32) = .empty;
    defer out.deinit(gpa);
    try m.drain(&out);
    try testing.expectEqualSlices(f32, &.{ 0, 0, 0, 0.1, -0.1 }, out.items);
    try m.drain(&out);
    try testing.expectEqual(@as(usize, 5), out.items.len);
}

test "this Mac has process taps, and they are what is called here" {
    // Looked up only: nothing is created, nothing asks for a permission.
    try testing.expect(SystemAudio.supported());
    try testing.expect(dlsym(rtld_default, "AudioHardwareDestroyProcessTap") != null);
    const description = objc_getClass("CATapDescription").?;
    for ([_][:0]const u8{ "initStereoGlobalTapButExcludeProcesses:", "setName:", "setPrivate:", "setMuteBehavior:", "UUID" }) |name|
        try testing.expect(objc.msg(objc.BOOL, description, "instancesRespondToSelector:", .{objc.sel(name)}));
    // What the Mac plays through has a name the aggregate device can take.
    if (outputUid()) |uid| CFRelease(uid);
    _ = ownProcess();
}
