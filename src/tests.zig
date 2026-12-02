//! Everything nanowhisper tests: its logic as plain functions, and its
//! window through ui.Tester (tests_view.zig), offscreen.
test {
    _ = @import("dictation.zig");
    _ = @import("text.zig");
    _ = @import("hotkey_mac.zig");
    _ = @import("audio_mac.zig");
    _ = @import("shortcut.zig");
    _ = @import("settings.zig");
    _ = @import("history.zig");
    _ = @import("engine.zig");
    _ = @import("models.zig");
    _ = @import("windows_mac.zig");
    _ = @import("tap_mac.zig");
    _ = @import("mcp.zig");
    _ = @import("mcp_meetings.zig");
    _ = @import("hud.zig");
    _ = @import("resample.zig");
    _ = @import("meeting_store.zig");
    _ = @import("meeting.zig");
    _ = @import("tests_meeting.zig");
    _ = @import("meeting_cut.zig");
    _ = @import("meeting_echo.zig");
    _ = @import("meeting_words.zig");
    _ = @import("meeting_voices.zig");
    _ = @import("cleanup.zig");
    _ = @import("meeting_audio_mac.zig");
    _ = @import("view_meeting_card.zig");
    _ = @import("meeting_sample.zig");
    _ = @import("tests_view.zig");
    _ = @import("tests_live.zig");
}
