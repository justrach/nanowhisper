//! The window by keyboard. Offered what the page's own fields and dialogs
//! did not take:
//!
//!   Escape      back out of what is open (a dictation's detail, a search,
//!               a meeting); with nothing open, the window is put away
//!   ⌘1 to ⌘6    the pages, in the sidebar's order
//!   ⌘F          History, with the cursor in its search
//!   ⌘,          Settings
//!   ⌘W          the window is put away (the keys and the menu bar go on)
//!   ↑ ↓         through History's dictations
//!
//! While a shortcut is being recorded in Settings every key is that shortcut's.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const view = @import("view.zig");
const State = view.State;
const Page = view.Page;

const Key = ui.Shortcut;

pub fn handle(s: *State, c: *ui.Context) void {
    if (s.recording != null) return;
    for (std.enums.values(Page), 0..) |page, i| {
        if (c.shortcut(.{ .key = @intCast('1' + i), .cmd = true })) s.page = page;
    }
    if (c.shortcut(.{ .key = ',', .cmd = true })) s.page = .settings;
    if (c.shortcut(.{ .key = 'f', .cmd = true })) {
        s.page = .history;
        s.search.focus();
    }
    if (c.shortcut(.{ .key = 'w', .cmd = true })) s.host.do(.hide_window);
    if (s.page == .history) {
        if (c.shortcut(.{ .key = Key.down })) step(s, 1);
        if (c.shortcut(.{ .key = Key.up })) step(s, -1);
    }
    if (c.shortcut(.{ .key = Key.escape }) and !back(s)) s.host.do(.hide_window);
}

/// Closes what is open on the page in front. False when nothing was.
pub fn back(s: *State) bool {
    switch (s.page) {
        .history => {
            if (s.selected != null) {
                s.selected = null;
                return true;
            }
            if (s.search.text().len > 0) {
                s.search.clear();
                return true;
            }
        },
        .meetings => {
            // One being recorded stays in front: it is what is happening.
            const p = &s.meetings;
            if (p.screen == .one and !p.recording and !p.finishing) {
                p.screen = .all;
                return true;
            }
        },
        else => {},
    }
    return false;
}

/// The dictation after (or before) the one selected, among those the
/// search shows; the first, from none.
fn step(s: *State, by: i32) void {
    const shown = s.matches.items;
    if (shown.len == 0) return;
    const entries = s.history.entries.items;
    var at: ?usize = null;
    if (s.selected) |id| {
        for (shown, 0..) |index, i| {
            if (entries[index].id == id) at = i;
        }
    }
    const next: usize = if (at) |i| @intCast(std.math.clamp(@as(i64, @intCast(i)) + by, 0, @as(i64, @intCast(shown.len - 1)))) else 0;
    s.selected = entries[shown[next]].id;
}
