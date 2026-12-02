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

/// The clean-up model follows its switch: loaded while it is on (and the
/// model is here), freed while it is off; it holds a gigabyte.
pub fn tidying(l: *Live) void {
    if (l.app.flags.hidden and !l.smoke) return;
    const id = models.catalog[models.cleanup].id;
    const want = l.settings.cleanup and l.library.installed(id);
    const status = l.cleaner.status.load(.acquire);
    if (want and (status == .empty or status == .failed)) {
        const path = l.library.path(l.gpa, id) catch return;
        defer l.gpa.free(path);
        l.cleaner.load(path);
    } else if (!want and status != .empty) return l.cleaner.unload();
    // The pattern, and the user's own words, read ahead of the first dictation.
    if (want) {
        const glossary = @import("cleanup.zig").glossaryOf(l.gpa, l.settings.replacements) catch return;
        defer l.gpa.free(glossary);
        l.cleaner.warm(glossary);
    }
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
        // The first speech model here is the one used; the clean-up model, if its switch is on.
        if (m.kind == .speech and !l.state.hasModel()) {
            l.settings.setModel(m.id);
            load(l);
        }
        tidying(l);
        @import("app_meeting.zig").telling(l);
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
