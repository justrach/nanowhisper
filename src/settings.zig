//! What nanowhisper remembers between launches, in the system's defaults
//! (a store in memory in tests). Read once at launch into this struct;
//! each setter writes its value through.
const std = @import("std");
const nanoui = @import("nanoui");
const Choice = @import("shortcut.zig").Choice;
const Mode = @import("dictation.zig").Mode;

/// Where the indicator shows while dictating.
pub const Hud = enum {
    top,
    bottom,
    off,

    pub const labels = [_][]const u8{ "Top", "Bottom", "Off" };
};

/// What happens to the Mac's sound during a take.
pub const WhileDictating = enum {
    nothing,
    mute,

    pub const labels = [_][]const u8{ "Do nothing", "Mute" };
};

/// How long dictations stay in History.
pub const Retention = enum {
    off,
    day,
    week,
    month,
    forever,

    pub const labels = [_][]const u8{ "Off", "24 hours", "7 days", "30 days", "Forever" };

    /// Seconds an entry is kept; null keeps it for good.
    pub fn seconds(r: Retention) ?i64 {
        return switch (r) {
            .off => 0,
            .day => 24 * 3600,
            .week => 7 * 24 * 3600,
            .month => 30 * 24 * 3600,
            .forever => null,
        };
    }
};

/// The languages offered: a code Whisper knows, and its name.
pub const languages = [_]struct { []const u8, []const u8 }{
    .{ "auto", "Detect" },   .{ "en", "English" },    .{ "zh", "Chinese" }, .{ "es", "Spanish" },
    .{ "hi", "Hindi" },      .{ "fr", "French" },     .{ "de", "German" },  .{ "ja", "Japanese" },
    .{ "ko", "Korean" },     .{ "pt", "Portuguese" }, .{ "it", "Italian" }, .{ "nl", "Dutch" },
    .{ "ru", "Russian" },    .{ "tr", "Turkish" },    .{ "pl", "Polish" },  .{ "sv", "Swedish" },
    .{ "id", "Indonesian" }, .{ "ms", "Malay" },      .{ "ta", "Tamil" },   .{ "vi", "Vietnamese" },
    .{ "th", "Thai" },       .{ "ar", "Arabic" },     .{ "he", "Hebrew" },  .{ "uk", "Ukrainian" },
};

