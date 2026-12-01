//! History: past dictations, newest first, searched as you type. A row
//! opens the entry beside the list: all of it, what the model first wrote,
//! and how long it took.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const kit = nanoui.kit;
const view = @import("view.zig");
const State = view.State;
const Entry = @import("history.zig").Entry;

const row_height = 58;

pub fn draw(s: *State, c: *ui.Context) void {
    const th = c.theme;
    sync(s);
    const body = ui.div(c).column().sizeFull().px(32).pt(44).pb(20).gap(14);
    defer body.end();
    {
        const head = ui.div(c).row().wFull().itemsCenter().gap(10);
        defer head.end();
        ui.text(c, "History", .{ .size = 22, .weight = .bold });
        ui.spacer(c);
        _ = ui.textField(c, &s.search, .{ .placeholder = "Search history", .width = .{ .px = 220 } });
        if (kit.button(c, "Clear all…", .{ .variant = .ghost, .disabled = s.history.entries.items.len == 0 }).clicked) s.confirm_clear = true;
    }
    if (s.settings.retention == .off) {
        _ = kit.alert(c, .{ .status = .info, .title = "History is off", .description = "Dictations are not kept. Change it in Settings." });
    }

    if (s.matches.items.len == 0) {
        const hole = ui.div(c).column().wFull().grow().center();
        defer hole.end();
        if (s.history.entries.items.len == 0)
            kit.empty(c, .{ .icon = "clock.arrow.circlepath", .title = "No dictations yet", .description = "They are kept here, on this Mac, for as long as Settings says." })
        else
            kit.empty(c, .{ .icon = "magnifyingglass", .title = "Nothing matches", .description = "Try fewer words." });
    } else {
        const split = ui.div(c).row().wFull().grow().gap(14);
        defer split.end();
        {
            const list = ui.div(c).column().grow().hFull().rounded(10).bg(th.surface).border(th.border).clip();
            defer list.end();
            var rows = ui.list(c, .{ .count = s.matches.items.len, .row_height = row_height });
            while (rows.next()) |i| {
                const e = s.history.entries.items[s.matches.items[i]];
                ui.keyInt(c, e.id);
                if (entryRow(s, c, e)) s.selected = if (s.selected == e.id) null else e.id;
            }
            rows.end();
        }
        if (s.selected) |id| if (s.history.find(id)) |e| detail(s, c, e);
    }

    if (kit.dialog(c, "clear-history", &s.confirm_clear, .{ .title = "Clear all history?", .description = "Every dictation kept here is deleted. This can't be undone.", .ok = "Clear", .ok_variant = .danger })) |d| {
        if (d.end() == .ok) {
            s.pending = .clear;
            c.changed = true;
        }
    }
}

/// The search's matches, found again only when it or the history changed.
fn sync(s: *State) void {
    const q = s.search.text();
    if (s.matches_at == s.history.revision and std.mem.eql(u8, s.matches_for.items, q)) return;
    s.history.search(s.gpa, q, &s.matches) catch {};
    s.matches_for.clearRetainingCapacity();
    s.matches_for.appendSlice(s.gpa, q) catch {};
    s.matches_at = s.history.revision;
}

fn entryRow(s: *State, c: *ui.Context, e: Entry) bool {
    const th = c.theme;
    const on = s.selected == e.id;
    var line = ui.div(c).column().wFull().h(row_height).px(14).gap(3).justifyCenter();
    line = if (on) line.bg(th.accent.alpha(0.12)) else line.hover(th.surface_hover);
    defer line.end();
    ui.text(c, e.text, .{ .size = 13, .truncate = .ellipsis });
    ui.text(c, view.ago(c, s.now, e.at), .{ .size = 11.5, .color = th.muted });
    return line.clicked();
}

fn detail(s: *State, c: *ui.Context, e: Entry) void {
    const th = c.theme;
    const pane = ui.div(c).column().w(300).hFull().rounded(10).bg(th.surface).border(th.border).p(16).gap(12).scrollY();
    defer pane.end();
    ui.text(c, e.text, .{ .size = 13.5, .wrap = true, .leading = 1.35 });
    if (e.raw.len > 0 and !std.mem.eql(u8, e.raw, e.text)) {
        ui.divider(c);
        fact(c, "As the model wrote it", e.raw);
    }
    ui.divider(c);
    fact(c, "When", view.ago(c, s.now, e.at));
    if (e.model.len > 0) fact(c, "Speech model", e.model);
    if (e.seconds > 0) fact(c, "Spoken for", c.print("{d:.1} s", .{e.seconds}));
    if (e.ms > 0) fact(c, "Written in", c.print("{d:.1} s", .{@as(f32, @floatFromInt(e.ms)) / 1000}));
    const actions = ui.div(c).row().wFull().gap(8).pt(4);
    defer actions.end();
    if (kit.button(c, "Copy", .{ .variant = .primary, .size = .sm, .icon = "doc.on.doc" }).clicked) {
        s.host.do(.{ .copy = e.text });
        s.toaster.push(.{ .status = .success, .title = "Copied", .duration = 1.6 });
    }
    if (kit.button(c, "Delete", .{ .variant = .ghost, .size = .sm, .icon = "trash" }).clicked) {
        s.pending = .{ .delete = e.id };
        c.changed = true;
    }
}

fn fact(c: *ui.Context, name: []const u8, value: []const u8) void {
    const line = ui.div(c).column().wFull().gap(2);
    defer line.end();
    ui.text(c, name, .{ .size = 11.5, .color = c.theme.muted });
    ui.text(c, value, .{ .size = 12.5, .wrap = true });
}
