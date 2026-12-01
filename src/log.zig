//! A line per event of the app's life in ~/Library/Logs/nanowhisper.log:
//! launch, keys, takes, pastes, the quit. What was said is never written,
//! only that something was and how much. When a launch goes wrong on a
//! machine that is not the developer's, the last lines say where.
const std = @import("std");

extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern "c" fn fwrite(ptr: [*]const u8, size: usize, count: usize, file: *anyopaque) usize;
extern "c" fn fflush(file: *anyopaque) c_int;
extern "c" fn time(out: ?*std.c.time_t) std.c.time_t;
extern "c" fn atexit(func: *const fn () callconv(.c) void) c_int;

const Tm = extern struct { sec: c_int, min: c_int, hour: c_int, mday: c_int, mon: c_int, year: c_int, wday: c_int, yday: c_int, isdst: c_int, gmtoff: c_long, zone: ?[*:0]const u8 };
extern "c" fn localtime_r(t: *const std.c.time_t, out: *Tm) ?*Tm;

var file: ?*anyopaque = null;

/// Opens the log (appending) and notes the process's end, however it
/// ends by itself: a process that is killed leaves no last line.
pub fn open() void {
    const home = std.c.getenv("HOME") orelse return;
    var buf: [512]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buf, "{s}/Library/Logs/nanowhisper.log", .{std.mem.span(home)}, 0) catch return;
    file = fopen(path, "a");
    _ = atexit(atExit);
}

fn atExit() callconv(.c) void {
    line("process exiting", .{});
}

pub fn line(comptime fmt: []const u8, args: anytype) void {
    const f = file orelse return;
    var buf: [512]u8 = undefined;
    var tm: Tm = undefined;
    const now = time(null);
    _ = localtime_r(&now, &tm);
    const stamp = std.fmt.bufPrint(&buf, "{d:0>2}:{d:0>2}:{d:0>2} ", .{ @as(u32, @intCast(tm.hour)), @as(u32, @intCast(tm.min)), @as(u32, @intCast(tm.sec)) }) catch return;
    const text = std.fmt.bufPrint(buf[stamp.len..], fmt ++ "\n", args) catch return;
    _ = fwrite(&buf, 1, stamp.len + text.len, f);
    _ = fflush(f);
}
