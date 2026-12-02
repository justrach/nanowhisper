//! The app's side of a meeting: the button that starts and stops one, the
//! two streams it hears (meeting_audio_mac.zig), and the session that cuts
//! them up, has them transcribed and writes the turns (meeting.zig). Free
//! functions over `Live` (app.zig), as app_model.zig is.
//!
//! While a meeting is recorded, and only then, a timer drains both streams
//! four times a second. The engine's answers come back through the same
//! queue as dictation's and are told apart by their number (`wrote`).
//!
//! A sample meeting (meeting_sample.zig) is the same meeting with its two
//! streams played from tracks the Mac's voices spoke, not heard: for
//! seeing the page at work with no call to hand.
//!
//! With its switch on and its model here, the other side's pieces go by
//! way of the teller (meeting_voices.zig), which says whose voice each is.
const std = @import("std");
const log = @import("log.zig");
const nanoui = @import("nanoui");
const capture = @import("meeting_audio_mac.zig");
const audio = @import("audio_mac.zig");
const sample_call = @import("meeting_sample.zig");
const meeting = @import("meeting.zig");
const voices = @import("meeting_voices.zig");
const models = @import("models.zig");
const engine_mod = @import("engine.zig");
const mcp = @import("mcp.zig");
const Live = @import("app.zig").Live;

const tick_ms = 250;
/// A sample is played in shorter steps, so its wave moves as a voice's does.
const sample_tick_ms = 80;

pub const Meetings = struct {
    store: meeting.Store = undefined,
    /// The meeting being recorded, or stopped and still being written.
    session: ?meeting.Session = null,
    /// Tells the other side's voices apart, on a thread of its own.
    teller: voices.Teller = undefined,
    mic: capture.Microphone = .{},
    system: capture.SystemAudio = .{},
    /// When the recording began, on the clock that only goes forward.
    started_ms: i64 = 0,
    /// A timer is set to drain the streams again.
    ticking: bool = false,
    heard: std.ArrayList(f32) = .empty,
    // A sample call: the thread speaking it, what that made (until the
    // main thread takes it), and the tracks being played with how far.
    speaking: ?std.Thread = null,
    spoken: ?sample_call.Tracks = null,
    sample: ?sample_call.Tracks = null,
    sample_at: usize = 0,
    /// Where the spoken call is kept, so it is spoken once.
    sample_kept: []const u8 = "",
};

/// At launch: where meetings are kept, and any the last run was ended in.
pub fn init(l: *Live, data_dir: []const u8) !void {
    const m = &l.meetings;
    m.store = try meeting.Store.init(l.gpa, l.io, data_dir);
    m.sample_kept = try std.fs.path.join(l.gpa, &.{ data_dir, "sample-call.pcm" });
    m.mic.gpa = l.gpa;
    m.system.gpa = l.gpa;
    m.teller = .{ .gpa = l.gpa, .io = l.io, .notify = .{ .ctx = l, .func = tellerWoke } };
    try m.teller.start();
    m.store.recover();
    l.state.meetings.store = &m.store;
    l.state.meetings.levels = .{ &m.mic.level, &m.system.level };
    l.state.meetings.system_available = capture.SystemAudio.supported();
}

/// Before the engine stops. A meeting still on is left as far as it got:
/// the next launch marks it cut short.
pub fn deinit(l: *Live) void {
    const m = &l.meetings;
    if (m.speaking) |t| t.join();
    if (m.spoken) |*t| t.deinit();
    if (m.sample) |*t| t.deinit();
    m.mic.deinit();
    m.system.deinit();
    m.teller.stop();
    if (m.session) |*s| {
        if (!s.ended) s.end(seconds(l), elapsed(l));
        s.deinit();
    }
    m.session = null;
    m.heard.deinit(l.gpa);
    l.gpa.free(m.sample_kept);
    m.store.deinit();
}

/// The page's button: starts a meeting, or stops the one being recorded.
pub fn toggle(l: *Live) void {
    if (l.meetings.session) |*s| {
        if (!s.ended) stop(l);
    } else start(l);
    report(l, true);
}

/// An answer from the engine. True when it was a meeting's piece, which
/// is then not a dictation's.
pub fn wrote(l: *Live, r: engine_mod.Result) bool {
    if (r.id & meeting.Session.id_bit == 0) return false;
    if (l.meetings.session) |*s| {
        s.replacements = l.settings.replacements;
        _ = s.wrote(r);
        settle(l);
        report(l, true);
    }
    return true;
}

/// The voice model follows its switch, as the clean-up model does: loaded
/// while meetings and the switch are on and the model is here.
pub fn telling(l: *Live) void {
    const m = &l.meetings;
    if (l.app.flags.hidden) return;
    const id = models.catalog[models.voices].id;
    const want = l.settings.meetings and l.settings.speakers and l.library.installed(id);
    const status = m.teller.status.load(.acquire);
    if (want and (status == .empty or status == .failed)) {
        const path = l.library.path(l.gpa, id) catch return;
        defer l.gpa.free(path);
        m.teller.load(path);
    } else if (!want) m.teller.unload();
}

