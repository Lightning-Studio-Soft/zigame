//! `zigame-server`'s dispatch: which commands it runs, which it refuses, and
//! its help (`server_commands.zig`). The commands it runs are the full
//! `zigame`'s own and are tested there.
const std = @import("std");
const args = @import("args.zig");
const server_commands = @import("server_commands.zig");

const testing = std.testing;
const Decision = server_commands.Decision;

fn decided(words: []const []const u8) !Decision {
    return server_commands.decide(try args.parse(words));
}

test "server build: it runs serve, net simulate, headless host and join, check and version" {
    try testing.expectEqual(Decision.net, try decided(&.{ "serve", "game", "--port", "0" }));
    try testing.expectEqual(Decision.net, try decided(&.{ "net", "serve", "game" }));
    try testing.expectEqual(Decision.net, try decided(&.{ "net", "simulate", "game", "--model", "state_sync" }));
    try testing.expectEqual(Decision.net, try decided(&.{ "net", "join", "game", "127.0.0.1:4242", "--headless", "--bot" }));
    try testing.expectEqual(Decision.net, try decided(&.{ "net", "host", "game", "--headless" }));
    try testing.expectEqual(Decision.net, try decided(&.{ "net", "told", "game" }));
    try testing.expectEqual(Decision.check, try decided(&.{ "check", "game" }));
    try testing.expectEqual(Decision.version, try decided(&.{"--version"}));
    try testing.expectEqual(Decision.version, try decided(&.{"version"}));
    try testing.expectEqual(Decision.usage, try decided(&.{"--help"}));
    try testing.expectEqual(Decision.usage, try decided(&.{}));
}

test "server build: a host or join with a window, and every other command, is refused" {
    try testing.expectEqual(Decision.needs_window, try decided(&.{ "net", "join", "game", "127.0.0.1:4242" }));
    try testing.expectEqual(Decision.needs_window, try decided(&.{ "net", "host", "game" }));
    try testing.expectEqual(Decision.refused, try decided(&.{ "editor", "game" }));
    try testing.expectEqual(Decision.refused, try decided(&.{ "run", "game", "--headless" }));
    try testing.expectEqual(Decision.refused, try decided(&.{ "screenshot", "game" }));
    try testing.expectEqual(Decision.refused, try decided(&.{ "build", "game" }));
    try testing.expectEqual(Decision.refused, try decided(&.{ "mcp", "game" }));
}

test "server build: a check whose play tests want pictures says that there are none" {
    var buffer: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try testing.expectEqual(null, @import("test_commands.zig").sayNoPictures(&writer));
    try testing.expect(std.mem.startsWith(u8, writer.buffered(), "note: this program has no graphics"));
}

test "server build: its help is zigame's own lines for its commands, and none other" {
    var buffer: [16 * 1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try server_commands.usage(&writer);
    const text = writer.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "  zigame-server serve <dir> [--port N]") != null);
    try testing.expect(std.mem.indexOf(u8, text, "  zigame-server net join <dir>") != null);
    try testing.expect(std.mem.indexOf(u8, text, "  zigame-server net simulate <dir>") != null);
    try testing.expect(std.mem.indexOf(u8, text, "  zigame-server check <dir>") != null);
    try testing.expect(std.mem.indexOf(u8, text, "zigame-server --version") != null);
    // Each line's words are the full zigame's.
    try testing.expect(std.mem.indexOf(u8, text, "Run a dedicated server for this project") != null);
    try testing.expect(std.mem.indexOf(u8, text, "zigame run") == null);
    try testing.expect(std.mem.indexOf(u8, text, "zigame editor") == null);
    try testing.expect(std.mem.indexOf(u8, text, "zigame [editor]") == null);
}
