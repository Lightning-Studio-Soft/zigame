//! **Where a socket listens.** A match is for others, so a game's sockets are
//! bound to every interface, and Windows asks the person about a program that
//! does that. A test is for nobody else, and a test program has a new path with
//! every build, so Windows would ask again and again: a test build binds the
//! loopback alone, about which no firewall asks.
//!
//! Whoever opens a listener asks `refusesInTest` first (`net/udp.zig`,
//! `net/ws.zig`, `mcp/server.zig`), so a test that would listen to the network
//! fails instead of opening the port.
const std = @import("std");
const builtin = @import("builtin");

const IpAddress = std.Io.net.IpAddress;

/// The address a match's socket takes, a host's and a joiner's alike (port 0
/// for any free one): every interface in a game, the loopback `in_test`. The
/// caller passes `builtin.is_test`, so a test can ask for a game's too.
pub fn forMatch(port: u16, in_test: bool) IpAddress {
    return .{ .ip4 = if (in_test) .loopback(port) else .unspecified(port) };
}

/// The address a program on this machine reaches a socket at that is bound to
/// `at`: the loopback on the same port where it listens on every interface
/// (what `zigame net join 127.0.0.1:<port>` joins).
pub fn onThisMachine(at: IpAddress) IpAddress {
    return switch (at) {
        .ip4 => |ip4| if (std.mem.allEqual(u8, &ip4.bytes, 0)) .{ .ip4 = .loopback(ip4.port) } else at,
        .ip6 => |ip6| if (std.mem.allEqual(u8, &ip6.bytes, 0)) .{ .ip6 = .loopback(ip6.port) } else at,
    };
}

/// Whether only this machine reaches a socket bound to `at`.
pub fn isLoopback(at: IpAddress) bool {
    return switch (at) {
        .ip4 => |ip4| ip4.bytes[0] == 127,
        .ip6 => |ip6| std.mem.eql(u8, &ip6.bytes, &std.Io.net.Ip6Address.loopback(0).bytes),
    };
}

/// **Whether this is a test build and `at` is more than the loopback**: the
/// caller then opens nothing. Said as an error, which fails the test that did
/// it even where the test skips itself because a port could not be bound.
pub fn refusesInTest(at: IpAddress) bool {
    if (!builtin.is_test or isLoopback(at)) return false;
    const format = "a test may listen on the loopback only (127.0.0.1 or ::1), not on {f}: a firewall asks the person about each new test program that listens to the network";
    if (test_expects_refusal) @import("log.zig").scoped(.net).err(format, .{at}) else std.log.scoped(.net).err(format, .{at});
    return true;
}

/// Set by a test that asks for a refusal on purpose, so that it is logged as a
/// warning instead of failing it (`log.last` keeps the words). Test-only.
pub var test_expects_refusal = false;
