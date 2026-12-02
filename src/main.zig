//! nanowhisper: local voice dictation for the Mac, drawn by nanoui. Hold a
//! key, speak, and the words are pasted where the cursor is. The speech
//! model runs on this Mac; after its download nothing leaves it.
//!
//!   nanowhisper                         the app: a window, a menu bar icon, the keys
//!   nanowhisper --sample-meeting        the app, opening on a sample call being written
//!   nanowhisper transcribe FILE.wav     a recording's words on stdout
//!   nanowhisper history [--grep TEXT]   past dictations
//!   nanowhisper meetings list|show ID   recorded meetings, and one's transcript
//!   nanowhisper mcp                     a Model Context Protocol server on stdio
const std = @import("std");
const nanoui = @import("nanoui");
const build_options = @import("build_options");
const cli = @import("cli.zig");
const models = @import("models.zig");
const mcp = @import("mcp.zig");
const log = @import("log.zig");
const windows = @import("windows_mac.zig");
const Live = @import("app.zig").Live;
const State = @import("view.zig").State;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 1 and std.mem.eql(u8, args[1], "transcribe")) {
        var rest: std.ArrayList([]const u8) = .empty;
        for (args[1..]) |a| try rest.append(init.arena.allocator(), a);
        std.process.exit(cli.run(init.gpa, init.io, rest.items, defaultModel(init)));
    }
    if (args.len > 1 and (std.mem.eql(u8, args[1], "mcp") or std.mem.eql(u8, args[1], "history") or std.mem.eql(u8, args[1], "meetings"))) {
        const a = init.arena.allocator();
        const data = try nanoui.path(a, .data, "nanowhisper");
        const history_path = try std.fs.path.join(a, &.{ data, "history.jsonl" });
        if (std.mem.eql(u8, args[1], "history")) {
            var rest: std.ArrayList([]const u8) = .empty;
            for (args[2..]) |arg| try rest.append(a, arg);
            std.process.exit(cli.history(init.gpa, init.io, rest.items, history_path));
        }
        if (std.mem.eql(u8, args[1], "meetings") and args.len == 5 and std.mem.eql(u8, args[2], "probe"))
            std.process.exit(@import("meeting_probe.zig").run(init.gpa, init.io, std.fmt.parseInt(u32, args[3], 10) catch 8, args[4]));
        if (std.mem.eql(u8, args[1], "meetings") and args.len == 5 and std.mem.eql(u8, args[2], "replay"))
            std.process.exit(@import("meeting_probe.zig").replay(init.gpa, init.io, args[3], args[4], defaultModel(init) orelse "", voiceModel(init)));
        if (std.mem.eql(u8, args[1], "meetings")) std.process.exit(cli.meetings(init.gpa, init.io, args[2..], data));
        var lazy: cli.LazyModel = .{ .gpa = init.gpa, .io = init.io, .checkpoint = defaultModel(init) };
        defer lazy.deinit();
        var server: mcp.Server = .{
            .gpa = init.gpa,
            .io = init.io,
            .history_path = history_path,
            .data_dir = data,
            .version = build_options.version,
            .transcribe = .{ .ctx = &lazy, .func = cli.LazyModel.transcribe },
        };
        return server.serve();
    }

    // A word that is not a command is a mistake, not a reason to open a window.
    if (args.len > 1 and !std.mem.startsWith(u8, args[1], "-")) {
        std.debug.print("nanowhisper: unknown command \"{s}\"\n\nusage: nanowhisper                         open the app\n       nanowhisper transcribe FILE.wav\n       nanowhisper history [--grep TEXT] [--limit N] [--json]\n       nanowhisper meetings list|show ID [--json]\n       nanowhisper mcp\n", .{args[1]});
        std.process.exit(2);
    }

    log.open();
    log.line("---- nanowhisper {s} launched (pid {d})", .{ build_options.version, std.c.getpid() });
    var live: Live = undefined;
    const app = try nanoui.App.create(init, .{
        .on_terminate = Live.terminating,
        .name = "nanowhisper",
        // Closing the window leaves the keys and the menu bar icon working.
        .quit_on_last_window_closed = false,
        .ctx = &live,
        .on_reopen = Live.reopened,
        .on_active = Live.activated,
    });
    defer app.destroy();

    // A headless run (a snapshot, a script) keeps to itself: settings in
    // memory, files in the temporary folder, nothing of the user's read.
    var memory: nanoui.kv.Memory = .{ .gpa = app.gpa };
    defer memory.deinit();
    const data = if (app.flags.hidden)
        try std.fs.path.join(app.gpa, &.{ try nanoui.path(init.arena.allocator(), .temp, "nanowhisper"), "nanowhisper-headless" })
    else
        try nanoui.path(app.gpa, .data, "nanowhisper");
    defer app.gpa.free(data);

    try live.init(app, if (app.flags.hidden) memory.store() else nanoui.kv.standard(), data, build_options.version);
    defer live.deinit();
    live.window = try app.newWindow(.{
        .title = "nanowhisper",
        .width = 880,
        .height = 620,
        .min_width = 700,
        .min_height = 480,
        .title_bar = .hidden,
        .visible = false,
        .icon = if (app.flags.hidden) null else @embedFile("icon"),
        .frame_autosave = if (app.flags.hidden) null else "nanowhisper.main",
        .should_close = .{ .ctx = &live, .func = Live.shouldClose },
        .content = .{ .view = .init(&live.state, State.view) },
    });
    // NANOWHISPER_SMOKE (with a headless flag): the whole live start-up,
    // keys, microphone and model included, with no window shown; a model
    // folder as its value is loaded too. For finding what a launch trips on.
    const smoke = init.environ_map.get("NANOWHISPER_SMOKE");
    if (app.flags.hidden and smoke == null) return app.run();
    if (app.flags.hidden) {
        if (smoke.?.len > 1) live.settings.setModel(smoke.?);
        std.debug.print("smoke: going live\n", .{});
        live.smoke = true;
        live.goLive();
        nanoui.App.after(2500, &live, Live.smokeStep);
        nanoui.App.after(5500, &live, Live.smokeStep);
        if (init.environ_map.get("NANOWHISPER_SMOKE_SAY")) |words| {
            const out = @import("app_deliver.zig");
            out.smoke_say = words;
            live.settings.cleanup = true;
            // A smoke run keeps to a folder of its own: the clean-up model is named.
            if (init.environ_map.get("NANOWHISPER_SMOKE_CLEANUP")) |folder| live.cleaner.load(folder);
            nanoui.App.after(7000, &live, out.smokeSayC);
        }
        std.debug.print("smoke: live; running\n", .{});
        try app.run();
        if (live.history.last()) |e| std.debug.print("smoke: last dictation kept: \"{s}\" (heard as \"{s}\")\n", .{ e.text, e.raw });
        std.debug.print("smoke: run loop ended; microphone {s}, accessibility {}, tap {}, mic open {}, model {s}, shortcut {f}, mode {s}\n", .{
            @tagName(live.state.microphone), live.state.accessibility,   live.tap.running(),
            live.mic.queue != null,          @tagName(live.state.model), live.settings.shortcut,
            @tagName(live.settings.mode),
        });
        return;
    }
    windows.followDesktops(live.window.?);
    live.goLive();
    for (args[1..]) |arg| if (std.mem.eql(u8, arg, "--sample-meeting")) @import("app_meeting.zig").demo(&live);
    live.showWindow();
    log.line("window shown; running", .{});
    try app.run();
    log.line("run loop ended", .{});
}

