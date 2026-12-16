//! The console a double-clicked `zigame.exe` lets go of (`console_release.zig`):
//! the decision table,
//! from the same parser the command line goes through. Core tier; nothing
//! here calls `FreeConsole` (the test runner's console is not the test's).
const std = @import("std");
const args = @import("args.zig");
const console_release = @import("console_release.zig");

const expect = std.testing.expect;

fn release(words: []const []const u8, process_count: u32) !bool {
    return console_release.shouldReleaseConsole(try args.parse(words), process_count);
}

test "a double-clicked zigame lets go of the console that exists only for it" {
    // `zigame` alone: the welcome sheet, the editor on a project folder, or a
    // packaged game — Explorer made the console for this process alone.
    try expect(try release(&.{}, 1));
    // A desktop shortcut to the editor on a project.
    try expect(try release(&.{ "editor", "C:\\Games\\moon" }, 1));
    try expect(try release(&.{ "editor", "--demo" }, 1));
    // A windowed timed run of a launcher (a shortcut with --seconds): a window.
    try expect(try release(&.{ "--seconds", "5" }, 1));
}

test "started from a terminal, the console is the shell's and stays" {
    // The shell shares the console (2 or more processes): the CLI and the
    // editor both keep printing where the person typed.
    for ([_]u32{ 2, 3, 12 }) |count| {
        try expect(!try release(&.{}, count));
        try expect(!try release(&.{ "editor", "moon" }, count));
        try expect(!try release(&.{ "check", "moon" }, count));
    }
}

test "no console at all is nothing to let go of" {
    // A GUI launcher (the packaged game after pe_subsystem) or a service: 0.
    try expect(!try release(&.{}, 0));
    try expect(!try release(&.{ "editor", "moon" }, 0));
}

test "a command that prints its answer keeps its console, even one of its own" {
    // A shortcut to `zigame check` (or anything else that answers in text)
    // must stay readable, so only a GUI mode ever lets go.
    for ([_][]const []const u8{
        &.{ "check", "moon" },
        &.{ "build", "moon" },
        &.{ "run", "moon" },
        &.{ "mcp", "moon" },
        &.{"--help"},
        &.{"--version"},
    }) |words| {
        try expect(!try release(words, 1));
    }
}

test "a headless start prints, so it keeps its console" {
    // `My Game.exe --headless --seconds 2` is how a packaged game is tested:
    // its output is the point, wherever it was started from.
    try expect(!try release(&.{"--headless"}, 1));
    try expect(!try release(&.{ "--headless", "--seconds", "2" }, 1));
    try expect(!console_release.entersGuiMode(try args.parse(&.{ "--headless", "--seconds", "2" })));
    try expect(console_release.entersGuiMode(try args.parse(&.{})));
}
