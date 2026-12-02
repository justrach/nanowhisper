//! nanowhisper's window: a sidebar of six pages beside the page chosen.
//! The view is a function of `State`; whatever needs the system (a
//! permission, a download, the key being recorded) is asked of the `Host`,
//! which the app answers (app.zig) and tests record.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const kit = nanoui.kit;
const Settings = @import("settings.zig").Settings;
const History = @import("history.zig").History;
const Library = @import("models.zig").Library;
const dictation = @import("dictation.zig");
const engine = @import("engine.zig");
const Slot = @import("hotkey_mac.zig").Slot;
const home = @import("view_home.zig");
const history_page = @import("view_history.zig");
const models_page = @import("view_models.zig");
const settings_page = @import("view_settings.zig");
const meetings_page = @import("view_meetings.zig");
const palette = @import("palette.zig");
const keys = @import("view_keys.zig");

pub const Page = enum {
    home,
    history,
    meetings,
    words,
    models,
    settings,

    const rows = [_]struct { Page, []const u8, []const u8 }{
        .{ .home, "house", "Home" },
        .{ .history, "clock.arrow.circlepath", "History" },
        .{ .meetings, "person.2", "Meetings" },
        .{ .words, "character.book.closed", "Words" },
        .{ .models, "waveform", "Models" },
        .{ .settings, "gearshape", "Settings" },
    };
};

/// What the view asks of the app.
pub const Action = union(enum) {
    /// Record a key for a slot in Settings; null stops recording.
    record: ?Slot,
    /// A shortcut was changed: register it.
    shortcuts_changed,
    /// A setting the system has to be told about changed (the microphone
    /// kept ready, the Dock icon, the mode).
    settings_changed,
    open_at_login: bool,
    ask_microphone,
    ask_accessibility,
    /// Fetch a catalog model.
    download: usize,
    cancel_download,
    /// Load this model (a catalog id or a file's path) and keep it.
    use_model: []const u8,
    /// Pick a checkpoint folder from disk.
    choose_model_file,
    copy: []const u8,
    /// Start or stop a take from the window's own button.
    dictate,
    /// Put the window away (Escape with nothing open, ⌘W).
    hide_window,
    /// Start recording a meeting, or stop the one being recorded.
    meeting,
    /// Play the sample call into a meeting, to see the page at work.
    sample_meeting,
};

pub const Host = struct {
    ctx: ?*anyopaque = null,
    func: ?*const fn (ctx: ?*anyopaque, action: Action) void = null,

    pub fn do(h: Host, action: Action) void {
        if (h.func) |f| f(h.ctx, action);
    }
};

/// Whether the system lets the app hear: never asked, refused, or allowed.
pub const Permission = enum { unknown, denied, granted };

