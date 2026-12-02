//! What the dictation key does, apart from any microphone or model: a
//! small machine fed key presses and told what to do next. Held, the key
//! records until it comes up. Tapped twice quickly, the take locks and
//! runs hands-free until the next press; a held take can be locked part
//! way through too (`lock`). In Tap mode every press locks.
const std = @import("std");

pub const Mode = enum {
    /// Records while the key is down; a quick tap then a press locks the
    /// take until the next press.
    hold_or_double,
    /// Records while the key is down, and only then.
    hold,
    /// A press starts, the next one stops.
    tap,

    pub const labels = [_][]const u8{ "Hold or double-tap", "Hold", "Tap" };

    pub fn about(m: Mode) []const u8 {
        return switch (m) {
            .hold_or_double => "Hold to talk, or double-tap to talk hands-free.",
            .hold => "Hold to talk, let go to paste.",
            .tap => "Tap to talk hands-free, tap again to paste.",
        };
    }
};

pub const Phase = enum { idle, recording, transcribing };

/// What the app does about a key or a result.
pub const Action = enum {
    none,
    /// Open the microphone.
    start,
    /// Close it and transcribe what was heard.
    finish,
    /// Close it and throw away what was heard.
    discard,
};

/// A take shorter than this is a slip of the finger, not speech.
pub const min_take_ms = 300;
/// A press this soon after a tap's release makes the pair a double tap.
pub const double_tap_ms = 300;
/// Held this long, a take is offered hands-free: a long thought is tiring to hold a key through.
pub const offer_ms = 10_000;

pub const Machine = struct {
    mode: Mode = .hold_or_double,
    phase: Phase = .idle,
    /// When the take began.
    began_ms: i64 = 0,
    /// The take runs hands-free: the key is up and the next press ends it.
    locked: bool = false,
    /// This take's press came right after a tap: its release locks it.
    second_tap: bool = false,
    /// When a tap too short to be a take was let go.
    tapped_ms: ?i64 = null,

    /// The dictation key went down or came up at `now_ms`.
    pub fn key(m: *Machine, down: bool, now_ms: i64) Action {
        switch (m.phase) {
            .idle => {
                if (!down) return .none;
                m.second_tap = m.mode == .hold_or_double and m.tapped_ms != null and now_ms - m.tapped_ms.? < double_tap_ms;
                m.tapped_ms = null;
                m.locked = false;
                m.phase = .recording;
                m.began_ms = now_ms;
                return .start;
            },
            .recording => {
                // Hands-free: the next press ends it; its release means nothing.
                if (m.locked) return if (down) m.end(now_ms) else .none;
                if (down) return .none;
                if (m.mode == .tap or m.second_tap) {
                    m.locked = true;
                    return .none;
                }
                return m.end(now_ms);
            },
            // One take at a time: a press while the last is being written is dropped.
            .transcribing => return .none,
        }
    }

    /// The held take goes hands-free part way through (Shift tapped with the key
    /// still down): the key can come up, and the next press ends it. True when
    /// it did: not in Hold mode, which never runs hands-free.
    pub fn lock(m: *Machine) bool {
        if (m.phase != .recording or m.locked or m.mode == .hold) return false;
        m.locked = true;
        return true;
    }

    /// Whether a take held since `began_ms` is worth offering hands-free.
    pub fn offers(m: *const Machine, now_ms: i64) bool {
        return m.phase == .recording and !m.locked and m.mode == .hold_or_double and now_ms - m.began_ms >= offer_ms;
    }

    /// Escape, or the menu's Cancel.
    pub fn cancel(m: *Machine) Action {
        if (m.phase != .recording) return .none;
        m.phase = .idle;
        m.tapped_ms = null;
        return .discard;
    }

    /// The take ran into the longest one kept: it ends as if the key had.
    pub fn full(m: *Machine, now_ms: i64) Action {
        if (m.phase != .recording) return .none;
        return m.end(now_ms);
    }

    /// The transcript came back (or failed): ready for the next take.
    pub fn done(m: *Machine) void {
        if (m.phase == .transcribing) m.phase = .idle;
    }

    /// The microphone could not be opened after `start`.
    pub fn failed(m: *Machine) void {
        m.phase = .idle;
    }

    fn end(m: *Machine, now_ms: i64) Action {
        if (now_ms - m.began_ms < min_take_ms) {
            m.phase = .idle;
            // A tap: the first half of a double tap, perhaps.
            m.tapped_ms = now_ms;
            return .discard;
        }
        m.phase = .transcribing;
        return .finish;
    }
};

