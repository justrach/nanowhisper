//! Models: the speech models on offer, which are on this Mac, and the one
//! in use. A download shows how far along it is; a checkpoint folder of
//! your own can be chosen instead.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const kit = nanoui.kit;
const view = @import("view.zig");
const State = view.State;
const models = @import("models.zig");

pub fn draw(s: *State, c: *ui.Context) void {
    const th = c.theme;
    const body = view.page(c, "Models", "A model is downloaded once and runs on this Mac from then on, on its GPU.");
    defer body.end();

    const phase = s.library.phase.load(.acquire);
    const downloading = phase == .running;
    // A download is the one thing here that moves on its own: look again
    // twice a second while one runs, and not at all otherwise.
    if (downloading) c.frameIn(0.5);

    {
        const box = view.card(c);
        defer box.end();
        for (models.catalog, 0..) |m, i| {
            if (i > 0) ui.divider(c);
            ui.key(c, m.id);
            const line = ui.div(c).row().wFull().px(16).py(13).gap(14).itemsCenter();
            defer line.end();
            {
                const words = ui.div(c).column().grow().gap(3);
                defer words.end();
                {
                    const name = ui.div(c).row().gap(8).itemsCenter();
                    defer name.end();
                    ui.text(c, m.title, .{ .size = 13, .weight = .medium });
                    if (i == models.recommended) kit.tag(c, "Recommended", .{ .status = .info, .pill = true });
                    if (m.kind == .cleanup) kit.tag(c, "Clean-up", .{ .status = .neutral, .pill = true });
                    if (m.kind == .voices) kit.tag(c, "Meetings", .{ .status = .neutral, .pill = true });
                }
                ui.text(c, c.print("{s} {s}", .{ m.about, size(c, m.mb) }), .{ .size = 12, .color = th.muted, .wrap = true });
                if (downloading and s.library.downloading == i) {
                    const bar = ui.div(c).row().wFull().pt(4).gap(10).itemsCenter();
                    defer bar.end();
                    const done = s.library.progress();
                    kit.progress(c, done, .{ .status = .info });
                    ui.text(c, c.print("{d}%", .{@as(u32, @intFromFloat(done * 100))}), .{ .size = 11.5, .color = th.muted, .tabular = true });
                }
            }
            const here = s.library.installed(m.id);
            const in_use = std.mem.eql(u8, s.settings.model, m.id);
            if (downloading and s.library.downloading == i) {
                if (kit.button(c, "Cancel", .{ .variant = .ghost, .size = .sm }).clicked) s.host.do(.cancel_download);
            } else if (here and m.kind != .speech) {
                // Used when its switch in Settings is on.
                const on = if (m.kind == .cleanup) s.settings.cleanup else s.settings.meetings and s.settings.speakers;
                kit.tag(c, if (on) "In use" else "Here", .{ .status = if (on) .success else .neutral, .pill = true, .icon = "checkmark" });
            } else if (here and in_use) {
                inUse(s, c);
            } else if (here) {
                if (kit.button(c, "Use", .{ .size = .sm }).clicked) s.host.do(.{ .use_model = m.id });
            } else if (kit.button(c, "Download", .{ .size = .sm, .icon = "arrow.down.circle", .disabled = downloading }).clicked) {
                s.host.do(.{ .download = i });
            }
        }
    }
    if (phase == .failed) {
        _ = kit.alert(c, .{ .status = .danger, .title = "The download didn't finish", .description = "Check the connection and try again." });
    }

    {
        const box = view.card(c);
        defer box.end();
        const own = models.isFile(s.settings.model);
        const line = view.row(c, "A checkpoint of your own", if (own) s.settings.model else "A Parakeet checkpoint folder (config.json and model.safetensors) already on this Mac.");
        defer line.end();
        if (own) inUse(s, c);
        if (kit.button(c, "Choose folder…", .{ .size = .sm }).clicked) s.host.do(.choose_model_file);
    }
}

/// The model in use, and whether it is loaded yet.
fn inUse(s: *State, c: *ui.Context) void {
    switch (s.model) {
        .loading => {
            kit.spinner(c, .{ .size = 14 });
            kit.tag(c, "Loading", .{ .status = .neutral, .pill = true });
        },
        .failed => kit.tag(c, "Couldn't load", .{ .status = .danger, .pill = true }),
        else => kit.tag(c, "In use", .{ .status = .success, .pill = true, .icon = "checkmark" }),
    }
}

fn size(c: *ui.Context, mb: u32) []const u8 {
    if (mb >= 1000) return c.print("{d:.1} GB.", .{@as(f32, @floatFromInt(mb)) / 1000});
    return c.print("{d} MB.", .{mb});
}
