//! **A dedicated server** (docs/NETWORKING.md → "A dedicated server"): a
//! state-sync host with no player of its own. It runs headless, takes up to
//! `max_players` joiners into slots 1 … N, lets them join late and leave,
//! and runs on when nobody is there.
//!
//! **Slots.** A player's body is what the scene gives their slot: every
//! entity carrying a `PlayerSlot`, with everything under it. When the match
//! starts the server keeps a copy of each slot's entities (their components
//! as JSON) and clears the slots nobody holds — at the start that is all of
//! them. A player who joins gets their slot's copy spawned (the clients hear
//! of it as any spawn); one who leaves takes their slot's entities with them,
//! so the next to take the slot starts afresh.
//!
//! **Tick time**: the microseconds each host tick took, kept for the last
//! `tick_window` ticks, so `net_status` and the soak can say p50 and p99.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const serialization = @import("../scene/serialization.zig");
const components = @import("../components/mod.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const input = @import("../scripting/input.zig");
const Driver = @import("driver.zig").Driver;

const log = @import("../util/log.zig").scoped(.net);

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const Entity = sparse_set.Entity;

/// The slots a server hands out: a joiner's slot is 1 … this.
pub const max_slots: u8 = input.max_players;

/// What `Live` keeps for a server (`Live.Options.server`): the slots'
/// copies, the slots waiting for a body, and the tick times.
pub const Server = struct {
    allocator: Allocator,
    slots: ?Slots = null,
    /// Slots taken since the last tick: their bodies come after the next one,
    /// so a body that left and one that came never share an id in a tick
    /// (the host tells its clients of the first's going before the second).
    pending: std.bit_set.Integer(max_slots + 1) = .empty,
    ticks: TickTimes = .{},

    pub fn create(allocator: Allocator) error{OutOfMemory}!*Server {
        const self = try allocator.create(Server);
        self.* = .{ .allocator = allocator };
        return self;
    }

    pub fn destroy(self: *Server) void {
        if (self.slots) |*slots| slots.deinit();
        self.allocator.destroy(self);
    }

    /// **The match started**: the host takes the scene's replicated entities
    /// as the clients load them (a frame that runs no tick), then the server
    /// keeps each slot's copy and clears every slot. A player already in gets
    /// their body back after the first tick.
    pub fn begin(self: *Server, session: *Session, driver: *Driver) error{OutOfMemory}!void {
        _ = try driver.frame(session, .{}, false);
        self.slots = try Slots.capture(self.allocator, session);
        var slot: u8 = 1;
        while (slot <= max_slots) : (slot += 1) _ = self.slots.?.clear(session, slot);
    }

    /// A player took `slot`: their body comes after the next tick.
    pub fn joined(self: *Server, slot: u8) void {
        if (slot >= 1 and slot <= max_slots) self.pending.set(slot);
    }

    /// A player left `slot`: their body goes now.
    pub fn left(self: *Server, session: *Session, slot: u8) void {
        if (slot < 1 or slot > max_slots) return;
        self.pending.unset(slot);
        if (self.slots) |*slots| _ = slots.clear(session, slot);
    }

    /// After each tick: what it took, and the bodies of the slots taken.
    pub fn afterTick(self: *Server, session: *Session, micros: u64) error{OutOfMemory}!void {
        self.ticks.record(micros);
        const slots = &(self.slots orelse return);
        var taken = self.pending.iterator(.{});
        while (taken.next()) |slot| try slots.fill(session, @intCast(slot));
        self.pending = .empty;
    }
};

/// One entity of a slot's copy.
const Part = struct {
    name: []u8,
    /// Its components, as `spawn` takes them.
    json: []u8,
    parent: Parent,
};

const Parent = union(enum) {
    none,
    /// An entity outside the slot (a spawn point, say), if it is still there.
    outside: Entity,
    /// An earlier part of the same copy, by index.
    part: u32,
};

pub const Slots = struct {
    allocator: Allocator,
    /// Each slot's copy, parents before children; index 0 is unused.
    copies: [max_slots + 1]std.ArrayList(Part) = @splat(.empty),

    /// Copy every slot's entities out of `session`'s world as it is now.
    pub fn capture(allocator: Allocator, session: *Session) error{OutOfMemory}!Slots {
        var self = Slots{ .allocator = allocator };
        errdefer self.deinit();
        const world = &session.world;
        var roots: std.ArrayList(Entity) = .empty;
        defer roots.deinit(allocator);
        for (world.entitiesWith(components.PlayerSlot)) |entity| {
            if (slotAbove(session, entity) != null) continue;
            try roots.append(allocator, entity);
        }
        std.mem.sort(Entity, roots.items, {}, std.sort.asc(Entity));
        for (roots.items) |root| {
            const slot = world.getComponent(root, components.PlayerSlot).?.slot;
            if (slot == 0 or slot > max_slots) continue;
            const outside: Parent = if (world.getParent(root)) |parent| .{ .outside = parent } else .none;
            try self.copyTree(session, &self.copies[slot], root, outside);
        }
        return self;
    }

    pub fn deinit(self: *Slots) void {
        for (&self.copies) |*copy| {
            for (copy.items) |part| {
                self.allocator.free(part.name);
                self.allocator.free(part.json);
            }
            copy.deinit(self.allocator);
        }
    }

    /// The entities the scene gives `slot` (0 when it gives none).
    pub fn partsOf(self: *const Slots, slot: u8) usize {
        if (slot == 0 or slot > max_slots) return 0;
        return self.copies[slot].items.len;
    }

    /// **A player left `slot`** (or nobody holds it): every entity of the
    /// slot goes, with what hangs under it. Answers how many roots went.
    pub fn clear(self: *Slots, session: *Session, slot: u8) u32 {
        _ = self;
        var roots: [64]Entity = undefined;
        var count: usize = 0;
        for (session.world.entitiesWith(components.PlayerSlot)) |entity| {
            if (session.world.getComponent(entity, components.PlayerSlot).?.slot != slot) continue;
            if (slotAbove(session, entity) != null) continue;
            if (count == roots.len) break;
            roots[count] = entity;
            count += 1;
        }
        var removed: u32 = 0;
        for (roots[0..count]) |root| {
            session.ops().destroy(root) catch continue;
            removed += 1;
        }
        return removed;
    }

    /// **A player took `slot`**: its copy is spawned, unless something of
    /// the slot is already in the world (a game that made its own).
    pub fn fill(self: *Slots, session: *Session, slot: u8) error{OutOfMemory}!void {
        if (slot == 0 or slot > max_slots) return;
        const copy = self.copies[slot].items;
        if (copy.len == 0) return;
        for (session.world.entitiesWith(components.PlayerSlot)) |entity| {
            if (session.world.getComponent(entity, components.PlayerSlot).?.slot == slot) return;
        }
        var made: std.ArrayList(Entity) = .empty;
        defer made.deinit(self.allocator);
        for (copy) |part| {
            const parent: ?Entity = switch (part.parent) {
                .none => null,
                .outside => |entity| if (session.world.isAlive(entity)) entity else null,
                .part => |index| if (index < made.items.len and session.world.isAlive(made.items[index])) made.items[index] else null,
            };
            const entity = session.ops().spawn(.{ .name = part.name, .components_json = part.json, .parent = parent }) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                log.warn("server: could not spawn slot {d}'s \"{s}\" ({s})", .{ slot, part.name, @errorName(err) });
                // Keep the indices lined up; its children go to the root.
                try made.append(self.allocator, std.math.maxInt(Entity));
                continue;
            };
            try made.append(self.allocator, entity);
        }
    }

    fn copyTree(self: *Slots, session: *Session, copy: *std.ArrayList(Part), entity: Entity, parent: Parent) error{OutOfMemory}!void {
        const world = &session.world;
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        var json: std.json.Stringify = .{ .writer = &out.writer };
        serialization.writeComponents(&json, world, &session.registry, entity) catch return error.OutOfMemory;
        const name = try self.allocator.dupe(u8, world.getName(entity) orelse "");
        errdefer self.allocator.free(name);
        const text = try out.toOwnedSlice();
        errdefer self.allocator.free(text);
        try copy.append(self.allocator, .{ .name = name, .json = text, .parent = parent });
        const index: u32 = @intCast(copy.items.len - 1);
        // Copy the list: nothing here edits it, but a child's copy may grow
        // the world's stores.
        var children: [64]Entity = undefined;
        const list = world.getChildren(entity) orelse &.{};
        const count = @min(list.len, children.len);
        @memcpy(children[0..count], list[0..count]);
        for (children[0..count]) |child| try self.copyTree(session, copy, child, .{ .part = index });
    }
};