/// Whether a take holds more than the room's hum: some 30 ms of it
/// reaches -50 dBFS. A take that never does is not sent to the model,
/// which would write something for it anyway.
pub fn heard(samples: []const f32) bool {
    const window = 480;
    const floor = 0.00316 * 0.00316; // -50 dBFS, squared
    var at: usize = 0;
    while (at + window <= samples.len) : (at += window) {
        var sum: f32 = 0;
        for (samples[at..][0..window]) |s| sum += s * s;
        if (sum / window >= floor) return true;
    }
    return false;
}

const expectEqual = std.testing.expectEqual;

test "a take of hum is not speech; one with a word in it is" {
    var take: [16000]f32 = undefined;
    for (&take, 0..) |*s, i| s.* = if (i % 2 == 0) 0.0005 else -0.0005;
    try std.testing.expect(!heard(&take));
    for (take[8000..8480], 0..) |*s, i| s.* = if (i % 2 == 0) 0.05 else -0.05;
    try std.testing.expect(heard(&take));
    try std.testing.expect(!heard(take[0..100]));
}

test "held: records from press to release" {
    var m: Machine = .{};
    try expectEqual(Action.start, m.key(true, 1000));
    try expectEqual(Phase.recording, m.phase);
    try expectEqual(Action.finish, m.key(false, 2500));
    try expectEqual(Phase.transcribing, m.phase);
    // Nothing starts until the transcript is back.
    try expectEqual(Action.none, m.key(true, 2600));
    try expectEqual(Action.none, m.key(false, 2700));
    m.done();
    try expectEqual(Action.start, m.key(true, 3000));
}

test "held: a slip of the finger is thrown away" {
    var m: Machine = .{ .mode = .hold };
    try expectEqual(Action.start, m.key(true, 1000));
    try expectEqual(Action.discard, m.key(false, 1100));
    try expectEqual(Phase.idle, m.phase);
    // In plain Hold, a second quick press is just another hold.
    try expectEqual(Action.start, m.key(true, 1200));
    try expectEqual(Action.finish, m.key(false, 2000));
}

test "a double tap locks the take until the next press" {
    var m: Machine = .{};
    try expectEqual(Action.start, m.key(true, 0));
    try expectEqual(Action.discard, m.key(false, 120));
    // The second press, soon enough: its release locks rather than ends.
    try expectEqual(Action.start, m.key(true, 300));
    try expectEqual(Action.none, m.key(false, 420));
    try std.testing.expect(m.locked);
    try expectEqual(Phase.recording, m.phase);
    // Hands-free until the key is pressed again.
    try expectEqual(Action.finish, m.key(true, 6000));
    try expectEqual(Action.none, m.key(false, 6100));
    m.done();
    // A tap long ago is not half of a double tap.
    try expectEqual(Action.start, m.key(true, 9000));
    try expectEqual(Action.discard, m.key(false, 9100));
    try expectEqual(Action.start, m.key(true, 9900));
    try expectEqual(Action.finish, m.key(false, 11000));
}

test "a held take locks part way through, and is offered that after a while" {
    var m: Machine = .{};
    try expectEqual(false, m.lock());
    try expectEqual(Action.start, m.key(true, 0));
    try expectEqual(false, m.offers(9_000));
    try expectEqual(true, m.offers(10_000));
    try expectEqual(true, m.lock());
    // Locked: nothing more to offer, the release means nothing, the next press ends it.
    try expectEqual(false, m.offers(12_000));
    try expectEqual(false, m.lock());
    try expectEqual(Action.none, m.key(false, 12_500));
    try expectEqual(Phase.recording, m.phase);
    try expectEqual(Action.finish, m.key(true, 30_000));
    m.done();
    // Hold mode never runs hands-free.
    m.mode = .hold;
    try expectEqual(Action.start, m.key(true, 40_000));
    try expectEqual(false, m.offers(60_000));
    try expectEqual(false, m.lock());
    try expectEqual(Action.finish, m.key(false, 60_500));
}

test "tapped: a press starts, the next stops, releases mean nothing" {
    var m: Machine = .{ .mode = .tap };
    try expectEqual(Action.start, m.key(true, 0));
    try expectEqual(Action.none, m.key(false, 80));
    try expectEqual(Action.finish, m.key(true, 4000));
    try expectEqual(Action.none, m.key(false, 4080));
    try expectEqual(Phase.transcribing, m.phase);
}

test "cancel only ends a take in progress" {
    var m: Machine = .{};
    try expectEqual(Action.none, m.cancel());
    _ = m.key(true, 0);
    try expectEqual(Action.discard, m.cancel());
    try expectEqual(Phase.idle, m.phase);
    // The release that follows the cancelled take starts nothing.
    try expectEqual(Action.none, m.key(false, 900));
}

test "a take that fills up ends as the key would" {
    var m: Machine = .{};
    _ = m.key(true, 0);
    try expectEqual(Action.finish, m.full(600_000));
    try expectEqual(Action.none, m.key(false, 600_100));
}