/// The checkpoint `transcribe` uses when none is named: $NANOWHISPER_MODEL,
/// else the one the app downloaded.
/// The voice model's folder: NANOWHISPER_VOICES, or the catalog's if it is here.
fn voiceModel(init: std.process.Init) ?[]const u8 {
    if (init.environ_map.get("NANOWHISPER_VOICES")) |m| return m;
    const a = init.arena.allocator();
    const data = nanoui.path(a, .data, "nanowhisper") catch return null;
    const folder = std.fs.path.join(a, &.{ data, "models", models.catalog[models.voices].id }) catch return null;
    const weights = std.fs.path.join(a, &.{ folder, "model.safetensors" }) catch return null;
    std.Io.Dir.cwd().access(init.io, weights, .{}) catch return null;
    return folder;
}

fn defaultModel(init: std.process.Init) ?[]const u8 {
    if (init.environ_map.get("NANOWHISPER_MODEL")) |m| return m;
    const a = init.arena.allocator();
    const data = nanoui.path(a, .data, "nanowhisper") catch return null;
    const folder = std.fs.path.join(a, &.{ data, "models", models.catalog[models.recommended].id }) catch return null;
    const weights = std.fs.path.join(a, &.{ folder, "model.safetensors" }) catch return null;
    std.Io.Dir.cwd().access(init.io, weights, .{}) catch return null;
    return folder;
}