/// The slot of the nearest ancestor of `entity` carrying a `PlayerSlot`.
fn slotAbove(session: *Session, entity: Entity) ?u8 {
    var current = session.world.getParent(entity);
    var depth: usize = 0;
    while (current) |at| : (depth += 1) {
        if (depth > 64) return null;
        if (session.world.getComponent(at, components.PlayerSlot)) |slot| return slot.slot;
        current = session.world.getParent(at);
    }
    return null;
}

/// The line `zigame serve` starts with: where it listens and what to type to
/// join. A socket bound to every interface reports the loopback as its own
/// address (`Udp.localAddress`), so then the line names the interface and
/// leaves this machine's address for the person to fill in. It names no sync
/// model: a joiner that names none plays the host's, so a line pasted into a
/// chat can never carry the wrong one.
pub fn writeServing(out: *std.Io.Writer, name: []const u8, bind: []const u8, address: []const u8, ws_address: ?[]const u8, max_players: u8) std.Io.Writer.Error!void {
    const port = portOf(address);
    const every = std.mem.eql(u8, bind, "0.0.0.0") or std.mem.eql(u8, bind, "::");
    if (every) {
        try out.print("serving {s} on every interface ({s}), port {s}", .{ name, bind, port });
        if (ws_address) |ws_at| try out.print(" and WebSocket port {s}", .{portOf(ws_at)});
        try out.print(" (state sync, up to {d} players); join: zigame net join <dir> <this machine's address>:{s}", .{ max_players, port });
        if (ws_address) |ws_at| try out.print(", or from a page ?join=ws://<this machine's address>:{s}", .{portOf(ws_at)});
    } else {
        try out.print("serving {s} on {s}", .{ name, address });
        if (ws_address) |ws_at| try out.print(" and ws://{s}", .{ws_at});
        try out.print(" (state sync, up to {d} players); join: zigame net join <dir> {s}", .{ max_players, address });
        if (ws_address) |ws_at| try out.print(", or from a page ?join=ws://{s}", .{ws_at});
    }
    try out.writeByte('\n');
}

