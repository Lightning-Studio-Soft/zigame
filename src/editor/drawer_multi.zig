//! Several entities selected (pure): the set the property cards edit — which
//! components every member carries (`sharedBy`), which lanes differ
//! (`mixedLanes`), the caption that names the set, and how one typed value lands
//! on every member (`setShownLane`, `committedMixedNumber`). Re-exported by
//! `inspect_drawer.zig`.

const std = @import("std");
const euler = @import("../math/euler.zig");
const api = @import("../ops/api.zig");
const world_mod = @import("../ecs/world.zig");
const component_meta = @import("../ecs/component_meta.zig");
const field_access = @import("../ecs/field_access.zig");
const World = world_mod.World;
const Entity = api.Entity;
const FieldDescriptor = component_meta.FieldDescriptor;
const ComponentMeta = component_meta.ComponentMeta;

const drawer_fields = @import("drawer_fields.zig");
const isQuaternionField = drawer_fields.isQuaternionField;
const laneCount = drawer_fields.laneCount;
const parseNumberText = drawer_fields.parseNumberText;
const parseIntText = drawer_fields.parseIntText;

// ─── 2a. Several selected: the set the cards edit ───────────────────────────
//
// With more than one
// entity selected the cards edit the SET: only the components every entity
// carries are drawn, a field whose value differs across the set is drawn
// MIXED, and a commit writes that one field — or that one lane — to every
// entity, as one checkpoint. Everything here is pure and unit-tested against a
// bare `World`; the drawing is `InspectDrawer`'s.

/// **Which lanes of one field differ across a selection.** A scalar field only
/// ever uses lane 0; a vector or a colour one flag per lane it draws.
pub const Mixed = struct {
    lanes: [4]bool = @splat(false),

    /// True when any lane differs — "this field has no one value".
    pub fn any(self: Mixed) bool {
        return self.lanes[0] or self.lanes[1] or self.lanes[2] or self.lanes[3];
    }

    /// True when lane `index` differs.
    pub fn lane(self: Mixed, index: usize) bool {
        return index < self.lanes.len and self.lanes[index];
    }
};

/// **How far apart two degree lanes may be and still read as the same
/// angle.** A rotation is stored as a quaternion and SHOWN as degrees, so a
/// lane two entities were both given — "45" typed once into three of them —
/// comes back through `degreesFromQuat` a few millionths apart when their other
/// lanes differ. Every other field is compared exactly: a float that was set to
/// the same number is the same bits.
pub const mixed_degree_tolerance: f32 = 1e-3;

/// Whether every entity of `entities` carries `meta` — what makes a component
/// a card while several are selected. An empty set carries nothing.
pub fn sharedBy(world: *const World, meta: *const ComponentMeta, entities: []const Entity) bool {
    if (entities.len == 0) return false;
    for (entities) |entity| {
        if (!world.hasComponentByMeta(entity, meta)) return false;
    }
    return true;
}

/// How many of `entities` carry `meta`.
pub fn carriedBy(world: *const World, meta: *const ComponentMeta, entities: []const Entity) usize {
    var count: usize = 0;
    for (entities) |entity| {
        if (world.hasComponentByMeta(entity, meta)) count += 1;
    }
    return count;
}

/// **Which lanes of `descriptor` differ across `entities`**, each compared
/// with the first. An entity without the component is skipped (the caller only
/// asks about a component the set shares). Fewer than two entities is never
/// mixed.
pub fn mixedLanes(world: *const World, meta: *const ComponentMeta, descriptor: *const FieldDescriptor, entities: []const Entity) Mixed {
    var mixed: Mixed = .{};
    if (entities.len < 2) return mixed;
    const first = world.getComponentByMeta(entities[0], meta) orelse return mixed;
    for (entities[1..]) |other| {
        const ptr = world.getComponentByMeta(other, meta) orelse continue;
        switch (descriptor.field_type) {
            .float => {
                if (field_access.readFloat(first, descriptor) != field_access.readFloat(ptr, descriptor)) mixed.lanes[0] = true;
            },
            .int => {
                if (field_access.readInt(first, descriptor) != field_access.readInt(ptr, descriptor)) mixed.lanes[0] = true;
            },
            .bool => {
                if (field_access.readBool(first, descriptor) != field_access.readBool(ptr, descriptor)) mixed.lanes[0] = true;
            },
            .enum_field => {
                if (field_access.readEnumIndex(first, descriptor) != field_access.readEnumIndex(ptr, descriptor)) mixed.lanes[0] = true;
            },
            .entity => {
                if (field_access.readEntity(first, descriptor) != field_access.readEntity(ptr, descriptor)) mixed.lanes[0] = true;
            },
            .string => {
                if (!std.mem.eql(u8, field_access.readString(first, descriptor), field_access.readString(ptr, descriptor))) mixed.lanes[0] = true;
            },
            .vec2, .vec3, .vec4, .color => {
                const a = field_access.readLanes(first, descriptor);
                const b = field_access.readLanes(ptr, descriptor);
                if (isQuaternionField(descriptor)) {
                    const angles_a = euler.degreesFromQuat(a);
                    const angles_b = euler.degreesFromQuat(b);
                    for (0..3) |index| {
                        if (@abs(angles_a[index] - angles_b[index]) > mixed_degree_tolerance) mixed.lanes[index] = true;
                    }
                } else {
                    for (0..laneCount(descriptor)) |index| {
                        if (a[index] != b[index]) mixed.lanes[index] = true;
                    }
                }
            },
        }
    }
    return mixed;
}

