//! **Random worlds, generated from the Component Registry** — the input of the
//! serializer's property tests (docs/TESTING.md -> "Fuzzing"). Nothing here
//! knows a component by name: every value comes from a `FieldDescriptor` (its
//! type, its range, its capacity, its variants), so a component added
//! tomorrow is in tomorrow's run without a line changed.
//!
//! The values lean on the edges on purpose — a range's end points, the
//! largest and smallest floats, subnormals, strings of exactly the capacity
//! with every JSON escape in them, full row tables, sparse ids, the deepest
//! and widest hierarchies the World allows — because that is where a writer
//! and a reader disagree.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const component_meta = @import("../ecs/component_meta.zig");
const field_access = @import("../ecs/field_access.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const serialization = @import("../scene/serialization.zig");

const World = world_mod.World;
const Entity = sparse_set.Entity;
const ComponentRegistry = registry_mod.ComponentRegistry;
const ComponentMeta = component_meta.ComponentMeta;
const FieldDescriptor = component_meta.FieldDescriptor;
const RowsDescriptor = component_meta.RowsDescriptor;

/// What the strings in a generated world may hold.
pub const Text = enum {
    /// Valid UTF-8 — what a JSON document can carry, and every door but raw
    /// bytes produces.
    utf8,
    /// Any bytes at all: what a script's `string.char(255)` or a name cut in
    /// the middle of a character leaves in memory.
    bytes,
};

pub const Options = struct {
    max_entities: usize = 12,
    /// Chance, out of 256, that an entity gets any one registered component.
    component_chance: u8 = 24,
    text: Text = .utf8,
    /// Components never generated (by name), for a test about the others.
    skip: []const []const u8 = &.{},
};

/// Fill the EMPTY `world` with random entities, names, a hierarchy, sibling
/// and root orders, and components with random field values.
pub fn populate(random: std.Random, world: *World, registry: *const ComponentRegistry, options: Options) !void {
    const count = random.uintAtMost(usize, options.max_entities);
    var created: std.ArrayList(Entity) = .empty;
    defer created.deinit(world.allocator);
    for (0..count) |_| {
        const id = freshId(random, world);
        try world.createEntityWithId(id);
        try created.append(world.allocator, id);
        if (random.uintLessThan(u8, 4) != 0) {
            var name_buffer: [world_mod.Name.max_len]u8 = undefined;
            try world.setName(id, randomText(random, &name_buffer, options.text));
        }
        // A parent among the entities made before, so there is never a cycle.
        if (created.items.len > 1 and random.boolean()) {
            const parent = created.items[random.uintLessThan(usize, created.items.len - 1)];
            world.setParent(id, parent) catch |err| switch (err) {
                error.TooManyChildren => {},
                else => return err,
            };
        }
        for (registry.allMetas()) |*meta| {
            if (isSkipped(meta.name, options.skip)) continue;
            if (random.int(u8) >= options.component_chance) continue;
            const ptr = try world.ensureComponentByMeta(id, meta);
            randomizeComponent(random, meta, ptr, options.text);
        }
    }
    // Sibling orders that are not by id, and a root order that is not either.
    for (created.items) |entity| {
        const children = world.getChildren(entity) orelse continue;
        if (children.len < 2 or random.boolean()) continue;
        var order: [world_mod.Children.max_children]Entity = undefined;
        @memcpy(order[0..children.len], children);
        random.shuffle(Entity, order[0..children.len]);
        try world.setChildOrder(entity, order[0..children.len]);
    }
    if (random.boolean()) {
        var roots: std.ArrayList(Entity) = .empty;
        defer roots.deinit(world.allocator);
        for (created.items) |entity| {
            if (world.getParent(entity) == null) try roots.append(world.allocator, entity);
        }
        random.shuffle(Entity, roots.items);
        try world.setRootOrder(roots.items);
    }
}

fn isSkipped(name: []const u8, skip: []const []const u8) bool {
    for (skip) |candidate| {
        if (std.mem.eql(u8, candidate, name)) return true;
    }
    return false;
}

/// An id no entity has: mostly small, sometimes far apart, now and then the
/// largest a file may name.
fn freshId(random: std.Random, world: *const World) Entity {
    while (true) {
        const id: Entity = switch (random.uintLessThan(u8, 64)) {
            0 => serialization.max_entity_id - random.uintLessThan(Entity, 4),
            1, 2, 3, 4, 5, 6, 7, 8 => random.uintAtMost(Entity, 5000),
            else => random.uintAtMost(Entity, 64),
        };
        if (!world.isAlive(id)) return id;
    }
}

/// Every field and every row of one component, random but inside what its
/// descriptors allow.
pub fn randomizeComponent(random: std.Random, meta: *const ComponentMeta, ptr: [*]u8, text: Text) void {
    for (meta.fields) |*descriptor| randomizeField(random, descriptor, ptr, text);
    for (meta.rows) |*table| randomizeRows(random, table, ptr, text);
}

fn randomizeRows(random: std.Random, table: *const RowsDescriptor, ptr: [*]u8, text: Text) void {
    const count = switch (random.uintLessThan(u8, 4)) {
        0 => 0,
        1 => table.capacity,
        else => random.uintAtMost(usize, table.capacity),
    };
    for (0..table.capacity) |index| field_access.clearRow(ptr, table, index);
    for (0..count) |index| {
        const row = field_access.rowPtrMut(ptr, table, index);
        if (table.default_row.len == table.stride) @memcpy(row[0..table.stride], table.default_row);
        for (table.fields) |*descriptor| randomizeField(random, descriptor, row, text);
    }
    field_access.setRowCount(ptr, table, count);
}

/// One field, random within its descriptor.
pub fn randomizeField(random: std.Random, descriptor: *const FieldDescriptor, ptr: [*]u8, text: Text) void {
    switch (descriptor.field_type) {
        .float => field_access.writeFloat(ptr, descriptor, randomNumber(random, descriptor)),
        .int => field_access.writeInt(ptr, descriptor, randomInteger(random, descriptor)) catch unreachable,
        .bool => field_access.writeBool(ptr, descriptor, random.boolean()),
        .vec2, .vec3, .vec4, .color => {
            var lanes: [4]f32 = .{ 0, 0, 0, 1 };
            for (lanes[0..descriptor.field_type.lanes()]) |*lane| lane.* = randomSingle(random);
            field_access.writeLanes(ptr, descriptor, lanes);
        },
        .string => {
            if (descriptor.capacity == 0) return;
            var buffer: [512]u8 = undefined;
            const room = @min(buffer.len, descriptor.capacity - 1);
            field_access.writeString(ptr, descriptor, randomText(random, buffer[0..room], text)) catch unreachable;
        },
        .enum_field => {
            if (descriptor.enum_names.len == 0) return;
            field_access.writeEnumIndex(ptr, descriptor, random.uintLessThan(usize, descriptor.enum_names.len)) catch unreachable;
        },
        .entity => field_access.writeEntity(ptr, descriptor, switch (random.uintLessThan(u8, 4)) {
            0 => sparse_set.null_entity,
            1 => serialization.max_entity_id,
            else => random.uintAtMost(Entity, 200),
        }),
    }
}

/// A number for a `.float` field: its range's ends, zero, or anywhere inside
/// it — and, for an open range, a finite value of any magnitude the field's
/// width holds.
fn randomNumber(random: std.Random, descriptor: *const FieldDescriptor) f64 {
    const single = descriptor.size == 4;
    const bounded = std.math.isFinite(descriptor.min) and std.math.isFinite(descriptor.max);
    const value: f64 = switch (random.uintLessThan(u8, 8)) {
        0 => if (std.math.isFinite(descriptor.min)) descriptor.min else -1,
        1 => if (std.math.isFinite(descriptor.max)) descriptor.max else 1,
        2 => 0,
        3, 4 => if (bounded) descriptor.min + random.float(f64) * (descriptor.max - descriptor.min) else random.float(f64) * 2000 - 1000,
        else => if (single) randomSingle(random) else randomDouble(random),
    };
    return std.math.clamp(value, descriptor.min, descriptor.max);
}

/// A finite `f32`: small whole numbers, ordinary fractions, and bit patterns
/// from every exponent (the largest, the subnormals).
pub fn randomSingle(random: std.Random) f32 {
    return switch (random.uintLessThan(u8, 8)) {
        0 => @floatFromInt(random.intRangeAtMost(i32, -100, 100)),
        1, 2 => random.float(f32) * 2000 - 1000,
        3 => std.math.floatMax(f32) * (if (random.boolean()) @as(f32, 1) else -1),
        4 => std.math.floatTrueMin(f32) * @as(f32, @floatFromInt(random.intRangeAtMost(i32, -1000, 1000))),
        else => while (true) {
            const bits: f32 = @bitCast(random.int(u32));
            if (std.math.isFinite(bits)) break bits;
        },
    };
}

fn randomDouble(random: std.Random) f64 {
    return while (true) {
        const bits: f64 = @bitCast(random.int(u64));
        if (std.math.isFinite(bits)) break bits;
    };
}

fn randomInteger(random: std.Random, descriptor: *const FieldDescriptor) i64 {
    const bits: u7 = @intCast(descriptor.size * 8);
    const type_min: i128 = if (descriptor.signed) -(@as(i128, 1) << (bits - 1)) else 0;
    const type_max: i128 = if (descriptor.signed) (@as(i128, 1) << (bits - 1)) - 1 else (@as(i128, 1) << bits) - 1;
    // The field's own range, where it has one, inside the type's.
    const low: i128 = @max(type_min, @max(@as(i128, std.math.minInt(i64)), rangeEnd(descriptor.min, type_min)));
    const high: i128 = @min(type_max, @min(@as(i128, std.math.maxInt(i64)), rangeEnd(descriptor.max, type_max)));
    const value: i128 = switch (random.uintLessThan(u8, 4)) {
        0 => low,
        1 => high,
        else => low + @as(i128, random.uintAtMost(u64, @intCast(@min(high - low, std.math.maxInt(u64))))),
    };
    return @intCast(value);
}

fn rangeEnd(bound: f64, fallback: i128) i128 {
    if (!std.math.isFinite(bound) or @abs(bound) > 9.2e18) return fallback;
    return @intFromFloat(bound);
}

/// Text that fills `buffer` or less: letters, every character JSON escapes,
/// and one- to four-byte UTF-8 — or, for `Text.bytes`, anything at all.
pub fn randomText(random: std.Random, buffer: []u8, text: Text) []const u8 {
    const target = switch (random.uintLessThan(u8, 4)) {
        0 => 0,
        1 => buffer.len,
        else => random.uintAtMost(usize, buffer.len),
    };
    var len: usize = 0;
    const pieces = [_][]const u8{ "a", "Z", "7", " ", "\"", "\\", "/", "\n", "\t", "\x00", "\x1f", "\x7f", "\u{e9}", "\u{20ac}", "\u{ffff}", "\u{1f600}", "{", "]" };
    while (len < target) {
        if (text == .bytes and random.uintLessThan(u8, 3) == 0) {
            buffer[len] = random.int(u8);
            len += 1;
            continue;
        }
        const piece = pieces[random.uintLessThan(usize, pieces.len)];
        if (len + piece.len > target) break;
        @memcpy(buffer[len..][0..piece.len], piece);
        len += piece.len;
    }
    return buffer[0..len];
}
