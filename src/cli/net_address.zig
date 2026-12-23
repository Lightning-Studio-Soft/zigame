//! **The address of a match, as a person types it**: `zigame net join` wants the
//! host's with its port, and `zigame net host` says what the others type.
const std = @import("std");

/// Whether `address` names the port too: `192.168.0.20:4242`, `[::1]:4242`. A
/// `ws://` address may leave it to the web's own.
pub fn namesPort(address: []const u8) bool {
    if (std.mem.indexOf(u8, address, "://") != null) return true;
    const colon = std.mem.lastIndexOfScalar(u8, address, ':') orelse return false;
    // An IPv6 address has colons of its own: with a port it stands in brackets.
    const host = address[0..colon];
    if (std.mem.indexOfScalar(u8, host, ':') != null and !std.mem.endsWith(u8, host, "]")) return false;
    const port = std.fmt.parseInt(u16, address[colon + 1 ..], 10) catch return false;
    return port != 0;
}

/// **What the others type**, under the line that says where a match listens. A host's
/// socket is open to every network of its machine and names itself 127.0.0.1, which
/// on any other machine is that machine. `ws_address` is where browser pages come in,
/// without its `ws://`; empty for none.
pub fn writeHowOthersJoin(out: *std.Io.Writer, address: []const u8, ws_address: []const u8) std.Io.Writer.Error!void {
    try out.print("others join with: zigame net join <dir> <this machine's address>:{s}", .{portOf(address)});
    if (ws_address.len != 0) try out.print(", or from a page ?join=ws://<this machine's address>:{s}", .{portOf(ws_address)});
    try out.print("\n  (at home that is its address in your network; over the internet it is your router's, which has to pass UDP port {s} on to this machine)\n", .{portOf(address)});
}

fn portOf(address: []const u8) []const u8 {
    return address[(std.mem.lastIndexOfScalar(u8, address, ':') orelse return "") + 1 ..];
}

test "net address: a host's address needs its port, whatever way it is written" {
    for ([_][]const u8{ "192.168.0.20:4242", "localhost:4242", "game.example.com:5000", "[::1]:4242", "ws://127.0.0.1:4243", "ws://127.0.0.1/match" }) |address| {
        errdefer std.debug.print("{s}\n", .{address});
        try std.testing.expect(namesPort(address));
    }
    for ([_][]const u8{ "192.168.0.20", "localhost", "game.example.com", "192.168.0.20:", "192.168.0.20:0", "192.168.0.20:web", "::1", "[::1]", "" }) |address| {
        errdefer std.debug.print("{s}\n", .{address});
        try std.testing.expect(!namesPort(address));
    }
}

test "net address: a host says what the others type, with its port and never 127.0.0.1" {
    var buffer: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try writeHowOthersJoin(&out, "127.0.0.1:4242", "");
    try std.testing.expectEqualStrings(
        \\others join with: zigame net join <dir> <this machine's address>:4242
        \\  (at home that is its address in your network; over the internet it is your router's, which has to pass UDP port 4242 on to this machine)
        \\
    , out.buffered());

    var both: std.Io.Writer = .fixed(&buffer);
    try writeHowOthersJoin(&both, "127.0.0.1:50123", "127.0.0.1:50124");
    try std.testing.expect(std.mem.startsWith(u8, both.buffered(), "others join with: zigame net join <dir> <this machine's address>:50123, or from a page ?join=ws://<this machine's address>:50124\n"));
    try std.testing.expect(std.mem.indexOf(u8, both.buffered(), "127.0.0.1") == null);
}
