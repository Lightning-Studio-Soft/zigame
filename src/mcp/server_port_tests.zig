//! **One editor per port**.
//!
//! Run 4 of the dogfood game (docs/GAME_QUALITY.md): the run-3 editor still
//! held 127.0.0.1:4141 when the run-4 editor opened, and the second bind
//! SUCCEEDED — the pinned std binds a listener on Windows through AFD with the
//! "reuse" share mode, so no `AddressInUse` came back and the "port busy, pick
//! a free one" fallback never ran. Both editors listened on 4141, the run-4
//! agent's CLI reached the run-3 editor, and its first import was committed
//! into the other project. A port someone already listens on is busy.
const std = @import("std");
const server_mod = @import("server.zig");
const stub_ops = @import("stub_ops.zig");

const testing = std.testing;
const io = testing.io;
const Server = server_mod.Server;

test "a port another server already listens on is busy: the second start says AddressInUse" {
    const stub = try stub_ops.StubOps.create(testing.allocator, io);
    defer stub.destroy();
    const first = try Server.start(testing.allocator, .{ .port = 0, .io = io }, stub.ops());
    defer first.stop();

    const taken = first.port();
    if (Server.start(testing.allocator, .{ .port = taken, .io = io }, stub.ops())) |second| {
        second.stop();
        std.debug.print("a second server bound port {d}, which the first still listens on\n", .{taken});
        return error.PortShared;
    } else |err| {
        try testing.expectEqual(error.AddressInUse, err);
    }
}

test "a server a test starts on every interface is refused, and told why" {
    const listen_address = @import("../util/listen_address.zig");
    const log = @import("../util/log.zig");
    listen_address.test_expects_refusal = true;
    defer listen_address.test_expects_refusal = false;
    const stub = try stub_ops.StubOps.create(testing.allocator, io);
    defer stub.destroy();
    for ([_][]const u8{ "0.0.0.0", "::" }) |every_interface| {
        errdefer std.debug.print("asked for {s}\n", .{every_interface});
        if (Server.start(testing.allocator, .{ .host = every_interface, .port = 0, .io = io }, stub.ops())) |server| {
            server.stop();
            return error.ListensToTheNetwork;
        } else |err| try testing.expectEqual(error.InvalidHost, err);
        var words: [512]u8 = undefined;
        try testing.expect(std.mem.startsWith(u8, log.last.take(&words), "a test may listen on the loopback only"));
    }
}

test "the port a stopped server let go of can be taken again" {
    const stub = try stub_ops.StubOps.create(testing.allocator, io);
    defer stub.destroy();
    const first = try Server.start(testing.allocator, .{ .port = 0, .io = io }, stub.ops());
    const freed = first.port();
    first.stop();
    const again = try Server.start(testing.allocator, .{ .port = freed, .io = io }, stub.ops());
    defer again.stop();
    try testing.expectEqual(freed, again.port());
}

test "the listener table is read by port in network order, on the bound address or on every address" {
    const port_owner = @import("port_owner.zig");
    // MIB_TCPTABLE: a count, then rows of state, address, port, remote, remote port.
    var table: [4 + 3 * 20]u8 = @splat(0);
    std.mem.writeInt(u32, table[0..4], 3, .little);
    const rows = [_]struct { address: [4]u8, port: u16 }{
        .{ .address = .{ 127, 0, 0, 1 }, .port = 4141 },
        .{ .address = .{ 0, 0, 0, 0 }, .port = 4242 },
        .{ .address = .{ 192, 168, 1, 7 }, .port = 4343 },
    };
    for (rows, 0..) |row, index| {
        const start = 4 + index * 20;
        std.mem.writeInt(u32, table[start..][0..4], 2, .little); // MIB_TCP_STATE_LISTEN
        @memcpy(table[start + 4 ..][0..4], &row.address);
        std.mem.writeInt(u32, table[start + 8 ..][0..4], std.mem.nativeToBig(u16, row.port), .little);
    }
    const loopback: [4]u8 = .{ 127, 0, 0, 1 };
    try testing.expect(port_owner.rowsName(&table, loopback, 4141));
    try testing.expect(port_owner.rowsName(&table, loopback, 4242)); // 0.0.0.0 takes every address
    try testing.expect(!port_owner.rowsName(&table, loopback, 4343)); // another interface
    try testing.expect(!port_owner.rowsName(&table, loopback, 4444));
    try testing.expect(!port_owner.rowsName(table[0..10], loopback, 4141)); // a cut table names nothing past its end
}
