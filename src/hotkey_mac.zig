//! Key combinations the whole system hands to this app, from any app:
//! Carbon's hot keys, which need no Accessibility permission and send the
//! keys to no other app. Unlike a launcher's, these report the release
//! too: dictation lasts as long as the key is held.
const std = @import("std");

const EventTypeSpec = extern struct { class: u32, kind: u32 };
const HotKeyId = extern struct { signature: u32, id: u32 };
const Handler = *const fn (call: ?*anyopaque, event: ?*anyopaque, user: ?*anyopaque) callconv(.c) i32;

extern "c" fn GetApplicationEventTarget() ?*anyopaque;
extern "c" fn InstallEventHandler(target: ?*anyopaque, handler: Handler, count: u32, list: [*]const EventTypeSpec, user: ?*anyopaque, out: ?*?*anyopaque) i32;
extern "c" fn RegisterEventHotKey(key_code: u32, modifiers: u32, id: HotKeyId, target: ?*anyopaque, options: u32, out: *?*anyopaque) i32;
extern "c" fn UnregisterEventHotKey(ref: ?*anyopaque) i32;
extern "c" fn GetEventKind(event: ?*anyopaque) u32;
extern "c" fn GetEventParameter(event: ?*anyopaque, name: u32, want: u32, actual: ?*u32, size: usize, actual_size: ?*usize, out: *anyopaque) i32;

/// Carbon's modifier bits.
pub const cmd: u32 = 1 << 8;
pub const shift: u32 = 1 << 9;
pub const option: u32 = 1 << 11;
pub const control: u32 = 1 << 12;

const pressed_kind: u32 = 5; // kEventHotKeyPressed
const released_kind: u32 = 6; // kEventHotKeyReleased

/// Which of the app's keys: each is registered once and replaced by the next.
pub const Slot = enum(u32) {
    dictate = 1,
    paste_last = 2,
    /// Escape, taken only while a take is being heard.
    cancel = 3,
};
const slots = std.enums.values(Slot).len;

/// Called on the main thread as a slot's key goes down (`down`) and comes up.
pub const Listener = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, slot: Slot, down: bool) void,
};

var listener: ?Listener = null;
var installed = false;
var refs: [slots + 1]?*anyopaque = @splat(null);

fn handle(_: ?*anyopaque, event: ?*anyopaque, _: ?*anyopaque) callconv(.c) i32 {
    const l = listener orelse return 0;
    var id: HotKeyId = .{ .signature = 0, .id = 0 };
    // kEventParamDirectObject, typeEventHotKeyID.
    if (GetEventParameter(event, fourcc("----"), fourcc("hkid"), null, @sizeOf(HotKeyId), null, &id) != 0) return 0;
    const slot = std.enums.fromInt(Slot, id.id) orelse return 0;
    l.func(l.ctx, slot, GetEventKind(event) == pressed_kind);
    return 0;
}

/// Who hears the keys. One per app.
pub fn listen(l: Listener) void {
    listener = l;
}

/// Takes `key` (a virtual key code) with `modifiers` for `slot`, giving
/// back the one it held. Carbon grants a combination another app also
/// holds; one the system itself owns fails.
pub fn register(slot: Slot, key: u32, modifiers: u32) !void {
    if (!installed) {
        const spec = [_]EventTypeSpec{
            .{ .class = fourcc("keyb"), .kind = pressed_kind },
            .{ .class = fourcc("keyb"), .kind = released_kind },
        };
        if (InstallEventHandler(GetApplicationEventTarget(), &handle, spec.len, &spec, null, null) != 0) return error.HandlerFailed;
        installed = true;
    }
    unregister(slot);
    const i = @backingInt(slot);
    if (RegisterEventHotKey(key, modifiers, .{ .signature = fourcc("nWSP"), .id = i }, GetApplicationEventTarget(), 0, &refs[i]) != 0) {
        refs[i] = null;
        return error.HotKeyTaken;
    }
}

/// Gives a slot's key back (while another is being recorded, or for good).
pub fn unregister(slot: Slot) void {
    const i = @backingInt(slot);
    if (refs[i]) |r| _ = UnregisterEventHotKey(r);
    refs[i] = null;
}

fn fourcc(comptime s: *const [4]u8) u32 {
    return std.mem.readInt(u32, s, .big);
}

test "four characters read as Carbon's codes" {
    try std.testing.expectEqual(@as(u32, 0x6B657962), fourcc("keyb"));
    try std.testing.expectEqual(@as(u32, 0x686B6964), fourcc("hkid"));
}
