//! A pair of services with SimNetwork's two queues and reproducible faults.
const std = @import("std");
const wire = @import("transport.zig");
const Provider = wire.Provider;
const Session = @import("../ops/ops.zig").Session;
const live = @import("live.zig");
const game = @import("test_project.zig");
const physics = @import("state_sync_test_project.zig");
const Transform = @import("../components/mod.zig").Transform;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const expectError = std.testing.expectError;

const Fake = struct {
    endpoint: Provider,
    link: wire.Transport,
    other: u16,
    handle: wire.Handle,
    buffer: [wire.max_datagram + 1]u8 = undefined,
    polls: usize = 0,
    closes: usize = 0,
    gone: bool = false,
    retire_on_poll: bool = false,
    close_on_poll: bool = false,
    reads: usize = 0,
    oversized: usize = 0,

    fn create(network: *wire.SimNetwork, index: u16) !*Fake {
        const self = try allocator.create(Fake);
        errdefer allocator.destroy(self);
        self.* = .{ .endpoint = undefined, .link = network.transport(index), .other = 1 - index, .handle = undefined };
        try self.endpoint.init(self, &callbacks);
        self.handle = try self.endpoint.accept();
        return self;
    }

    fn destroy(self: *Fake) void {
        self.endpoint.close();
        allocator.destroy(self);
    }

    fn remote(self: *const Fake) wire.Address {
        return .{ .provider = self.handle };
    }

    const callbacks = Provider.Callbacks{ .poll = poll, .send = send, .receive = receive, .close = close };

    fn poll(ctx: *anyopaque, endpoint: *Provider) bool {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.polls += 1;
        if (self.retire_on_poll) endpoint.retire(self.handle);
        if (self.close_on_poll) endpoint.close();
        return !self.gone;
    }

    fn send(ctx: *anyopaque, to: wire.Handle, bytes: []const u8) wire.SendError!void {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        std.debug.assert(to == self.handle and self.closes == 0);
        return self.link.send(.{ .hub = self.other }, bytes);
    }

    fn receive(ctx: *anyopaque) ?Provider.Incoming {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.reads += 1;
        if (self.oversized > 0) {
            self.oversized -= 1;
            return .{ .from = self.handle, .bytes = &self.buffer };
        }
        const packet = self.link.receive(&self.buffer) orelse return null;
        return .{ .from = self.handle, .bytes = packet.bytes };
    }

    fn close(ctx: *anyopaque) void {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.closes += 1;
    }
};

test "provider: bounded poll, whole datagrams, fresh handles and close" {
    const network = try wire.SimNetwork.create(allocator, 2, .{}, 1);
    defer network.destroy();
    const first = try Fake.create(network, 0);
    defer first.destroy();
    const second = try Fake.create(network, 1);
    defer second.destroy();
    const sender = first.endpoint.transport();
    const receiver = second.endpoint.transport();
    var bytes: [wire.max_datagram + 1]u8 = @splat(42);
    const old = second.remote();
    try expect(!old.eql(.{ .ip = .{ .ip4 = .loopback(1) } }));
    try expect(!old.eql(.{ .ws = .{ .ip4 = .loopback(1) } }));
    try expectError(error.NoSuchPeer, sender.send(old, "wrong endpoint"));
    try expectError(error.MessageTooLarge, sender.send(first.remote(), &bytes));
    try equal(0, network.pending());
    try sender.send(first.remote(), bytes[0..wire.max_datagram]);
    second.oversized = Provider.capacity + 1;
    receiver.poll();
    try equal(1, second.oversized);
    try expect(receiver.receive(&bytes) == null);
    receiver.poll();
    const whole = receiver.receive(&bytes) orelse return error.Missing;
    try equal(wire.max_datagram, whole.bytes.len);
    try equal(42, whole.bytes[whole.bytes.len - 1]);
    try expect(whole.from.eql(old));
    try expect(receiver.receive(&bytes) == null);

    for (0..Provider.capacity + 1) |_| try sender.send(first.remote(), "one");
    receiver.poll();
    receiver.poll();
    try equal(1, network.pending());
    try std.testing.expectEqualStrings("one", receiver.receive(&bytes).?.bytes);
    receiver.poll();
    try equal(0, network.pending());
    second.endpoint.retire(second.handle);
    second.handle = try second.endpoint.accept();
    try expect(!old.eql(second.remote()));
    try expectError(error.NoSuchPeer, receiver.send(old, "stale"));
    for (0..Provider.capacity) |_| {
        const before_close = receiver.receive(&bytes) orelse return error.Missing;
        try expect(before_close.from.eql(old));
    }
    try expect(receiver.receive(&bytes) == null);
    const fresh = second.handle;
    second.handle = old.provider;
    receiver.poll(); // The one final read after retirement has passed.
    try sender.send(first.remote(), "too late");
    receiver.poll();
    try expect(receiver.receive(&bytes) == null);
    second.handle = fresh;
    try receiver.send(second.remote(), "new");
    sender.poll();
    try std.testing.expectEqualStrings("new", sender.receive(&bytes).?.bytes);
    receiver.close();
    receiver.close();
    try expectError(error.Closed, second.endpoint.accept());
    try expectError(error.NoSuchPeer, receiver.send(second.remote(), "closed"));
    try equal(1, second.closes);
}