/// A meeting that begins: no voice is known yet.
fn listenForVoices(l: *Live) void {
    const m = &l.meetings;
    if (!l.settings.speakers or !m.teller.ready()) return;
    m.teller.forget();
    m.session.?.teller = &m.teller;
}

/// From the teller's thread: hop to the main one.
fn tellerWoke(ctx: *anyopaque) void {
    _ = nanoui.App.onMain(ctx, toldC);
}

fn toldC(ctx: ?*anyopaque) callconv(.c) void {
    const l: *Live = @ptrCast(@alignCast(ctx.?));
    const m = &l.meetings;
    while (m.teller.take()) |a| {
        defer a.deinit(l.gpa);
        if (m.session) |*s| _ = s.told(a);
    }
    settle(l);
}

/// The page's other button: a sample call, spoken by the Mac's voices and
/// played into a meeting as if heard. Speaking it takes a moment, on a
/// thread of its own; `spokenC` begins the meeting.
pub fn playSample(l: *Live) void {
    const m = &l.meetings;
    if (l.app.flags.hidden or !l.settings.meetings) return;
    if (m.session != null or m.speaking != null) return;
    if (!l.state.hasModel()) {
        l.state.page = .models;
        return warn(l, "Choose a model first", "Meetings are written with the same model as dictation.");
    }
    m.speaking = std.Thread.spawn(.{}, speakT, .{l}) catch
        return warn(l, "Couldn't make the sample call", "No thread could be started for it.");
    l.state.meetings.preparing = true;
    l.redraw();
}

/// `nanowhisper --sample-meeting`: the window opens on the Meetings page
/// with the sample call playing. Meetings are on for this run only; what
/// Settings remembers is not changed.
pub fn demo(l: *Live) void {
    l.settings.meetings = true;
    l.state.page = .meetings;
    playSample(l);
}

fn speakT(l: *Live) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buf);
    l.meetings.spoken = if (nanoui.path(fixed.allocator(), .temp, "nanowhisper")) |dir|
        sample_call.tracks(l.gpa, l.io, dir, l.meetings.sample_kept) catch null
    else |_|
        null;
    _ = nanoui.App.onMain(l, spokenC);
}

fn spokenC(ctx: ?*anyopaque) callconv(.c) void {
    const l: *Live = @ptrCast(@alignCast(ctx.?));
    const m = &l.meetings;
    if (m.speaking) |t| t.join();
    m.speaking = null;
    l.state.meetings.preparing = false;
    defer report(l, true);
    var tracks = m.spoken orelse
        return warn(l, "Couldn't make the sample call", "The Mac's voices (its say command) could not be used.");
    m.spoken = null;
    // A real meeting was started meanwhile: it has the page.
    if (m.session != null) return tracks.deinit();
    m.session = meeting.Session.begin(l.gpa, &m.store, &l.engine, seconds(l), "Sample meeting") catch {
        tracks.deinit();
        return warn(l, "Couldn't start the meeting", "Its folder could not be made.");
    };
    listenForVoices(l);
    m.sample = tracks;
    m.sample_at = 0;
    m.mic.heard.store(false, .release);
    m.system.heard.store(false, .release);
    m.started_ms = std.Io.Clock.awake.now(l.io).toMilliseconds();
    l.state.meetings.elapsed_ms = 0;
    l.state.meetings.show(m.session.?.manifest.id);
    if (!m.ticking) nanoui.App.after(sample_tick_ms, l, tickC);
    m.ticking = true;
}

/// The sample's next stretch, up to `at`, to the session as both sides
/// heard; false once it has all been played.
fn play(l: *Live, at: u64) bool {
    const m = &l.meetings;
    const s = &(m.session orelse return false);
    const t = &(m.sample orelse return false);
    const upto = @min(t.len(), at * sample_call.sample_rate / 1000);
    const you = t.sides[0][m.sample_at..upto];
    const them = t.sides[1][m.sample_at..upto];
    m.sample_at = upto;
    inline for (.{ &m.mic, &m.system }, .{ you, them }) |stream, said| {
        const loud = audio.loudness(said);
        if (loud > 0) stream.heard.store(true, .release);
        stream.level.store(loud, .release);
    }
    s.feed(.you, you, at);
    s.feed(.them, them, at);
    return upto < t.len();
}

