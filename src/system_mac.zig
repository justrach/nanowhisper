//! What dictation needs from the Mac besides the microphone itself: the
//! two permissions (the microphone, and Accessibility, which lets one app
//! press keys in another) and the paste, which is ⌘V pressed for you.
const std = @import("std");
const nanoui = @import("nanoui");
const objc = nanoui.objc;

extern "c" fn AXIsProcessTrusted() bool;
extern "c" fn AXIsProcessTrustedWithOptions(options: ?objc.Object) bool;
extern "c" var kAXTrustedCheckOptionPrompt: objc.Object;

extern "c" fn CGEventSourceCreate(state: i32) ?*anyopaque;
extern "c" fn CGEventCreateKeyboardEvent(source: ?*anyopaque, key: u16, down: bool) ?*anyopaque;
extern "c" fn CGEventSetFlags(event: *anyopaque, flags: u64) void;
extern "c" fn CGEventPost(tap: u32, event: *anyopaque) void;
extern "c" fn CFRelease(ref: *anyopaque) void;

pub const Permission = enum { unknown, denied, granted };

/// Whether this app may hear the microphone. `unknown`: never asked.
pub fn microphone() Permission {
    const pool = objc.Pool.push();
    defer pool.pop();
    // AVAuthorizationStatus: not determined, restricted, denied, authorized.
    const status = objc.msg(objc.NSInteger, objc.class("AVCaptureDevice"), "authorizationStatusForMediaType:", .{objc.nsString("soun")});
    return switch (status) {
        0 => .unknown,
        3 => .granted,
        else => .denied,
    };
}

/// Called on the main thread with the answer to `askMicrophone`.
pub const Answer = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque) void,
};

var mic_answer: ?Answer = null;

/// Shows the system's question (once ever: after a no, only System
/// Settings changes it) and calls `answer` when it is answered.
pub fn askMicrophone(answer: Answer) void {
    const pool = objc.Pool.push();
    defer pool.pop();
    mic_answer = answer;
    const Reply = struct {
        var unused: u8 = 0;
        fn got(_: *u8, _: objc.BOOL) void {
            // On a queue of AVFoundation's: back to the main thread.
            objc.dispatchMain(null, onMain);
        }
        fn onMain(_: ?*anyopaque) callconv(.c) void {
            if (mic_answer) |a| a.func(a.ctx);
        }
    };
    var block = objc.Block(u8, &.{objc.BOOL}).init(&Reply.unused, Reply.got);
    objc.msg(void, objc.class("AVCaptureDevice"), "requestAccessForMediaType:completionHandler:", .{ objc.nsString("soun"), @as(*anyopaque, @ptrCast(&block)) });
}

/// Whether this app may press keys in other apps (paste for you).
pub fn accessibility() bool {
    return AXIsProcessTrusted();
}

/// Shows the system's "would like to control this computer" panel, which
/// leads to System Settings; the answer shows in `accessibility` later.
pub fn askAccessibility() void {
    const pool = objc.Pool.push();
    defer pool.pop();
    const yes = objc.msg(objc.Object, objc.class("NSNumber"), "numberWithBool:", .{objc.YES});
    const options = objc.msg(objc.Object, objc.class("NSDictionary"), "dictionaryWithObject:forKey:", .{ yes, kAXTrustedCheckOptionPrompt });
    _ = AXIsProcessTrustedWithOptions(options);
}

pub fn openMicrophoneSettings() void {
    _ = nanoui.shell.openUrl("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone");
}

pub fn openAccessibilitySettings() void {
    _ = nanoui.shell.openUrl("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility");
}

/// Presses ⌘V in whatever app has the keys. The modifiers held as the
/// dictation key came up are not part of it: the event carries its own.
/// Nothing happens without the Accessibility permission.
pub fn pressPaste() void {
    const v: u16 = 9; // kVK_ANSI_V
    const command: u64 = 0x100000; // kCGEventFlagMaskCommand
    const source = CGEventSourceCreate(1); // the HID system's state
    defer if (source) |s| CFRelease(s);
    for ([_]bool{ true, false }) |down| {
        const event = CGEventCreateKeyboardEvent(source, v, down) orelse return;
        defer CFRelease(event);
        CGEventSetFlags(event, command);
        CGEventPost(0, event); // kCGHIDEventTap
    }
}

/// Plays one of the system's sounds ("Tink", "Pop", "Basso").
pub fn playSound(name: []const u8) void {
    const pool = objc.Pool.push();
    defer pool.pop();
    const s = objc.msg(?objc.Object, objc.class("NSSound"), "soundNamed:", .{objc.nsString(name)}) orelse return;
    _ = objc.msg(objc.BOOL, s, "play", .{});
}

/// Whether macOS opens the app at login (SMAppService; a bundled app only).
pub fn opensAtLogin() bool {
    const pool = objc.Pool.push();
    defer pool.pop();
    const service = objc.msg(?objc.Object, objc.class("SMAppService"), "mainAppService", .{}) orelse return false;
    // SMAppServiceStatusEnabled.
    return objc.msg(objc.NSInteger, service, "status", .{}) == 1;
}

/// Asks macOS to open the app at login, or to stop. False when it refuses
/// (run from a build folder rather than as an app).
pub fn setOpensAtLogin(on: bool) bool {
    const pool = objc.Pool.push();
    defer pool.pop();
    const service = objc.msg(?objc.Object, objc.class("SMAppService"), "mainAppService", .{}) orelse return false;
    return objc.msg(objc.BOOL, service, if (on) "registerAndReturnError:" else "unregisterAndReturnError:", .{@as(?*anyopaque, null)});
}

/// Shows the app in the Dock (with its menus), or keeps it to the menu bar.
pub fn setDockIcon(app: *nanoui.App, on: bool) void {
    // NSApplicationActivationPolicyRegular, ...Accessory.
    _ = objc.msg(objc.BOOL, app.nsapp, "setActivationPolicy:", .{@as(objc.NSInteger, if (on) 0 else 1)});
}
