//! **What a client is told of a thing that is there now** (`roster.zig`),
//! enough to make it: its id, its parent, its name, the action that made it,
//! its components as JSON, less what stands at its default (the client makes
//! each one new), and its **parts** the same way: the entities under it with no
//! `Replicated` of their own (the model under a body, the lamp on a cart),
//! which nothing else would tell of.
//!
//! The host writes one (`write`), a client reads it (`Description`): what comes
//! off the wire is a stranger's, so every length and every number is checked.
const std = @import("std");
const components = @import("../components/mod.zig");
const cue_ops = @import("../ops/cue_ops.zig");
const host_actions = @import("host_actions.zig");
const ops_mod = @import("../ops/ops.zig");
const roster = @import("roster.zig");
const serialization = @import("../scene/serialization.zig");
const session_mod = @import("session.zig");
const sparse_set = @import("../ecs/sparse_set.zig");

const Allocator = std.mem.Allocator;
const Entity = sparse_set.Entity;
const EntityRef = @import("../ecs/entity_ref.zig").EntityRef;
const Reader = roster.Reader;
const Session = ops_mod.Session;
const World = @import("../ecs/world.zig").World;

/// The most parts one thing brings with it.
pub const max_parts = roster.max_parts;
const max_depth: usize = 64;
const max_name: usize = 255;

/// **What it says besides the entity**: a byte — the slot whose action made it
/// (0: none), its top bit a door's shut place — then what it announces.
pub const Extra = struct {
    /// The client's action that made it: that client shows its own already.
    made: ?host_actions.Made = null,
    /// Where a door is shut: it may stand open when it is told of.
    shut_at: ?[3]f32 = null,

    const shut_bit: u8 = 0x80;

    fn write(self: *const Extra, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const slot: u8 = if (self.made) |made| made.slot else 0;
        try writer.writeByte(slot | if (self.shut_at != null) shut_bit else 0);
        if (self.made) |made| {
            try writer.writeInt(u32, made.number, .little);
            try writer.writeByte(made.ordinal);
        }
        if (self.shut_at) |place| {
            for (place) |lane| try writer.writeInt(u32, @bitCast(lane), .little);
        }
    }

    fn read(reader: *Reader) error{ Incomplete, Malformed }!Extra {
        var self = Extra{};
        const first = (try reader.take(1))[0];
        const slot = first & ~shut_bit;
        if (slot > session_mod.max_peers) return error.Malformed;
        if (slot != 0) {
            const bytes = try reader.take(5);
            self.made = .{ .slot = slot, .number = std.mem.readInt(u32, bytes[0..4], .little), .ordinal = bytes[4] };
        }
        if (first & shut_bit != 0) {
            var place: [3]f32 = undefined;
            for (&place) |*lane| {
                lane.* = @bitCast(std.mem.readInt(u32, (try reader.take(4))[0..4], .little));
                if (!std.math.isFinite(lane.*)) return error.Malformed;
            }
            self.shut_at = place;
        }
        return self;
    }
};

/// One as a client reads it. The slices are the message's own.
pub const Description = struct {
    host_id: Entity,
    /// The host's id of its parent.
    parent: ?Entity,
    name: []const u8,
    extra: Extra,
    /// Its components.
    json: []const u8,
    /// Its parts, for `nextPart`.
    rest: Reader,
    parts_read: usize = 0,

    pub const Part = struct {
        host_id: Entity,
        /// What it is under: 0 the thing itself, else its `under`th part.
        under: usize,
        name: []const u8,
        json: []const u8,
    };

    /// Null for bytes that are none.
    pub fn read(bytes: []const u8) ?Description {
        return parse(bytes) catch null;
    }

    fn parse(bytes: []const u8) error{ Incomplete, Malformed }!Description {
        var reader = Reader{ .bytes = bytes };
        const host_id = try readEntity(&reader);
        const above = try reader.varint();
        const name = try readText(&reader, max_name);
        const extra = try Extra.read(&reader);
        const json = try readText(&reader, bytes.len);
        return .{
            .host_id = host_id,
            .parent = if (above == 0) null else std.math.cast(Entity, above - 1) orelse return error.Malformed,
            .name = name,
            .extra = extra,
            .json = json,
            .rest = reader,
        };
    }

    /// The next part, a thing before what is under it; null after the last, and
    /// at anything that is none.
    pub fn nextPart(self: *Description) ?Part {
        if (self.rest.at >= self.rest.bytes.len or self.parts_read >= max_parts) return null;
        const part = self.readPart() catch return null;
        if (part.under > self.parts_read) return null;
        self.parts_read += 1;
        return part;
    }

    fn readPart(self: *Description) error{ Incomplete, Malformed }!Part {
        return .{
            .host_id = try readEntity(&self.rest),
            .under = std.math.cast(usize, try self.rest.varint()) orelse return error.Malformed,
            .name = try readText(&self.rest, max_name),
            .json = try readText(&self.rest, self.rest.bytes.len),
        };
    }

    fn readEntity(reader: *Reader) error{ Incomplete, Malformed }!Entity {
        return std.math.cast(Entity, try reader.varint()) orelse error.Malformed;
    }

    fn readText(reader: *Reader, most: usize) error{ Incomplete, Malformed }![]const u8 {
        const len = try reader.varint();
        if (len > most) return error.Malformed;
        return reader.take(@intCast(len));
    }
};