fn start(l: *Live) void {
    const m = &l.meetings;
    // A headless run (a snapshot, a script) never listens.
    if (l.app.flags.hidden or !l.settings.meetings) return;
    if (!l.state.hasModel()) {
        l.state.page = .models;
        return warn(l, "Choose a model first", "Meetings are written with the same model as dictation.");
    }
    var buf: [64]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buf);
    const title = std.fmt.allocPrint(fixed.allocator(), "Meeting {s}", .{mcp.when(fixed.allocator(), seconds(l))}) catch "Meeting";
    m.session = meeting.Session.begin(l.gpa, &m.store, &l.engine, seconds(l), title) catch
        return warn(l, "Couldn't start the meeting", "Its folder could not be made.");

    const mic = if (m.mic.start()) |_| true else |_| false;
    var unsupported = false;
    const system = if (m.system.start()) |_| true else |err| blk: {
        unsupported = err == error.Unsupported;
        break :blk false;
    };
    if (!mic and !system) {
        const s = &m.session.?;
        m.store.remove(s.manifest.id);
        s.deinit();
        m.session = null;
        return warn(l, "Couldn't record", "Neither the microphone nor the Mac's sound could be opened.");
    }
    l.refreshPermissions();
    listenForVoices(l);
    log.line("meeting {s} started: microphone {}, the Mac's sound {} (taps on this macOS {}), voices told apart {}", .{ m.session.?.manifest.id, mic, system, !unsupported, m.session.?.teller != null });
    if (!system)
        warn(l, "Only your side is recorded", if (unsupported) "Recording what the Mac plays needs macOS 14.2 or later." else "What the Mac plays could not be recorded. Allow nanowhisper under Screen & System Audio Recording in System Settings.")
    else if (!mic or l.state.microphone == .denied)
        warn(l, "Only the other side is recorded", "The microphone is not available to nanowhisper.");

    m.started_ms = std.Io.Clock.awake.now(l.io).toMilliseconds();
    l.state.meetings.elapsed_ms = 0;
    l.state.meetings.show(m.session.?.manifest.id);
    if (!m.ticking) nanoui.App.after(tick_ms, l, tickC);
    m.ticking = true;
}

fn stop(l: *Live) void {
    const m = &l.meetings;
    const s = &(m.session orelse return);
    const at = elapsed(l);
    log.line("meeting {s} stopped after {d} ms: microphone heard {}, the Mac's sound heard {}", .{ s.manifest.id, at, m.mic.heard.load(.acquire), m.system.heard.load(.acquire) });
    m.mic.stop();
    m.system.stop();
    // What the streams still held, then what each was in the middle of.
    pump(l, at);
    if (m.sample) |*t| t.deinit();
    m.sample = null;
    s.end(seconds(l), at);
    settle(l);
}

/// Once the meeting is over and its last piece written, it is let go.
fn settle(l: *Live) void {
    const m = &l.meetings;
    const s = &(m.session orelse return);
    if (!s.finished()) return;
    l.state.toaster.push(.{ .status = .success, .title = "Meeting saved", .message = if (s.turns == 0) "Nothing was said in it." else "Its transcript is on the Meetings page.", .duration = 3 });
    s.deinit();
    m.session = null;
}

fn tickC(ctx: ?*anyopaque) callconv(.c) void {
    const l: *Live = @ptrCast(@alignCast(ctx.?));
    const m = &l.meetings;
    const recording = if (m.session) |*s| !s.ended else false;
    if (!recording) {
        m.ticking = false;
        return;
    }
    const p = &l.state.meetings;
    const at = elapsed(l);
    if (m.sample != null) {
        // Played to its end, a sample stops itself.
        if (!play(l, at)) {
            m.ticking = false;
            stop(l);
            return report(l, true);
        }
    } else pump(l, at);
    // The page shows whole seconds, and whether each side has sounded yet.
    const moved = at / 1000 != p.elapsed_ms / 1000 or p.mic_heard != m.mic.heard.load(.acquire) or p.system_heard != m.system.heard.load(.acquire);
    p.elapsed_ms = at;
    if (moved) report(l, false);
    nanoui.App.after(if (m.sample != null) sample_tick_ms else tick_ms, l, tickC);
}

/// What each stream heard since the last time, to the session.
fn pump(l: *Live, at: u64) void {
    const m = &l.meetings;
    const s = &(m.session orelse return);
    m.heard.clearRetainingCapacity();
    m.mic.drain(&m.heard) catch {};
    // A stream that has stalled is not left reading as loud as it last was.
    if (m.heard.items.len == 0) m.mic.level.store(0, .release);
    s.feed(.you, m.heard.items, at);
    m.heard.clearRetainingCapacity();
    m.system.drain(&m.heard) catch {};
    if (m.heard.items.len == 0) m.system.level.store(0, .release);
    s.feed(.them, m.heard.items, at);
}

/// The page's copy of what is going on; `changed` when the folder did too.
fn report(l: *Live, changed: bool) void {
    const m = &l.meetings;
    const p = &l.state.meetings;
    p.recording = false;
    p.finishing = false;
    if (m.session) |*s| {
        p.recording = !s.ended;
        p.finishing = s.ended;
        p.live = .of(s.manifest.id);
    }
    p.sample = m.sample != null;
    p.mic_on = p.sample or m.mic.isRunning();
    p.mic_heard = m.mic.heard.load(.acquire);
    p.system_on = p.sample or m.system.isRunning();
    p.system_heard = m.system.heard.load(.acquire);
    if (changed) p.revision += 1;
    l.redraw();
}

fn warn(l: *Live, title: []const u8, message: []const u8) void {
    l.state.toaster.push(.{ .status = .warning, .title = title, .message = message, .duration = 7 });
}

fn seconds(l: *Live) i64 {
    return std.Io.Clock.real.now(l.io).toSeconds();
}

fn elapsed(l: *Live) u64 {
    return @intCast(@max(0, std.Io.Clock.awake.now(l.io).toMilliseconds() - l.meetings.started_ms));
}
