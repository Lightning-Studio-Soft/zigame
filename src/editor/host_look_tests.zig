//! `host_look`: the words and the window's edge on each system, on any machine.
const std = @import("std");
const host_look = @import("host_look.zig");
const shortcuts = @import("shortcuts.zig");

const expectEqualStrings = std.testing.expectEqualStrings;

test "a test draws for one system on every machine, so one picture stands for all of them" {
    try std.testing.expectEqual(host_look.System.linux, host_look.system);
    try std.testing.expect(!host_look.framedByOs());
}

test "each system's words: Cmd on a Mac, Ctrl elsewhere, a drive letter on Windows" {
    defer host_look.system = host_look.pictured;
    const template = "Hold {primary}, or {primary}+Z.";
    host_look.system = .macos;
    try expectEqualStrings("Hold Cmd, or Cmd+Z.", host_look.text(template));
    try expectEqualStrings("Cmd", host_look.primary());
    try expectEqualStrings("~/games/MyGame", host_look.examplePath());
    try std.testing.expect(host_look.framedByOs());
    host_look.system = .windows;
    try expectEqualStrings("Hold Ctrl, or Ctrl+Z.", host_look.text(template));
    try expectEqualStrings("C:\\games\\MyGame", host_look.examplePath());
    host_look.system = .linux;
    try expectEqualStrings("Hold Ctrl, or Ctrl+Z.", host_look.text(template));
    try expectEqualStrings("~/games/MyGame", host_look.examplePath());
}

test "the look the editor really has names the key its chords take" {
    defer host_look.system = host_look.pictured;
    host_look.system = host_look.native;
    try expectEqualStrings(shortcuts.primary_name, host_look.primary());
}
