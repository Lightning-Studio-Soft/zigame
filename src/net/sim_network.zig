//! **The simulated network** (docs/NETWORKING.md → "The simulated network"): N
//! endpoints in one process, joined by links with latency, jitter, loss,
//! duplication, reordering and a bandwidth cap — every one of them drawn from
//! a PRNG seeded once, on a clock the caller advances. The same seed and the
//! same calls are the same deliveries on every machine, so "two peers at 150 ms
//! and 5 % loss agree for ten minutes" is a test that reproduces, not a hope.
//!
//! With `Conditions{}` (no latency, no loss) it is a **loopback**: a datagram
//! is waiting for its peer the moment it is sent, in the order it was sent.
//!
//! Nothing here reads a wall clock: `advance` moves `now`, and a datagram is
//! delivered when `receive` is asked after its delivery time. That is also
//! what makes the harness fast — ten simulated minutes cost the ticks, not
//! the minutes.
const std = @import("std");
const transport_mod = @import("transport.zig");

const Allocator = std.mem.Allocator;
const Address = transport_mod.Address;
const Datagram = transport_mod.Datagram;
const Transport = transport_mod.Transport;

/// What the wire is like. Every number is what a person would say about a
/// connection: "150 ms with 20 of jitter and 5 % loss".
pub const Conditions = struct {
    /// One-way delay, in milliseconds.
    latency_ms: u32 = 0,
    /// The delay varies by up to this much either way, uniformly.
    jitter_ms: u32 = 0,
    /// Datagrams that never arrive, 0 … 100.
    loss_percent: f32 = 0,
    /// Datagrams that arrive twice (the copy with its own jitter), 0 … 100.
    duplicate_percent: f32 = 0,
    /// Datagrams held back past the next ones, 0 … 100. Jitter reorders on
    /// its own; this makes a burst of reordering a knob of its own.
    reorder_percent: f32 = 0,
    /// Bytes per second one endpoint may put on its link; 0 is unlimited.
    /// A datagram past the cap waits its turn before its latency starts.
    bandwidth_bytes_per_second: u32 = 0,

    pub const Error = error{
        /// A percentage outside 0 … 100.
        InvalidPercent,
        /// Jitter larger than the latency (a delivery before it was sent).
        JitterPastLatency,
    };

    /// Refuse what no wire could be.
    pub fn validate(self: Conditions) Error!void {
        inline for (.{ self.loss_percent, self.duplicate_percent, self.reorder_percent }) |percent| {
            if (!(percent >= 0 and percent <= 100)) return error.InvalidPercent;
        }
        if (self.jitter_ms > self.latency_ms) return error.JitterPastLatency;
    }
};

/// What the network did so far.
pub const Stats = struct {
    /// Datagrams handed to `send`.
    sent: u64 = 0,
    sent_bytes: u64 = 0,
    /// Datagrams handed back by `receive`.
    delivered: u64 = 0,
    delivered_bytes: u64 = 0,
    /// Lost to `loss_percent`.
    dropped: u64 = 0,
    /// Extra copies made by `duplicate_percent`.
    duplicated: u64 = 0,
    /// Held back by `reorder_percent`.
    reordered: u64 = 0,
};

/// One datagram on its way.
const Packet = struct {
    deliver_at_us: u64,
    /// Sent order, so two due at the same instant arrive as sent.
    seq: u64,
    from: u16,
    bytes: []u8,
};

/// One endpoint: its inbox, and when its link is free again.
const Endpoint = struct {
    hub: *SimNetwork,
    index: u16,
    inbox: std.ArrayList(Packet) = .empty,
    /// The link's send side is busy until then (the bandwidth cap).
    busy_until_us: u64 = 0,
};