/// One as the host wrote it.
pub const Written = struct {
    bytes: []u8,
    parts: []EntityRef,
    /// Some of its parts are not in it: too many, or too much to say of them.
    left_out: bool,

    pub fn deinit(self: *Written, allocator: Allocator) void {
        allocator.free(self.bytes);
        allocator.free(self.parts);
        self.* = undefined;
    }
};

/// Tell of `entity` as it is now. `made`: the client's action it came from.
/// One longer than `roster.max_description` can't be told.
pub fn write(allocator: Allocator, session: *Session, made: ?host_actions.Made, entity: Entity) error{OutOfMemory}!Written {
    const world = &session.world;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.Io.Writer.Allocating = .init(allocator);
    defer json.deinit();
    var extra = Extra{ .made = made };
    if (world.getComponent(entity, components.Door)) |door| {
        if (door.origin_set) extra.shut_at = .{ door.origin[0], door.origin[1], door.origin[2] };
    }
    const above: u64 = if (world.getParent(entity)) |parent| @as(u64, parent) + 1 else 0;
    writeOne(&out.writer, &json, session, entity, above, &extra) catch return error.OutOfMemory;

    var found = Parts{};
    found.of(world, entity);
    const parts = try allocator.alloc(EntityRef, found.len);
    errdefer allocator.free(parts);
    var count: usize = 0;
    for (found.list[0..found.len]) |part| {
        const start = out.written().len;
        writeOne(&out.writer, &json, session, part.entity, part.under, null) catch return error.OutOfMemory;
        if (out.written().len > roster.max_description) {
            out.shrinkRetainingCapacity(start);
            found.more = true;
            break;
        }
        parts[count] = .of(world, part.entity);
        count += 1;
    }
    const kept = if (count == parts.len) parts else try allocator.realloc(parts, count);
    errdefer allocator.free(kept);
    return .{ .bytes = try out.toOwnedSlice(), .parts = kept, .left_out = found.more };
}

fn writeOne(writer: *std.Io.Writer, json: *std.Io.Writer.Allocating, session: *Session, entity: Entity, above: u64, extra: ?*const Extra) std.Io.Writer.Error!void {
    try roster.writeVarint(writer, entity);
    try roster.writeVarint(writer, above);
    const name = session.world.getName(entity) orelse "";
    const kept = name[0..@min(name.len, max_name)];
    try roster.writeVarint(writer, kept.len);
    try writer.writeAll(kept);
    if (extra) |one| try one.write(writer);
    json.clearRetainingCapacity();
    var stream: std.json.Stringify = .{ .writer = &json.writer };
    try serialization.writeComponentsAs(&stream, &session.world, &session.registry, entity, .changed);
    try roster.writeVarint(writer, json.written().len);
    try writer.writeAll(json.written());
}

/// The parts of a thing, each before what is under it: in one order on every
/// machine that made it of the same prefab.
pub const Parts = struct {
    list: [max_parts]struct { entity: Entity, under: usize } = undefined,
    len: usize = 0,
    more: bool = false,

    pub fn of(self: *Parts, world: *const World, entity: Entity) void {
        self.add(world, entity, 0, 0);
    }

    fn add(self: *Parts, world: *const World, above: Entity, under: usize, depth: usize) void {
        if (depth >= max_depth) return;
        for (world.getChildren(above) orelse return) |child| {
            if (!isPart(world, child)) continue;
            if (self.len == max_parts) {
                self.more = true;
                return;
            }
            self.list[self.len] = .{ .entity = child, .under = under };
            self.len += 1;
            self.add(world, child, self.len, depth + 1);
        }
    }
};

/// Whether what is under a thing is a part of it. A `Replicated` is told of by
/// itself, and a cue's effect every machine makes itself.
fn isPart(world: *const World, entity: Entity) bool {
    return world.getComponent(entity, components.Replicated) == null and world.getComponent(entity, cue_ops.Effect) == null;
}

/// All the parts of a thing, however many: those of the scene's are on every
/// machine without being told. Empty for one with none.
pub fn allParts(allocator: Allocator, world: *const World, entity: Entity) error{OutOfMemory}![]EntityRef {
    var list: std.ArrayList(EntityRef) = .empty;
    errdefer list.deinit(allocator);
    try addAll(allocator, world, entity, &list, 0);
    return list.toOwnedSlice(allocator);
}

fn addAll(allocator: Allocator, world: *const World, above: Entity, list: *std.ArrayList(EntityRef), depth: usize) error{OutOfMemory}!void {
    if (depth >= max_depth) return;
    for (world.getChildren(above) orelse return) |child| {
        if (!isPart(world, child)) continue;
        try list.append(allocator, .of(world, child));
        try addAll(allocator, world, child, list, depth + 1);
    }
}

test {
    _ = @import("description_tests.zig");
}
