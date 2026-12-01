//! The indicator's window: a clear, borderless panel above everything, on
//! every Space, that the mouse passes through and that never becomes the
//! key window. nanoui draws the pill in it; AppKit is asked directly for
//! what its options don't cover (a clear window, ordering front without
//! taking the keys).
const std = @import("std");
const nanoui = @import("nanoui");
const objc = nanoui.objc;
const hud = @import("hud.zig");

pub fn makeHud(app: *nanoui.App, h: *hud.Hud) !*nanoui.Window {
    const w = try app.newWindow(.{
        .width = hud.width,
        .height = hud.height,
        .min_width = hud.width,
        .min_height = hud.height,
        .visible = false,
        .resizable = false,
        .decorations = false,
        .kind = .panel,
        .non_activating = true,
        .level = .status,
        .all_spaces = true,
        .stationary = true,
        .ignores_mouse = true,
        .skip_taskbar = true,
        .hides_on_deactivate = false,
        // The pill's own colors, whatever the system's appearance.
        .theme = .dark_theme,
        .content = .{ .view = .init(h, hud.Hud.view) },
    });
    const pool = objc.Pool.push();
    defer pool.pop();
    objc.msg(void, w.nswindow, "setOpaque:", .{objc.NO});
    objc.msg(void, w.nswindow, "setBackgroundColor:", .{objc.msg(objc.Object, objc.class("NSColor"), "clearColor", .{})});
    objc.msg(void, w.nswindow, "setHasShadow:", .{objc.NO});
    if (w.surface) |s| s.setTransparent(true);
    return w;
}

/// The main window comes to the desktop being worked on when it is asked
/// for, and may sit beside a full-screen window, rather than staying on
/// the desktop it was first shown on (where it looks to have vanished).
pub fn followDesktops(w: *nanoui.Window) void {
    // NSWindowCollectionBehaviorMoveToActiveSpace | FullScreenAuxiliary.
    objc.msg(void, w.nswindow, "setCollectionBehavior:", .{@as(objc.NSUInteger, (1 << 1) | (1 << 8))});
}

/// Whether a window is showing on the desktop in front (for the log).
pub fn here(w: ?*nanoui.Window) bool {
    const win = w orelse return false;
    return win.isVisible() and objc.msg(objc.BOOL, win.nswindow, "isOnActiveSpace", .{});
}

/// Centered under the menu bar of the screen being worked on, or above
/// its Dock.
pub fn placeHud(w: *nanoui.Window, bottom: bool) void {
    const pool = objc.Pool.push();
    defer pool.pop();
    const screen = objc.msg(?objc.Object, objc.class("NSScreen"), "mainScreen", .{}) orelse return;
    const frame = objc.msg(objc.CGRect, screen, "frame", .{});
    const visible = objc.msg(objc.CGRect, screen, "visibleFrame", .{});
    const screens = objc.msg(objc.Object, objc.class("NSScreen"), "screens", .{});
    const primary = objc.msg(objc.Object, screens, "objectAtIndex:", .{@as(objc.NSUInteger, 0)});
    const primary_h = objc.msg(objc.CGRect, primary, "frame", .{}).size.height;
    const at = place(frame, visible, primary_h, bottom);
    w.setPosition(at[0], at[1]);
}

/// Where the window's top left goes, in points from the primary screen's
/// top left, given a screen's frame and the part of it free of the menu
/// bar and the Dock (both in AppKit's coordinates: from the bottom left).
pub fn place(frame: objc.CGRect, visible: objc.CGRect, primary_height: f64, bottom: bool) [2]f64 {
    const x = frame.origin.x + (frame.size.width - hud.width) / 2;
    const top = primary_height - (visible.origin.y + visible.size.height);
    const low = primary_height - visible.origin.y;
    return .{ x, if (bottom) low - hud.height - 12 else top - 8 };
}

/// In front without the keys: the app being dictated into keeps them.
pub fn showHud(w: *nanoui.Window) void {
    objc.msg(void, w.nswindow, "orderFrontRegardless", .{});
    if (w.surface) |s| s.occlusionChanged();
}

test "the indicator sits under the menu bar, or above the Dock" {
    // A 1512×982 screen: a 38-point menu bar, a 70-point Dock.
    const frame: objc.CGRect = .{ .size = .{ .width = 1512, .height = 982 } };
    const visible: objc.CGRect = .{ .origin = .{ .y = 70 }, .size = .{ .width = 1512, .height = 874 } };
    const top = place(frame, visible, 982, false);
    try std.testing.expectEqual(@as(f64, (1512 - hud.width) / 2), top[0]);
    // The pill is centered in a taller clear window: its box starts just above the bar's edge.
    try std.testing.expectEqual(@as(f64, 30), top[1]);
    const low = place(frame, visible, 982, true);
    try std.testing.expectEqual(@as(f64, 982 - 70 - hud.height - 12), low[1]);
}