pub const SimNetwork = struct {
    allocator: Allocator,
    conditions: Conditions,
    prng: std.Random.Xoshiro256,
    /// Simulated microseconds since the network was made.
    now_us: u64 = 0,
    endpoints: []Endpoint,
    next_seq: u64 = 0,
    stats: Stats = .{},

    pub const CreateError = Conditions.Error || error{ OutOfMemory, NoEndpoints };

    /// A network of `endpoint_count` endpoints, `0 … endpoint_count - 1`, all
    /// joined by links of `conditions`, drawing its randomness from `seed`.
    /// Heap-allocated: every endpoint points back at it.
    pub fn create(allocator: Allocator, endpoint_count: u16, conditions: Conditions, seed: u64) CreateError!*SimNetwork {
        try conditions.validate();
        if (endpoint_count == 0) return error.NoEndpoints;
        const self = try allocator.create(SimNetwork);
        errdefer allocator.destroy(self);
        const endpoints = try allocator.alloc(Endpoint, endpoint_count);
        errdefer allocator.free(endpoints);
        self.* = .{
            .allocator = allocator,
            .conditions = conditions,
            .prng = std.Random.Xoshiro256.init(seed),
            .endpoints = endpoints,
        };
        for (endpoints, 0..) |*endpoint, index| endpoint.* = .{ .hub = self, .index = @intCast(index) };
        return self;
    }

    pub fn destroy(self: *SimNetwork) void {
        for (self.endpoints) |*endpoint| {
            for (endpoint.inbox.items) |packet| self.allocator.free(packet.bytes);
            endpoint.inbox.deinit(self.allocator);
        }
        self.allocator.free(self.endpoints);
        self.allocator.destroy(self);
    }

    /// The transport of endpoint `index` (its address is `.{ .hub = index }`).
    pub fn transport(self: *SimNetwork, index: u16) Transport {
        std.debug.assert(index < self.endpoints.len);
        return .{ .ctx = &self.endpoints[index], .vtable = &vtable };
    }

    /// Move the clock forward.
    pub fn advance(self: *SimNetwork, milliseconds: u32) void {
        self.now_us += @as(u64, milliseconds) * std.time.us_per_ms;
    }

    /// Move the clock forward by microseconds (a tick is 16,667 of them).
    pub fn advanceMicros(self: *SimNetwork, microseconds: u64) void {
        self.now_us += microseconds;
    }

    /// Datagrams sent and not yet received (in flight or waiting in an inbox).
    pub fn pending(self: *const SimNetwork) usize {
        var total: usize = 0;
        for (self.endpoints) |*endpoint| total += endpoint.inbox.items.len;
        return total;
    }

    const vtable = Transport.VTable{
        .send = send,
        .receive = receive,
        .address = address,
    };

    fn send(ctx: *anyopaque, to: Address, bytes: []const u8) transport_mod.SendError!void {
        const from: *Endpoint = @ptrCast(@alignCast(ctx));
        const self = from.hub;
        if (to != .hub or to.hub >= self.endpoints.len) return error.NoSuchPeer;
        self.stats.sent += 1;
        self.stats.sent_bytes += bytes.len;
        const random = self.prng.random();
        if (self.roll(random, self.conditions.loss_percent)) {
            self.stats.dropped += 1;
            return;
        }
        // The bandwidth cap: the datagram waits for the link, then its
        // latency starts.
        var start = self.now_us;
        if (self.conditions.bandwidth_bytes_per_second > 0) {
            start = @max(start, from.busy_until_us);
            const transmit_us = (@as(u64, bytes.len) * std.time.us_per_s) / self.conditions.bandwidth_bytes_per_second;
            from.busy_until_us = start + transmit_us;
            start = from.busy_until_us;
        }
        var deliver_at = start + self.delay(random);
        if (self.roll(random, self.conditions.reorder_percent)) {
            // Held back by one more latency (at least a millisecond), so it
            // lands behind whatever is sent next.
            deliver_at += @max(@as(u64, self.conditions.latency_ms) * std.time.us_per_ms, std.time.us_per_ms);
            self.stats.reordered += 1;
        }
        try self.enqueue(to.hub, from.index, deliver_at, bytes);
        if (self.roll(random, self.conditions.duplicate_percent)) {
            self.stats.duplicated += 1;
            try self.enqueue(to.hub, from.index, start + self.delay(random), bytes);
        }
    }

    /// Latency plus jitter, in microseconds, never negative.
    fn delay(self: *SimNetwork, random: std.Random) u64 {
        const latency: i64 = @as(i64, self.conditions.latency_ms) * std.time.us_per_ms;
        if (self.conditions.jitter_ms == 0) return @intCast(latency);
        const span: i64 = @as(i64, self.conditions.jitter_ms) * std.time.us_per_ms;
        const jitter = random.intRangeAtMost(i64, -span, span);
        return @intCast(@max(0, latency + jitter));
    }

    /// True with probability `percent` / 100. Zero never rolls the PRNG, so
    /// a loopback's randomness is untouched by a knob that is off.
    fn roll(self: *SimNetwork, random: std.Random, percent: f32) bool {
        _ = self;
        if (percent <= 0) return false;
        if (percent >= 100) return true;
        return random.float(f32) * 100 < percent;
    }

    fn enqueue(self: *SimNetwork, to: u16, from: u16, deliver_at_us: u64, bytes: []const u8) error{OutOfMemory}!void {
        const copy = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(copy);
        const seq = self.next_seq;
        self.next_seq += 1;
        try self.endpoints[to].inbox.append(self.allocator, .{ .deliver_at_us = deliver_at_us, .seq = seq, .from = from, .bytes = copy });
    }

    fn receive(ctx: *anyopaque, buffer: []u8) ?Datagram {
        const endpoint: *Endpoint = @ptrCast(@alignCast(ctx));
        const self = endpoint.hub;
        // The earliest due packet; ties go to the one sent first.
        var best: ?usize = null;
        for (endpoint.inbox.items, 0..) |packet, index| {
            if (packet.deliver_at_us > self.now_us) continue;
            if (best) |current| {
                const other = endpoint.inbox.items[current];
                if (packet.deliver_at_us < other.deliver_at_us or (packet.deliver_at_us == other.deliver_at_us and packet.seq < other.seq)) best = index;
            } else best = index;
        }
        const index = best orelse return null;
        const packet = endpoint.inbox.orderedRemove(index);
        defer self.allocator.free(packet.bytes);
        const len = @min(packet.bytes.len, buffer.len);
        @memcpy(buffer[0..len], packet.bytes[0..len]);
        self.stats.delivered += 1;
        self.stats.delivered_bytes += len;
        return .{ .from = .{ .hub = packet.from }, .bytes = buffer[0..len] };
    }

    fn address(ctx: *anyopaque) Address {
        const endpoint: *Endpoint = @ptrCast(@alignCast(ctx));
        return .{ .hub = endpoint.index };
    }
};
