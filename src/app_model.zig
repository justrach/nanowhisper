//! The app's side of the model: loading the one Settings names, taking
//! up a download as it lands, and a checkpoint folder chosen by hand.
//! Free functions over `Live` (app.zig), to keep that file to its path
//! from key to paste.
const std = @import("std");
const nanoui = @import("nanoui");
const models = @import("models.zig");
const Live = @import("app.zig").Live;

/// Asks the engine for the model Settings names, if its files are here.
pub fn load(l: *Live) void {
    if (!l.state.hasModel()) return;
    const path = l.library.path(l.gpa, l.settings.model) catch return;
    defer l.gpa.free(path);
    l.engine.load(path);
    l.sync();
}

/// The model in use, as History names it: the catalog's title, or the
/// folder chosen by hand.
pub fn name(l: *Live) []const u8 {
    if (models.find(l.settings.model)) |i| return models.catalog[i].title;
    return std.fs.path.basename(l.settings.model);
}

/// From the download's thread: hop to the main one.
pub fn downloadEnded(ctx: *anyopaque) void {
    _ = nanoui.App.onMain(ctx, downloadedC);
}

fn downloadedC(ctx: ?*anyopaque) callconv(.c) void {
    const l: *Live = @ptrCast(@alignCast(ctx.?));
    if (l.library.phase.load(.acquire) == .done) {
        const m = models.catalog[l.library.downloading];
        l.state.toaster.push(.{ .status = .success, .title = "Model ready", .message = m.title, .duration = 3 });
        // The first one here is the one used.
        if (!l.state.hasModel()) {
            l.settings.setModel(m.id);
            load(l);
        }
    }
    l.sync();
}

/// A checkpoint folder picked from disk.
pub fn chooseFileC(ctx: ?*anyopaque) callconv(.c) void {
    const l: *Live = @ptrCast(@alignCast(ctx.?));
    const paths = (nanoui.dialog.open(l.gpa, .{ .title = "Choose a Parakeet checkpoint folder", .files = false, .directories = true }) catch null) orelse return;
    defer nanoui.dialog.freePaths(l.gpa, paths);
    if (paths.len == 0) return;
    if (!l.library.installed(paths[0])) {
        l.state.toaster.push(.{ .status = .warning, .title = "Not a checkpoint", .message = "That folder has no config.json and model.safetensors.", .duration = 5 });
        return l.redraw();
    }
    l.settings.setModel(paths[0]);
    load(l);
}