pub const Settings = struct {
    store: nanoui.kv.Store,
    gpa: std.mem.Allocator,
    shortcut: Choice = .dictate,
    paste_last: Choice = .paste_last,
    mode: Mode = .hold_or_double,
    /// An index into `languages`.
    language: usize = 0,
    hud: Hud = .bottom,
    retention: Retention = .week,
    sounds: bool = true,
    /// The clipboard as it was comes back after a paste.
    restore_clipboard: bool = true,
    /// The microphone stays open between takes, so a take can begin 450 ms
    /// before its key (the system's microphone indicator stays lit).
    mic_ready: bool = true,
    while_dictating: WhileDictating = .nothing,
    /// Output steps: everything lowered; the last full stop left off.
    lowercase: bool = false,
    no_final_period: bool = false,
    /// The clean-up model tidies each dictation before it is pasted.
    cleanup: bool = false,
    /// The words are shown under the indicator while they are spoken.
    live: bool = true,
    /// A dictation right after another reads on from it.
    join: bool = true,
    dock_icon: bool = true,
    /// Meetings can be recorded (the Meetings page). Off until asked for.
    meetings: bool = false,
    /// The people on the other side of a meeting are told apart by voice.
    speakers: bool = false,
    /// The welcome was finished.
    welcomed: bool = false,
    /// The model in use: a catalog id ("base.en") or a file's path. Owned.
    model: []u8 = &.{},
    /// Names to spell as given, one a line. Owned.
    vocabulary: []u8 = &.{},
    /// "heard => written", one a line. Owned.
    replacements: []u8 = &.{},

    pub fn load(gpa: std.mem.Allocator, store: nanoui.kv.Store) Settings {
        var s: Settings = .{ .store = store, .gpa = gpa };
        if (s.text("shortcut")) |v| {
            defer gpa.free(v);
            if (Choice.decode(v)) |c| s.shortcut = c;
        }
        if (s.text("paste_last")) |v| {
            defer gpa.free(v);
            if (Choice.decode(v)) |c| s.paste_last = c;
        }
        s.mode = s.choice(Mode, "mode") orelse .hold_or_double;
        s.while_dictating = s.choice(WhileDictating, "while_dictating") orelse .nothing;
        s.mic_ready = s.flag("mic_ready") orelse true;
        s.lowercase = s.flag("lowercase") orelse false;
        s.no_final_period = s.flag("no_final_period") orelse false;
        s.cleanup = s.flag("cleanup") orelse false;
        s.live = s.flag("live") orelse true;
        s.join = s.flag("join") orelse true;
        s.dock_icon = s.flag("dock_icon") orelse true;
        s.meetings = s.flag("meetings") orelse false;
        s.speakers = s.flag("speakers") orelse false;
        s.hud = s.choice(Hud, "hud") orelse .bottom;
        s.retention = s.choice(Retention, "retention") orelse .week;
        if (s.text("language")) |v| {
            defer gpa.free(v);
            for (languages, 0..) |l, i| if (std.mem.eql(u8, l[0], v)) {
                s.language = i;
            };
        }
        s.sounds = s.flag("sounds") orelse true;
        s.restore_clipboard = s.flag("restore_clipboard") orelse true;
        s.welcomed = s.flag("welcomed") orelse false;
        s.model = s.text("model") orelse &.{};
        s.vocabulary = s.text("vocabulary") orelse &.{};
        s.replacements = s.text("replacements") orelse &.{};
        return s;
    }

    pub fn deinit(s: *Settings) void {
        s.gpa.free(s.model);
        s.gpa.free(s.vocabulary);
        s.gpa.free(s.replacements);
    }

    /// The language's code, as the model takes it.
    pub fn languageCode(s: *const Settings) []const u8 {
        return languages[s.language][0];
    }

    pub fn setShortcut(s: *Settings, c: Choice) void {
        s.shortcut = c;
        var buf: [32]u8 = undefined;
        s.put("shortcut", c.encode(&buf));
    }

    pub fn setPasteLast(s: *Settings, c: Choice) void {
        s.paste_last = c;
        var buf: [32]u8 = undefined;
        s.put("paste_last", c.encode(&buf));
    }

    pub fn setMode(s: *Settings, m: Mode) void {
        s.mode = m;
        s.put("mode", @tagName(m));
    }

    pub fn setHud(s: *Settings, h: Hud) void {
        s.hud = h;
        s.put("hud", @tagName(h));
    }

    pub fn setRetention(s: *Settings, r: Retention) void {
        s.retention = r;
        s.put("retention", @tagName(r));
    }

    pub fn setLanguage(s: *Settings, index: usize) void {
        s.language = @min(index, languages.len - 1);
        s.put("language", s.languageCode());
    }

    pub fn setWhileDictating(s: *Settings, w: WhileDictating) void {
        s.while_dictating = w;
        s.put("while_dictating", @tagName(w));
    }

    /// One of the plain on/off settings, by its field's name.
    pub fn setFlag(s: *Settings, comptime field: []const u8, on: bool) void {
        @field(s, field) = on;
        s.put(field, if (on) "1" else "0");
    }

    pub fn setSounds(s: *Settings, on: bool) void {
        s.sounds = on;
        s.put("sounds", if (on) "1" else "0");
    }

    pub fn setRestoreClipboard(s: *Settings, on: bool) void {
        s.restore_clipboard = on;
        s.put("restore_clipboard", if (on) "1" else "0");
    }

    pub fn setWelcomed(s: *Settings, on: bool) void {
        s.welcomed = on;
        s.put("welcomed", if (on) "1" else "0");
    }

    pub fn setModel(s: *Settings, id: []const u8) void {
        s.own(&s.model, "model", id);
    }

    pub fn setVocabulary(s: *Settings, words: []const u8) void {
        s.own(&s.vocabulary, "vocabulary", words);
    }

    pub fn setReplacements(s: *Settings, lines: []const u8) void {
        s.own(&s.replacements, "replacements", lines);
    }

    fn own(s: *Settings, field: *[]u8, comptime name: []const u8, value: []const u8) void {
        const copy = s.gpa.dupe(u8, value) catch return;
        s.gpa.free(field.*);
        field.* = copy;
        s.put(name, value);
    }

    fn put(s: *Settings, comptime name: []const u8, value: []const u8) void {
        s.store.set(prefix ++ name, value) catch {};
    }

    fn text(s: *Settings, comptime name: []const u8) ?[]u8 {
        return s.store.get(s.gpa, prefix ++ name) catch null;
    }

    fn flag(s: *Settings, comptime name: []const u8) ?bool {
        const v = s.text(name) orelse return null;
        defer s.gpa.free(v);
        return std.mem.eql(u8, v, "1");
    }

    fn choice(s: *Settings, comptime E: type, comptime name: []const u8) ?E {
        const v = s.text(name) orelse return null;
        defer s.gpa.free(v);
        return std.meta.stringToEnum(E, v);
    }
};

const prefix = "nanowhisper.";

test "settings come back as they were set" {
    const gpa = std.testing.allocator;
    var mem: nanoui.kv.Memory = .{ .gpa = gpa };
    defer mem.deinit();
    {
        var s = Settings.load(gpa, mem.store());
        defer s.deinit();
        // A first launch: the defaults.
        try std.testing.expect(s.shortcut.eql(.dictate));
        try std.testing.expectEqual(Mode.hold_or_double, s.mode);
        try std.testing.expect(s.mic_ready and s.join and !s.lowercase and !s.meetings);
        try std.testing.expectEqual(Retention.week, s.retention);
        try std.testing.expectEqualStrings("auto", s.languageCode());
        try std.testing.expect(!s.welcomed);
        s.setMode(.tap);
        s.setShortcut(.{ .code = 96, .mods = 0 });
        s.setLanguage(1);
        s.setHud(.bottom);
        s.setRetention(.forever);
        s.setSounds(false);
        s.setFlag("mic_ready", false);
        s.setFlag("no_final_period", true);
        s.setFlag("meetings", true);
        s.setWhileDictating(.mute);
        s.setModel("large-v3-turbo-q5_0");
        s.setVocabulary("Zig\nnanoui");
        s.setWelcomed(true);
    }
    var s = Settings.load(gpa, mem.store());
    defer s.deinit();
    try std.testing.expectEqual(Mode.tap, s.mode);
    try std.testing.expect(s.shortcut.eql(.{ .code = 96, .mods = 0 }));
    try std.testing.expectEqualStrings("en", s.languageCode());
    try std.testing.expectEqual(Hud.bottom, s.hud);
    try std.testing.expectEqual(Retention.forever, s.retention);
    try std.testing.expect(!s.sounds);
    try std.testing.expect(!s.mic_ready and s.no_final_period and s.meetings);
    try std.testing.expectEqual(WhileDictating.mute, s.while_dictating);
    try std.testing.expect(s.welcomed);
    try std.testing.expectEqualStrings("large-v3-turbo-q5_0", s.model);
    try std.testing.expectEqualStrings("Zig\nnanoui", s.vocabulary);
    try std.testing.expectEqualStrings("", s.replacements);
}
