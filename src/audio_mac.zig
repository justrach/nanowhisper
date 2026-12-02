//! The microphone, as speech models want it: 16 kHz, one channel, floats.
//! An AudioQueue asks the system for that format and converts whatever the
//! device records; its buffers arrive on a thread of its own, where they
//! are copied under a lock the main thread holds only to take them.
//!
//! Kept ready (`setWarm`), the queue stays open between takes and the last
//! second heard is held in a ring that is never stored: a take then begins
//! 450 ms before its key, so a first word said as the key goes down is not
//! cut. Not kept ready, the microphone opens at the key and closes after.
//! A Bluetooth headset's microphone (telephone quality) is passed over for
//! the Mac's own when the system's default input is one.
const std = @import("std");

pub const sample_rate = 16000;
/// The longest take kept: ten minutes (38 MB of floats).
pub const max_samples = sample_rate * 60 * 10;
/// Loudness readings kept for the meter, one per buffer (64 ms each).
pub const meter_len = 32;
/// Heard before the key, when the microphone was ready.
pub const pre_roll = sample_rate * 450 / 1000;

const ring_len = sample_rate;
const frames_per_buffer = 1024;
const buffer_count = 3;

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

// Core Audio's device list: which input is the default, how it is
// connected, and the name a queue is pointed at one by.
const Address = extern struct { selector: u32, scope: u32, element: u32 = 0 };
extern "c" fn AudioObjectGetPropertyDataSize(object: u32, address: *const Address, qualifier_size: u32, qualifier: ?*const anyopaque, size: *u32) i32;
extern "c" fn AudioObjectGetPropertyData(object: u32, address: *const Address, qualifier_size: u32, qualifier: ?*const anyopaque, size: *u32, data: *anyopaque) i32;
extern "c" fn AudioObjectSetPropertyData(object: u32, address: *const Address, qualifier_size: u32, qualifier: ?*const anyopaque, size: u32, data: *const anyopaque) i32;
extern "c" fn CFRelease(ref: *anyopaque) void;

const system_object: u32 = 1;
const scope_global = fourcc("glob");
const scope_input = fourcc("inpt");
const scope_output = fourcc("outp");

// A lock a thread without an `Io` can take (the queue's own thread).
extern "c" fn os_unfair_lock_lock(lock: *u32) void;
extern "c" fn os_unfair_lock_unlock(lock: *u32) void;

/// Called from the queue's thread after each buffer of a take: the meter moved.
pub const Wake = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque) void,
};

