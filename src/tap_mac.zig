//! A modifier held by itself as the dictation key (Option):
//! Carbon's hot keys cannot take a modifier alone, so a listen-only event
//! tap watches the modifiers go down and up. Listening needs the
//! Accessibility permission the paste already asks for; nothing is
//! swallowed or changed, and the only keys looked at are the ones that tell
//! a held Option from Option used with another key (⌥←, ⌥-click). Shift
//! tapped well into a hold is the one exception: it asks for the take to go
//! on hands-free.
//!
//! `Lone` is the judgment, apart from the tap: fed modifier flags, keys and
//! clicks, it says when the modifier went down alone, came up, or turned
//! out to be part of a chord.
const std = @import("std");

// CGEventFlags.
pub const flag_shift: u64 = 1 << 17;
pub const flag_control: u64 = 1 << 18;
pub const flag_option: u64 = 1 << 19;
pub const flag_command: u64 = 1 << 20;
const modifiers = flag_shift | flag_control | flag_option | flag_command;

/// How long after the press another key still makes it a chord in every
/// case; later, Return alone is let through (to send what was dictated).
pub const chord_ms = 300;
/// How long into a hold Shift stops being a chord (⌥⇧- typed slowly) and
/// asks for hands-free.
pub const lock_ms = 1000;

pub const Event = enum {
    none,
    /// The modifier went down with nothing else held.
    down,
    /// It came up.
    up,
    /// Another key, modifier or click joined it: not a dictation.
    chord,
    /// Shift joined a hold that was plainly a dictation: go on hands-free.
    lock,
};

pub const Lone = struct {
    /// The modifier watched (a CGEventFlags bit).
    flag: u64 = flag_option,
    held: bool = false,
    held_since: i64 = 0,
    /// After a chord: nothing counts until every modifier is up.
    dirty: bool = false,

    /// The modifier flags changed.
    pub fn flags(l: *Lone, now: u64, now_ms: i64) Event {
        const mods = now & modifiers;
        if (l.dirty) {
            if (mods == 0) l.dirty = false;
            return .none;
        }
        if (!l.held) {
            if (mods != l.flag) return .none;
            l.held = true;
            l.held_since = now_ms;
            return .down;
        }
        if (mods & l.flag == 0) {
            l.held = false;
            // Another modifier still down as it comes up: wait for that too.
            l.dirty = mods != 0;
            return .up;
        }
        if (mods == l.flag | flag_shift and l.flag != flag_shift and now_ms - l.held_since >= lock_ms) return .lock;
        if (mods != l.flag) return l.broken(mods);
        return .none;
    }

    /// A key went down (its virtual key code).
    pub fn key(l: *Lone, code: u16, now_ms: i64) Event {
        if (!l.held) return .none;
        // Return and Enter, once the hold is plainly a dictation.
        if ((code == 36 or code == 76) and now_ms - l.held_since >= chord_ms) return .none;
        return l.broken(l.flag);
    }

    /// A mouse button went down.
    pub fn click(l: *Lone, now_ms: i64) Event {
        if (!l.held or now_ms - l.held_since >= chord_ms) return .none;
        return l.broken(l.flag);
    }

    fn broken(l: *Lone, mods: u64) Event {
        l.held = false;
        l.dirty = mods != 0;
        return .chord;
    }
};

/// Called on the main thread with what the tap saw: the watched modifier's
/// events, and `touched` for any key or click that reached another app.
pub const Listener = struct {
    ctx: *anyopaque,
    event: *const fn (ctx: *anyopaque, e: Event) void,
    touched: *const fn (ctx: *anyopaque) void,
    /// Milliseconds on a clock that only goes forward.
    now_ms: *const fn (ctx: *anyopaque) i64,
};

const Callback = *const fn (proxy: ?*anyopaque, kind: u32, event: ?*anyopaque, user: ?*anyopaque) callconv(.c) ?*anyopaque;
extern "c" fn CGEventTapCreate(tap: u32, place: u32, options: u32, mask: u64, callback: Callback, user: ?*anyopaque) ?*anyopaque;
extern "c" fn CGEventTapEnable(tap: *anyopaque, enable: bool) void;
extern "c" fn CGEventGetFlags(event: *anyopaque) u64;
extern "c" fn CGEventGetIntegerValueField(event: *anyopaque, field: u32) i64;
extern "c" fn CFMachPortCreateRunLoopSource(allocator: ?*anyopaque, port: *anyopaque, order: isize) ?*anyopaque;
extern "c" fn CFMachPortInvalidate(port: *anyopaque) void;
extern "c" fn CFRunLoopGetMain() *anyopaque;
extern "c" fn CFRunLoopAddSource(loop: *anyopaque, source: *anyopaque, mode: *anyopaque) void;
extern "c" fn CFRunLoopRemoveSource(loop: *anyopaque, source: *anyopaque, mode: *anyopaque) void;
extern "c" fn CFRelease(ref: *anyopaque) void;
extern "c" var kCFRunLoopCommonModes: *anyopaque;

const key_down: u32 = 10;
const flags_changed: u32 = 12;
const left_down: u32 = 1;
const right_down: u32 = 3;
const other_down: u32 = 25;
const disabled_by_timeout: u32 = 0xFFFFFFFE;
const disabled_by_user: u32 = 0xFFFFFFFF;