pub const State = struct {
    gpa: std.mem.Allocator,
    settings: *Settings,
    history: *History,
    library: *Library,
    host: Host = .{},
    version: []const u8 = "0.1.0",
    page: Page = .home,

    // What the app reports, kept current by it.
    phase: dictation.Phase = .idle,
    model: engine.Status = .empty,
    microphone: Permission = .unknown,
    accessibility: bool = false,
    /// Seconds since 1970, for "5 min ago".
    now: i64 = 0,
    /// Option alone can't be watched yet (no Accessibility): the fallback
    /// combination stands in.
    shortcut_fallback: bool = false,
    /// macOS opens the app at login.
    login: bool = false,

    // Settings: the key being recorded, and whether the last one pressed
    // could not be used.
    recording: ?Slot = null,
    refused: bool = false,

    // History: the search, what it found (kept until the search or the
    // history changes), and the entry open beside the list.
    search: ui.TextBuffer = .{},
    matches: std.ArrayList(u32) = .empty,
    matches_for: std.ArrayList(u8) = .empty,
    matches_at: u64 = std.math.maxInt(u64),
    selected: ?u64 = null,
    confirm_clear: bool = false,
    /// A deletion asked for while the frame still showed the entries:
    /// done as the next one starts, when nothing holds their text.
    pending: ?Pending = null,

    // Words: the replacements, edited here and saved as they change.
    replacements: ui.TextBuffer = .{},
    words_loaded: bool = false,

    // Meetings: what is on disk, the one open, and the one being recorded.
    meetings: meetings_page.Pane = .{},

    toaster: kit.Toaster,

    pub const Pending = union(enum) { delete: u64, clear };

    pub fn init(gpa: std.mem.Allocator, settings: *Settings, history: *History, library: *Library) State {
        return .{ .gpa = gpa, .settings = settings, .history = history, .library = library, .toaster = .{ .gpa = gpa } };
    }

    pub fn deinit(s: *State) void {
        s.search.deinit();
        s.replacements.deinit();
        s.matches.deinit(s.gpa);
        s.matches_for.deinit(s.gpa);
        s.meetings.deinit();
        s.toaster.deinit();
    }

    /// Whether a model is chosen and its file is there.
    pub fn hasModel(s: *const State) bool {
        return s.library.installed(s.settings.model);
    }

    /// Everything dictation needs is in place.
    pub fn ready(s: *const State) bool {
        return s.hasModel() and s.model != .failed and s.microphone == .granted and s.accessibility;
    }

    pub fn view(s: *State, c: *ui.Context) void {
        // The palette before anything reads the theme.
        palette.apply(c);
        const k = palette.roles(c.theme.dark);
        if (s.pending) |p| {
            s.pending = null;
            s.selected = null;
            switch (p) {
                .delete => |id| s.history.remove(id),
                .clear => s.history.clear(),
            }
        }
        s.meetings.settle();
        {
            const root = ui.div(c).row().sizeFull().bg(k.shell);
            defer root.end();
            s.sidebar(c);
            // The page: a rounded panel of paper set into the shell.
            const frame = ui.div(c).column().grow().hFull().pt(8).pr(8).pb(8);
            defer frame.end();
            const content = ui.div(c).column().sizeFull().rounded(12).bg(k.paper).border(k.border).clip();
            defer content.end();
            switch (s.page) {
                .home => home.draw(s, c),
                .history => history_page.draw(s, c),
                .meetings => meetings_page.draw(s, c),
                .words => settings_page.words(s, c),
                .models => models_page.draw(s, c),
                .settings => settings_page.draw(s, c),
            }
        }
        s.toaster.view(c);
        // Last: what the page's own fields and dialogs did not take.
        keys.handle(s, c);
    }

    fn sidebar(s: *State, c: *ui.Context) void {
        const th = c.theme;
        c.title_bar_height = 40;
        const bar = ui.div(c).column().w(188).hFull().pb(12);
        defer bar.end();
        {
            // The name shares the title bar with the traffic lights, at their right.
            const head = ui.div(c).row().wFull().h(c.title_bar_height).px(14).itemsCenter();
            defer head.end();
            ui.spacer(c);
            ui.text(c, "nanowhisper", .{ .size = 13, .weight = .semibold, .color = th.muted });
        }
        {
            const nav = ui.div(c).column().wFull().grow().px(10).pt(6).gap(2);
            defer nav.end();
            for (Page.rows) |r| if (navRow(c, r[1], r[2], s.page == r[0])) {
                s.page = r[0];
            };
        }
        const foot = ui.div(c).row().wFull().px(16).itemsCenter().gap(6);
        defer foot.end();
        ui.icon(c, "lock", .{ .size = 11, .color = th.muted });
        ui.text(c, c.print("On this Mac · v{s}", .{s.version}), .{ .size = 11, .color = th.muted });
    }
};

fn navRow(c: *ui.Context, icon: []const u8, label: []const u8, selected: bool) bool {
    const th = c.theme;
    ui.key(c, label);
    var item = ui.div(c).row().wFull().px(10).py(6).gap(8).itemsCenter().rounded(7);
    // The page chosen is a wash of ink, not a filled row.
    item = if (selected) item.bg(th.text.alpha(0.08)) else item.hover(th.text.alpha(0.05));
    defer item.end();
    ui.icon(c, icon, .{ .size = 14, .frame = 18, .color = th.text });
    ui.text(c, label, .{ .size = 13, .weight = if (selected) .medium else .regular, .color = th.text });
    return item.clicked();
}

/// A page's frame: its title under the title bar, then its content, scrolling.
pub fn page(c: *ui.Context, title: []const u8, subtitle: []const u8) ui.Div {
    const body = ui.div(c).column().sizeFull().scrollY().px(32).pt(44).pb(28).gap(18);
    {
        const head = ui.div(c).column().wFull().gap(4);
        defer head.end();
        ui.text(c, title, .{ .size = 22, .weight = .bold });
        if (subtitle.len > 0) ui.text(c, subtitle, .{ .size = 13, .color = c.theme.muted, .wrap = true });
    }
    return body;
}

/// A group of rows on a raised surface.
pub fn card(c: *ui.Context) ui.Div {
    const t = kit.tokens(c);
    return ui.div(c).column().wFull().rounded(10).bg(t.surface).border(t.border);
}

/// A setting: its name and what it does at the left, its control at the
/// right (built by the caller between this and `end`).
pub fn row(c: *ui.Context, title: []const u8, about: []const u8) ui.Div {
    const line = ui.div(c).row().wFull().px(16).py(12).gap(16).itemsCenter();
    {
        const words = ui.div(c).column().grow().gap(2);
        defer words.end();
        ui.text(c, title, .{ .size = 13, .weight = .medium });
        if (about.len > 0) ui.text(c, about, .{ .size = 12, .color = c.theme.muted, .wrap = true });
    }
    return line;
}

/// "just now", "5 min ago", "3 h ago", "2 d ago".
pub fn ago(c: *ui.Context, now: i64, at: i64) []const u8 {
    const d = @max(0, now - at);
    if (d < 60) return "just now";
    if (d < 3600) return c.print("{d} min ago", .{@divTrunc(d, 60)});
    if (d < 24 * 3600) return c.print("{d} h ago", .{@divTrunc(d, 3600)});
    return c.print("{d} d ago", .{@divTrunc(d, 24 * 3600)});
}