pub const Recorder = struct {
    gpa: std.mem.Allocator = std.heap.c_allocator,
    queue: ?Queue = null,
    lock: u32 = 0,
    samples: std.ArrayList(f32) = .empty,
    /// The last second heard while the queue is open, whether or not a
    /// take is on: where a take's pre-roll comes from. Never stored.
    ring: [ring_len]f32 = @splat(0),
    ring_at: usize = 0,
    ring_filled: usize = 0,
    /// The last buffers' loudness, 0 to 1, oldest first once full.
    meter: [meter_len]f32 = @splat(0),
    meter_at: usize = 0,
    /// The queue is open; buffers that arrive after it closes are dropped.
    running: std.atomic.Value(bool) = .init(false),
    /// A take is being recorded.
    taking: std.atomic.Value(bool) = .init(false),
    /// Keep the queue open between takes.
    warm: bool = false,
    /// Pass over a Bluetooth default input for the Mac's own microphone.
    avoid_bluetooth: bool = true,
    wake: ?Wake = null,

    /// Keeps the microphone ready between takes, or lets it go. Nothing is
    /// heard without the system's permission: the queue delivers silence.
    pub fn setWarm(r: *Recorder, on: bool) void {
        r.warm = on;
        if (on) r.open() catch {} else if (!r.taking.load(.acquire)) r.close();
    }

    /// Begins a take: from 450 ms ago if the microphone was ready, from
    /// now (once it opens) if it was not.
    pub fn start(r: *Recorder) !void {
        if (r.taking.load(.acquire)) return;
        const was_open = r.queue != null;
        try r.open();
        os_unfair_lock_lock(&r.lock);
        defer os_unfair_lock_unlock(&r.lock);
        r.samples.clearRetainingCapacity();
        r.meter = @splat(0);
        r.meter_at = 0;
        if (was_open) {
            const n = @min(pre_roll, r.ring_filled);
            r.samples.ensureUnusedCapacity(r.gpa, n) catch {};
            if (r.samples.capacity >= n) for (0..n) |i| {
                r.samples.appendAssumeCapacity(r.ring[(r.ring_at + ring_len - n + i) % ring_len]);
            };
        }
        r.taking.store(true, .release);
    }

    /// Ends the take and hands over what was heard; the caller frees it
    /// with `gpa`. Empty when no take was on. The microphone closes unless
    /// it is kept ready.
    pub fn stop(r: *Recorder) []f32 {
        if (!r.taking.swap(false, .acq_rel)) return &.{};
        if (!r.warm) r.close();
        os_unfair_lock_lock(&r.lock);
        defer os_unfair_lock_unlock(&r.lock);
        return r.samples.toOwnedSlice(r.gpa) catch {
            r.samples.clearRetainingCapacity();
            return &.{};
        };
    }

    pub fn isRecording(r: *const Recorder) bool {
        return r.taking.load(.acquire);
    }

    /// A copy of the last `most` samples of the take so far, the caller's
    /// (allocated with `gpa`): for words shown while they are spoken.
    pub fn snapshot(r: *Recorder, most: usize) ![]f32 {
        os_unfair_lock_lock(&r.lock);
        defer os_unfair_lock_unlock(&r.lock);
        const all = r.samples.items;
        return r.gpa.dupe(f32, all[all.len -| most..]);
    }

    /// Seconds heard so far in this take.
    pub fn seconds(r: *Recorder) f32 {
        os_unfair_lock_lock(&r.lock);
        defer os_unfair_lock_unlock(&r.lock);
        return @as(f32, @floatFromInt(r.samples.items.len)) / sample_rate;
    }

    /// The meter's readings, oldest first, into `out`.
    pub fn levels(r: *Recorder, out: *[meter_len]f32) void {
        os_unfair_lock_lock(&r.lock);
        defer os_unfair_lock_unlock(&r.lock);
        for (0..meter_len) |i| out[i] = r.meter[(r.meter_at + i) % meter_len];
    }

    pub fn deinit(r: *Recorder) void {
        const left = r.stop();
        if (left.len > 0) r.gpa.free(left);
        r.close();
        r.samples.deinit(r.gpa);
    }

    fn open(r: *Recorder) !void {
        if (r.queue != null) return;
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
        if (AudioQueueNewInput(&format, &onBuffer, r, null, null, 0, &queue) != 0) return error.NoMicrophone;
        const q = queue orelse return error.NoMicrophone;
        errdefer _ = AudioQueueDispose(q, true);
        if (r.avoid_bluetooth) if (builtInInsteadOfBluetooth()) |uid| {
            defer CFRelease(uid);
            // kAudioQueueProperty_CurrentDevice: the device's UID, a CFString.
            _ = AudioQueueSetProperty(q, fourcc("aqcd"), @ptrCast(&uid), @sizeOf(*anyopaque));
        };
        for (0..buffer_count) |_| {
            var buf: ?*QueueBuffer = null;
            if (AudioQueueAllocateBuffer(q, frames_per_buffer * 4, &buf) != 0) return error.NoMicrophone;
            if (AudioQueueEnqueueBuffer(q, buf.?, 0, null) != 0) return error.NoMicrophone;
        }
        os_unfair_lock_lock(&r.lock);
        r.ring_at = 0;
        r.ring_filled = 0;
        os_unfair_lock_unlock(&r.lock);
        r.running.store(true, .release);
        if (AudioQueueStart(q, null) != 0) {
            r.running.store(false, .release);
            return error.NoMicrophone;
        }
        r.queue = q;
    }

    fn close(r: *Recorder) void {
        const q = r.queue orelse return;
        r.queue = null;
        // Synchronous: no buffer arrives once this returns.
        _ = AudioQueueStop(q, true);
        r.running.store(false, .release);
        _ = AudioQueueDispose(q, true);
    }

    fn onBuffer(user: ?*anyopaque, queue: Queue, buffer: *QueueBuffer, _: ?*const anyopaque, _: u32, _: ?*const anyopaque) callconv(.c) void {
        const r: *Recorder = @ptrCast(@alignCast(user.?));
        if (!r.running.load(.acquire)) return;
        const n = buffer.byte_size / 4;
        const heard: [*]align(1) const f32 = @ptrCast(buffer.data);
        const taking = r.take(heard[0..n]);
        _ = AudioQueueEnqueueBuffer(queue, buffer, 0, null);
        if (taking) if (r.wake) |w| w.func(w.ctx);
    }

    /// Into the ring always; into the take and the meter while one is on.
    fn take(r: *Recorder, heard: []align(1) const f32) bool {
        os_unfair_lock_lock(&r.lock);
        defer os_unfair_lock_unlock(&r.lock);
        for (heard) |s| {
            r.ring[r.ring_at] = s;
            r.ring_at = (r.ring_at + 1) % ring_len;
        }
        r.ring_filled = @min(ring_len, r.ring_filled + heard.len);
        if (!r.taking.load(.acquire)) return false;
        r.meter[r.meter_at] = loudness(heard);
        r.meter_at = (r.meter_at + 1) % meter_len;
        const room = max_samples -| r.samples.items.len;
        const keep = @min(room, heard.len);
        r.samples.ensureUnusedCapacity(r.gpa, keep) catch return true;
        for (heard[0..keep]) |s| r.samples.appendAssumeCapacity(s);
        return true;
    }
};