test "provider: a close during poll or service loss ends every callback" {
    const network = try wire.SimNetwork.create(allocator, 2, .{}, 1);
    defer network.destroy();
    for ([_]bool{ false, true }) |inside| {
        const service = try Fake.create(network, 0);
        defer service.destroy();
        service.close_on_poll = inside;
        service.gone = !inside;
        var line: [256]u8 = undefined;
        const last = @import("../util/log.zig").last;
        _ = last.take(&line);
        service.endpoint.transport().poll();
        try std.testing.expectEqualStrings(if (inside) "" else "The network provider stopped responding. Its connections are closed.", last.take(&line));
        for (0..2) |_| service.endpoint.transport().poll();
        try std.testing.expectEqualStrings("", last.take(&line));
        try equal(1, service.polls);
        try equal(1, service.closes);
        try equal(0, service.reads);
    }
}

fn playing(root: []const u8) !*Session {
    const session = try Session.open(allocator, std.testing.io, root);
    errdefer session.deinit();
    try session.loadDefaultScene();
    try session.ops().setPlayState(.playing);
    return session;
}

fn position(session: *Session) f32 {
    return session.world.getComponent(session.findEntityByName("Two").?, Transform).?.position[0];
}

fn runMatch(model: live.Model, disappear: bool) !void {
    var project: game.Created = if (model == .state_sync) make: {
        const made = try physics.create();
        break :make .{ .tmp = made.tmp, .root = made.root };
    } else try game.create();
    defer project.deinit();
    const network = try wire.SimNetwork.create(allocator, 2, .{
        .latency_ms = 22,
        .loss_percent = 3,
        .duplicate_percent = 8,
        .reorder_percent = 12,
    }, 42);
    defer network.destroy();
    const first = try Fake.create(network, 0);
    defer first.destroy();
    const second = try Fake.create(network, 1);
    defer second.destroy();
    const extra = try wire.SimNetwork.create(allocator, 1, .{}, 1);
    defer extra.destroy();
    var mux = wire.Mux.init(&.{ extra.transport(0), first.endpoint.transport() });
    const host = try playing(project.root);
    defer host.deinit();
    const client = try playing(project.root);
    defer client.deinit();
    host.net_live = try live.Live.host(allocator, std.testing.io, host, mux.transport(), null, .{ .model = model, .digest_interval = 20 });
    client.net_live = try live.Live.join(allocator, std.testing.io, client, second.endpoint.transport(), null, second.remote(), .{});
    var start: f32 = 0;
    for (0..300) |frame| {
        if (frame == 90) {
            try expect(host.net_live.?.isRunning() and client.net_live.?.isRunning());
            start = position(host);
            try client.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
        }
        _ = host.advance(1.0 / 60.0);
        if (frame == 128 and model == .rollback) try host.net_live.?.net.update(host.net_live.?.netNow());
        _ = client.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }
    try equal(300, first.polls);
    try equal(300, second.polls);
    try expect(network.stats.dropped > 0 and network.stats.duplicated > 0 and network.stats.reordered > 0);
    try expect(position(host) > start + 1);
    const status = try client.ops().netStatus(allocator);
    defer Session.freeNetStatus(allocator, status);
    try equal(1, status.peers.len);
    try std.testing.expectEqualStrings("provider", status.peers[0].transport);
    try expect(std.mem.startsWith(u8, status.peers[0].address, "provider:"));
    try expect(status.desync_tick == null and host.net_live.?.driver.?.desync() == null);
    try expect(status.tick > 100);
    if (model == .state_sync) try expect(status.snapshots > 30);

    network.conditions = .{};
    client.net_live.?.net.timeout_ms = 500;
    if (disappear) {
        first.gone = true;
        _ = host.advance(0);
    } else {
        host.netLeave();
        // A service can report a close before returning the final datagram.
        second.retire_on_poll = true;
    }
    try equal(1, first.closes);
    // A clean goodbye arrives before the timeout. Losing the service is
    // silent, so only the clock can end that match.
    for (0..10) |_| {
        _ = client.advance(1.0 / 60.0);
        network.advanceMicros(16_667);
    }
    try equal(!disappear, client.net_live.?.stopped);
    if (disappear) _ = client.advance(0.6);
    try expect(client.net_live.?.stopped);
    client.netLeave();
    host.netLeave();
    try equal(1, first.closes);
    try equal(1, second.closes);
}

test "provider: lockstep through a mux hears the host leave" {
    try runMatch(.lockstep, false);
}

test "provider: rollback survives delayed duplicates and stops on service loss" {
    try runMatch(.rollback, true);
}

test "provider: state sync carries client input and snapshots" {
    try runMatch(.state_sync, false);
}