/// The port of an `ip:port` or `[ip6]:port` text.
fn portOf(address: []const u8) []const u8 {
    return address[(std.mem.lastIndexOfScalar(u8, address, ':') orelse 0) + 1 ..];
}

/// How many recent ticks `TickTimes` keeps.
pub const tick_window: usize = 3600;

/// **Tick time**: what each host tick took, in microseconds, for the last
/// `tick_window` ticks.
pub const TickTimes = struct {
    ring: [tick_window]u32 = @splat(0),
    count: u64 = 0,
    max_us: u32 = 0,

    pub fn record(self: *TickTimes, micros: u64) void {
        const value: u32 = @intCast(@min(micros, std.math.maxInt(u32)));
        self.ring[@intCast(self.count % tick_window)] = value;
        self.count += 1;
        self.max_us = @max(self.max_us, value);
    }

    /// The `percent`th percentile of the kept ticks (0 with none).
    pub fn percentile(self: *const TickTimes, percent: u8) u32 {
        const kept: usize = @intCast(@min(self.count, tick_window));
        if (kept == 0) return 0;
        var sorted: [tick_window]u32 = undefined;
        @memcpy(sorted[0..kept], self.ring[0..kept]);
        std.mem.sort(u32, sorted[0..kept], {}, std.sort.asc(u32));
        const rank = (kept * @min(percent, 100) + 99) / 100;
        return sorted[@max(rank, 1) - 1];
    }
};

test {
    _ = @import("server_tests.zig");
}