/// The built-in microphone's UID (a CFString the caller releases) when the
/// system's default input is a Bluetooth device and the Mac has a
/// microphone of its own; null otherwise, and the default is used.
pub fn builtInInsteadOfBluetooth() ?*anyopaque {
    var default: u32 = 0;
    var size: u32 = @sizeOf(u32);
    if (AudioObjectGetPropertyData(system_object, &.{ .selector = fourcc("dIn "), .scope = scope_global }, 0, null, &size, &default) != 0) return null;
    const transport = transportOf(default) orelse return null;
    if (transport != fourcc("blue") and transport != fourcc("blea")) return null;

    var bytes: u32 = 0;
    const devices_at: Address = .{ .selector = fourcc("dev#"), .scope = scope_global };
    if (AudioObjectGetPropertyDataSize(system_object, &devices_at, 0, null, &bytes) != 0) return null;
    var ids: [64]u32 = undefined;
    bytes = @min(bytes, @sizeOf(@TypeOf(ids)));
    if (AudioObjectGetPropertyData(system_object, &devices_at, 0, null, &bytes, &ids) != 0) return null;
    for (ids[0 .. bytes / 4]) |id| {
        if (transportOf(id) != fourcc("bltn")) continue;
        // An input: it has streams in the input scope.
        var streams: u32 = 0;
        if (AudioObjectGetPropertyDataSize(id, &.{ .selector = fourcc("stm#"), .scope = scope_input }, 0, null, &streams) != 0 or streams == 0) continue;
        var uid: ?*anyopaque = null;
        var uid_size: u32 = @sizeOf(?*anyopaque);
        if (AudioObjectGetPropertyData(id, &.{ .selector = fourcc("uid "), .scope = scope_global }, 0, null, &uid_size, @ptrCast(&uid)) != 0) continue;
        if (uid) |u| return u;
    }
    return null;
}

fn transportOf(device: u32) ?u32 {
    var transport: u32 = 0;
    var size: u32 = @sizeOf(u32);
    if (AudioObjectGetPropertyData(device, &.{ .selector = fourcc("tran"), .scope = scope_global }, 0, null, &size, &transport) != 0) return null;
    return transport;
}

