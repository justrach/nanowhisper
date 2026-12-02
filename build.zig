//! nanowhisper: local voice dictation for the Mac, drawn by nanoui. Hold a
//! key, speak, and the words are pasted where the cursor is.
//!
//!   zig build run            build and open it
//!   zig build app            zig-out/Nanowhisper.app, for /Applications
//!   zig build test           its logic and its views, offscreen
//!
//! The speech model is NVIDIA Parakeet, run by nanoattention's Metal
//! kernels, which are compiled into the program (build.zig.zon).
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const version = b.option([]const u8, "version", "nanowhisper's version, as the app shows it") orelse "0.1.0";
    const filters = b.option([]const []const u8, "test-filter", "Run only the tests whose names contain this") orelse &.{};

    const nanoui_dep = b.dependency("nanoui", .{ .target = target, .optimize = optimize });
    const nanoui = nanoui_dep.module("nanoui");

    const opts = b.addOptions();
    opts.addOption([]const u8, "version", version);

    // Always optimized: the engine's host code (features, decoding) is many
    // times slower in a debug build, and a debug app should still dictate fast.
    const engines = b.dependency("nanoattention", .{ .target = target, .optimize = .ReleaseFast });
    const parakeet = engines.module("parakeet");
    const nano = engines.module("nano");
    const voice = engines.module("voice");

    const exe = b.addExecutable(.{ .name = "nanowhisper", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{ .{ .name = "nanoui", .module = nanoui }, .{ .name = "parakeet", .module = parakeet }, .{ .name = "nano", .module = nano }, .{ .name = "voice", .module = voice } },
    }) });
    exe.root_module.addOptions("build_options", opts);
    // The Dock's icon for a run from this folder; the bundle has its own.
    exe.root_module.addAnonymousImport("icon", .{ .root_source_file = b.path("assets/icon-512.png") });
    link(exe.root_module);
    if (optimize != .debug) exe.root_module.strip = true;
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run nanowhisper (opens its window)").dependOn(&run.step);

    // zig-out/Nanowhisper.app: the program with the Info.plist that lets
    // macOS ask for the microphone in its name.
    const app = b.addInstallDirectory(.{ .source_dir = bundle(b, exe, version), .install_dir = .prefix, .install_subdir = "Nanowhisper.app" });
    // Signed where it is installed: with a Developer ID when this Mac has one
    // (or -Dsign=IDENTITY), so its permissions outlast a rebuild; else ad hoc.
    const sign = b.addSystemCommand(&.{"sh"});
    sign.addFileArg(b.path("tools/sign.sh"));
    sign.addDirectoryArg(.{ .relative = .{ .base = .install_prefix, .sub_path = "Nanowhisper.app" } });
    if (b.option([]const u8, "sign", "The signing identity for `zig build app` (default: this Mac's Developer ID, else ad hoc)")) |identity| sign.addArg(identity);
    sign.step.dependOn(&app.step);
    b.step("app", "Build zig-out/Nanowhisper.app").dependOn(&sign.step);

    // Tests render the views offscreen with ui.Tester: no window opens.
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{ .{ .name = "nanoui", .module = nanoui }, .{ .name = "parakeet", .module = parakeet }, .{ .name = "nano", .module = nano }, .{ .name = "voice", .module = voice } },
        }),
        .filters = filters,
    });
    tests.root_module.addOptions("build_options", opts);
    link(tests.root_module);
    b.step("test", "Run the tests").dependOn(&b.addRunArtifact(tests).step);
}

/// What the program calls outside Zig, nanoui and nanoattention: the
/// system's hot keys, microphone, permissions and key presses.
fn link(m: *std.Build.Module) void {
    for ([_][]const u8{ "Carbon", "AudioToolbox", "CoreAudio", "AVFoundation", "ApplicationServices", "ServiceManagement" }) |name| m.linkFramework(name, .{});
}

/// nanowhisper as a Mac app: the program, and the Info.plist that lets
/// macOS ask for the microphone, and for the Mac's own sound (meetings),
/// in its name.
fn bundle(b: *std.Build, exe: *std.Build.Step.Compile, version: []const u8) std.Build.LazyPath {
    const wf = b.addWriteFiles();
    _ = wf.add("Contents/Info.plist", b.fmt(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\  <key>CFBundleExecutable</key><string>nanowhisper</string>
        \\  <key>CFBundleIdentifier</key><string>dev.nanoui.nanowhisper</string>
        \\  <key>CFBundleName</key><string>Nanowhisper</string>
        \\  <key>CFBundleDisplayName</key><string>Nanowhisper</string>
        \\  <key>CFBundlePackageType</key><string>APPL</string>
        \\  <key>CFBundleIconFile</key><string>AppIcon</string>
        \\  <key>CFBundleShortVersionString</key><string>{s}</string>
        \\  <key>CFBundleVersion</key><string>{s}</string>
        \\  <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
        \\  <key>LSMinimumSystemVersion</key><string>14.0</string>
        \\  <key>NSPrincipalClass</key><string>NSApplication</string>
        \\  <key>NSHighResolutionCapable</key><true/>
        \\  <key>NSMicrophoneUsageDescription</key><string>Nanowhisper listens while you hold the dictation key and writes what you say. The audio stays on this Mac.</string>
        \\  <key>NSAudioCaptureUsageDescription</key><string>While you record a meeting, Nanowhisper listens to what this Mac plays to write down the other side of the call. The audio stays on this Mac and is not kept.</string>
        \\</dict>
        \\</plist>
        \\
    , .{ version, version }));
    _ = wf.addCopyFile(exe.getEmittedBin(), "Contents/MacOS/nanowhisper");
    // Drawn by tools/icon.swift, packed by tools/icns.sh.
    _ = wf.addCopyFile(b.path("assets/AppIcon.icns"), "Contents/Resources/AppIcon.icns");
    return wf.getDirectory();
}