/// **Copy one whole field** from `source` into `target` — two staged copies of
/// the same component. A string goes through its length byte; everything else
/// is its bytes.
pub fn copyField(target: [*]u8, source: [*]const u8, descriptor: *const FieldDescriptor) field_access.Error!void {
    switch (descriptor.field_type) {
        .string => try field_access.writeString(target, descriptor, field_access.readString(source, descriptor)),
        else => @memcpy(target[descriptor.offset..][0..descriptor.size], source[descriptor.offset..][0..descriptor.size]),
    }
}

/// **Set ONE lane of a vector field, in the units the row shows**, leaving the
/// others as they are on THIS entity: what typing into X means when X, Y and Z
/// differ across the set. A rotation's lane is a degree lane, written back
/// through the quaternion (`isQuaternionField`).
pub fn setShownLane(target: [*]u8, descriptor: *const FieldDescriptor, lane_index: usize, value: f32) void {
    const raw = field_access.readLanes(target, descriptor);
    if (isQuaternionField(descriptor)) {
        if (lane_index >= 3) return;
        var angles = euler.degreesFromQuat(raw);
        angles[lane_index] = value;
        field_access.writeLanes(target, descriptor, euler.quatFromDegrees(angles));
        return;
    }
    if (lane_index >= 4) return;
    var lanes = raw;
    lanes[lane_index] = value;
    field_access.writeLanes(target, descriptor, lanes);
}

/// What a MIXED number field commits: the typed value, clamped, or null when
/// nothing parseable was typed. Unlike `committedNumber` there is no stored
/// value to compare with — the field showed a dash, so any number typed is a
/// write, even one that happens to equal the primary's.
pub fn committedMixedNumber(typed: []const u8, low: ?f32, high: ?f32) ?f32 {
    const value = parseNumberText(typed) orelse return null;
    var clamped = value;
    if (low) |bound| clamped = @max(clamped, bound);
    if (high) |bound| clamped = @min(clamped, bound);
    return clamped;
}

/// The same for a mixed integer field.
pub fn committedMixedInt(typed: []const u8, low: ?i64, high: ?i64) ?i64 {
    const value = parseIntText(typed) orelse return null;
    var clamped = value;
    if (low) |bound| clamped = @max(clamped, bound);
    if (high) |bound| clamped = @min(clamped, bound);
    return clamped;
}

/// "3 entities'" — what a set edit's caption calls the set
/// ("Set 3 entities' Light.intensity to 2").
pub fn setSubjectText(buffer: []u8, count: usize) []const u8 {
    return std.fmt.bufPrint(buffer, "{d} entities'", .{count}) catch "the selection's";
}

/// **The identity of one field edited across a SET**: the same field of the
/// same set is one edit however many frames a slider drag took, and a
/// different set is a different edit (`fieldEditKey` for one entity).
pub fn fieldEditKeySet(entities: []const Entity, meta: *const ComponentMeta, descriptor: *const FieldDescriptor, lane_index: ?usize) u64 {
    var hasher = std.hash.Fnv1a_64.init();
    for (entities) |entity| hasher.update(std.mem.asBytes(&entity));
    hasher.update("|");
    hasher.update(meta.name);
    hasher.update(".");
    hasher.update(descriptor.name);
    const lane_byte: u8 = if (lane_index) |value| @intCast(@min(value, 3) + 1) else 0;
    hasher.update(&.{lane_byte});
    const key = hasher.final();
    return if (key == 0) 1 else key;
}