/// The Mac's sound, silenced for a take and given back after it: the
/// default output's volume set to nothing, and restored only if nothing
/// else has turned it up since.
pub const Mute = struct {
    device: u32 = 0,
    was: f32 = 0,
    on: bool = false,

    const volume: Address = .{ .selector = fourcc("vmvc"), .scope = scope_output };

    pub fn begin(m: *Mute) void {
        if (m.on) return;
        var device: u32 = 0;
        var size: u32 = @sizeOf(u32);
        if (AudioObjectGetPropertyData(system_object, &.{ .selector = fourcc("dOut"), .scope = scope_global }, 0, null, &size, &device) != 0) return;
        var now: f32 = 0;
        size = @sizeOf(f32);
        if (AudioObjectGetPropertyData(device, &volume, 0, null, &size, &now) != 0) return;
        // Already silent: nothing to take, nothing to give back.
        if (now <= 0.001) return;
        const zero: f32 = 0;
        if (AudioObjectSetPropertyData(device, &volume, 0, null, @sizeOf(f32), &zero) != 0) return;
        m.* = .{ .device = device, .was = now, .on = true };
    }

    pub fn end(m: *Mute) void {
        if (!m.on) return;
        m.on = false;
        var now: f32 = 1;
        var size: u32 = @sizeOf(f32);
        if (AudioObjectGetPropertyData(m.device, &volume, 0, null, &size, &now) != 0) return;
        if (now > 0.001) return;
        _ = AudioObjectSetPropertyData(m.device, &volume, 0, null, @sizeOf(f32), &m.was);
    }
};

fn fourcc(comptime s: *const [4]u8) u32 {
    return std.mem.readInt(u32, s, .big);
}

/// A buffer's loudness for the meter: its RMS on a scale where quiet
/// speech already shows and a raised voice fills it (-50 dB to -10 dB).
pub fn loudness(heard: []align(1) const f32) f32 {
    if (heard.len == 0) return 0;
    var sum: f64 = 0;
    for (heard) |s| sum += @as(f64, s) * s;
    const rms = @sqrt(sum / @as(f64, @floatFromInt(heard.len)));
    if (rms <= 0) return 0;
    const db = 20 * @log10(rms);
    return @floatCast(std.math.clamp((db + 50) / 40, 0, 1));
}

test "silence reads empty, a full-scale tone full" {
    const quiet: [64]f32 = @splat(0);
    try std.testing.expectEqual(@as(f32, 0), loudness(&quiet));
    var loud: [64]f32 = undefined;
    for (&loud, 0..) |*s, i| s.* = if (i % 2 == 0) 0.9 else -0.9;
    try std.testing.expectEqual(@as(f32, 1), loudness(&loud));
    var soft: [64]f32 = undefined;
    for (&soft, 0..) |*s, i| s.* = if (i % 2 == 0) 0.01 else -0.01; // -40 dB
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), loudness(&soft), 0.01);
}

test "a take begins with what the ring heard before the key" {
    var r: Recorder = .{ .gpa = std.testing.allocator };
    defer r.samples.deinit(r.gpa);
    // Two seconds heard with no take on: only the ring keeps them.
    var heard: [1000]f32 = undefined;
    var n: f32 = 0;
    for (0..32) |_| {
        for (&heard) |*s| {
            s.* = n;
            n += 1;
        }
        try std.testing.expect(!r.take(&heard));
    }
    try std.testing.expectEqual(@as(usize, ring_len), r.ring_filled);
    try std.testing.expectEqual(@as(usize, 0), r.samples.items.len);
    // What `start` does with an open queue: the last 450 ms, oldest first.
    for (0..pre_roll) |i| try r.samples.append(r.gpa, r.ring[(r.ring_at + ring_len - pre_roll + i) % ring_len]);
    r.taking.store(true, .release);
    try std.testing.expectEqual(@as(f32, 32000 - pre_roll), r.samples.items[0]);
    try std.testing.expectEqual(@as(f32, 31999), r.samples.items[pre_roll - 1]);
    // And the take goes on from there.
    heard[0] = 32000;
    try std.testing.expect(r.take(heard[0..1]));
    try std.testing.expectEqual(@as(f32, 32000), r.samples.items[pre_roll]);
    r.taking.store(false, .release);
}