pub const Tap = struct {
    lone: Lone = .{},
    listener: ?Listener = null,
    port: ?*anyopaque = null,
    source: ?*anyopaque = null,

    /// Starts listening. False when the system refuses (no Accessibility
    /// permission yet): try again once it is given. The tap must not move.
    pub fn start(t: *Tap, listener: Listener) bool {
        t.listener = listener;
        if (t.port != null) return true;
        const mask: u64 = (1 << key_down) | (1 << flags_changed) | (1 << left_down) | (1 << right_down) | (1 << other_down);
        // The session's events, before apps see them; listening only.
        const port = CGEventTapCreate(1, 0, 1, mask, &seen, t) orelse return false;
        const source = CFMachPortCreateRunLoopSource(null, port, 0) orelse {
            CFRelease(port);
            return false;
        };
        CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
        CGEventTapEnable(port, true);
        t.port = port;
        t.source = source;
        t.lone = .{ .flag = t.lone.flag };
        return true;
    }

    pub fn stop(t: *Tap) void {
        if (t.source) |s| {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), s, kCFRunLoopCommonModes);
            CFRelease(s);
        }
        if (t.port) |p| {
            CFMachPortInvalidate(p);
            CFRelease(p);
        }
        t.port = null;
        t.source = null;
    }

    pub fn running(t: *const Tap) bool {
        return t.port != null;
    }

    fn seen(_: ?*anyopaque, kind: u32, event: ?*anyopaque, user: ?*anyopaque) callconv(.c) ?*anyopaque {
        const t: *Tap = @ptrCast(@alignCast(user.?));
        // The system switches a tap off when it is slow or the user asks: on again.
        if (kind == disabled_by_timeout or kind == disabled_by_user) {
            if (t.port) |p| CGEventTapEnable(p, true);
            return event;
        }
        const l = t.listener orelse return event;
        const ev = event orelse return event;
        const now = l.now_ms(l.ctx);
        const result: Event = switch (kind) {
            flags_changed => t.lone.flags(CGEventGetFlags(ev), now),
            // kCGKeyboardEventKeycode.
            key_down => t.lone.key(@truncate(@as(u64, @bitCast(CGEventGetIntegerValueField(ev, 9)))), now),
            else => t.lone.click(now),
        };
        if (kind != flags_changed) l.touched(l.ctx);
        if (result != .none) l.event(l.ctx, result);
        return event;
    }
};

const expectEqual = std.testing.expectEqual;

test "Option alone goes down and up" {
    var l: Lone = .{};
    try expectEqual(Event.down, l.flags(flag_option, 0));
    try expectEqual(Event.none, l.flags(flag_option, 50));
    try expectEqual(Event.up, l.flags(0, 900));
    // Caps Lock and the like are not modifiers it minds.
    try expectEqual(Event.down, l.flags(flag_option | (1 << 16), 1000));
    try expectEqual(Event.up, l.flags(1 << 16, 2000));
}

test "Option with another key or modifier is a chord, not a dictation" {
    var l: Lone = .{};
    // Option-arrow: the key breaks it, and its release then means nothing.
    try expectEqual(Event.down, l.flags(flag_option, 0));
    try expectEqual(Event.chord, l.key(123, 80));
    try expectEqual(Event.none, l.flags(0, 200));
    // Shift held first, then Option: never alone.
    try expectEqual(Event.none, l.flags(flag_shift, 300));
    try expectEqual(Event.none, l.flags(flag_shift | flag_option, 350));
    try expectEqual(Event.none, l.flags(0, 400));
    // Option, then Command joins it.
    try expectEqual(Event.down, l.flags(flag_option, 500));
    try expectEqual(Event.chord, l.flags(flag_option | flag_command, 560));
    // Nothing counts until every modifier is up.
    try expectEqual(Event.none, l.flags(flag_option, 600));
    try expectEqual(Event.none, l.flags(0, 650));
    try expectEqual(Event.down, l.flags(flag_option, 700));
    // A click in the first moments breaks it; later it is let through.
    try expectEqual(Event.chord, l.click(760));
    _ = l.flags(0, 800);
    try expectEqual(Event.down, l.flags(flag_option, 1000));
    try expectEqual(Event.none, l.click(1500));
    // Return late in a hold sends the message without ending the take.
    try expectEqual(Event.none, l.key(36, 1600));
    // Any other key still does.
    try expectEqual(Event.chord, l.key(0, 1700));
}

test "Shift tapped well into a hold asks for hands-free; early, it is a chord" {
    var l: Lone = .{};
    try expectEqual(Event.down, l.flags(flag_option, 0));
    try expectEqual(Event.lock, l.flags(flag_option | flag_shift, 4000));
    // Shift comes up, then Option: the hold was never broken.
    try expectEqual(Event.none, l.flags(flag_option, 4200));
    try expectEqual(Event.up, l.flags(0, 5000));
    // Option let go first, Shift still down: nothing counts until both are up.
    try expectEqual(Event.down, l.flags(flag_option, 6000));
    try expectEqual(Event.lock, l.flags(flag_option | flag_shift, 8000));
    try expectEqual(Event.up, l.flags(flag_shift, 8300));
    try expectEqual(Event.none, l.flags(0, 8400));
    // ⌥⇧ typed as a pair is a chord, as before.
    try expectEqual(Event.down, l.flags(flag_option, 9000));
    try expectEqual(Event.chord, l.flags(flag_option | flag_shift, 9200));
}
