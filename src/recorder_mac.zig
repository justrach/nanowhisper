//! Recording a shortcut in Settings: while it runs, the next key pressed
//! in nanowhisper's own window is taken as the key (and typed nowhere),
//! read off the event as AppKit has it.
const std = @import("std");
const nanoui = @import("nanoui");
const objc = nanoui.objc;
const shortcut = @import("shortcut.zig");

const key_down: u64 = 1 << 10;

/// Called on the main thread with each key pressed while recording.
pub const Got = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, r: shortcut.Recorded) void,
};

pub const Recorder = struct {
    monitor: ?objc.Object = null,
    got: ?Got = null,
    last: ?shortcut.Recorded = null,

    pub fn start(r: *Recorder, got: Got) void {
        r.got = got;
        if (r.monitor != null) return;
        var block = objc.BlockRet(Recorder, &.{objc.Object}, ?objc.Object).init(r, seen);
        const m = objc.msg(?objc.Object, objc.class("NSEvent"), "addLocalMonitorForEventsMatchingMask:handler:", .{ key_down, @as(*anyopaque, @ptrCast(&block)) }) orelse return;
        r.monitor = objc.retain(m);
    }

    pub fn stop(r: *Recorder) void {
        const m = r.monitor orelse return;
        objc.msg(void, objc.class("NSEvent"), "removeMonitor:", .{m});
        objc.release(m);
        r.monitor = null;
        r.last = null;
    }

    /// Swallows the key (null) and hands it over once this event is done.
    fn seen(r: *Recorder, ev: objc.Object) ?objc.Object {
        const code = objc.msg(u16, ev, "keyCode", .{});
        const flags: u64 = objc.msg(objc.NSUInteger, ev, "modifierFlags", .{});
        // What the key types without modifiers: "x" for ⌥X, not "≈".
        const plain = objc.fromNSString(objc.msg(?objc.Object, ev, "charactersByApplyingModifiers:", .{@as(objc.NSUInteger, 0)}));
        var ch: u21 = 0;
        if (plain.len > 0) {
            const n = std.unicode.utf8ByteSequenceLength(plain[0]) catch 1;
            if (n <= plain.len) ch = std.unicode.utf8Decode(plain[0..n]) catch 0;
        }
        r.last = shortcut.recorded(code, flags, ch);
        nanoui.App.after(0, r, deliver);
        return null;
    }

    fn deliver(ctx: ?*anyopaque) callconv(.c) void {
        const r: *Recorder = @ptrCast(@alignCast(ctx.?));
        const last = r.last orelse return;
        r.last = null;
        if (r.got) |g| g.func(g.ctx, last);
    }
};
