//! **Posing an active ragdoll** (docs/PHYSICS.md → "Active ragdolls"): the
//! one place a part's pose target is written from a name, shared by the
//! `ragdoll_pose` op (JSON) and `zigame.ragdoll.set_pose` (a Lua table).
//!
//! A target is indexed by the part's place among the root's children, which
//! is how `jolt_ragdolls.zig` drives it, so a name is looked up there. An
//! entry is one number (a hinge's angle in degrees), three numbers (a cone's
//! orientation as degrees about the part's own axes; a hinge takes the
//! first), or an object with `angle`, `degrees` and `strength`; `null` puts
//! the part back to chasing the rest pose. Pure and engine-free: it writes
//! the component's runtime field and nothing else.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const active = @import("active_ragdoll.zig");

const World = world_mod.World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const ActiveRagdoll = components.ActiveRagdoll;
const PoseTarget = components.PoseTarget;

/// What a pose names wrong: no `ActiveRagdoll` on the root, a part it does
/// not have, or an entry that is not an angle, three angles or an object.
pub const Error = error{ NoActiveRagdoll, NoSuchPart, InvalidPose, OutOfMemory };

/// Whether `root` is a ragdoll's root: at least one child carries a `Joint`.
pub fn isRagdollRoot(world: *const World, root: Entity) bool {
    const children = world.getChildren(root) orelse return false;
    for (children) |child| {
        if (world.getComponent(child, components.Joint) != null) return true;
    }
    return false;
}

/// The child index of the part named `name` under `root`, or null.
pub fn partIndex(world: *const World, root: Entity, name: []const u8) ?usize {
    const children = world.getChildren(root) orelse return null;
    for (children, 0..) |child, index| {
        if (index >= components.active_ragdoll_mod.max_parts) break;
        const child_name = world.getName(child) orelse continue;
        if (std.mem.eql(u8, child_name, name)) return index;
    }
    return null;
}

/// Write one part's target (or clear it with `null`).
pub fn setPart(world: *World, root: Entity, name: []const u8, target: ?PoseTarget) Error!void {
    const doll = world.getComponentMut(root, ActiveRagdoll) orelse return error.NoActiveRagdoll;
    const index = partIndex(world, root, name) orelse return error.NoSuchPart;
    doll.pose[index] = target orelse .{};
}

/// A target from three degrees about the part's own axes (a cone's
/// orientation; a hinge reads the first as its angle).
pub fn targetFromDegrees(degrees: [3]f32, strength: f32) PoseTarget {
    return .{
        .angle = degrees[0],
        .orientation = active.orientationFromDegrees(degrees),
        .strength = strength,
        .set = true,
    };
}

/// A hinge's target from one angle.
pub fn targetFromAngle(angle: f32, strength: f32) PoseTarget {
    return .{
        .angle = angle,
        .orientation = active.orientationFromDegrees(.{ angle, 0, 0 }),
        .strength = strength,
        .set = true,
    };
}

/// Apply a JSON object of part name → entry; answers how many parts it set
/// or cleared. Nothing is written until the whole object parsed.
pub fn applyJson(allocator: std.mem.Allocator, world: *World, root: Entity, json: []const u8) Error!u32 {
    if (world.getComponent(root, ActiveRagdoll) == null) return error.NoActiveRagdoll;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch return error.InvalidPose;
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |object| object,
        else => return error.InvalidPose,
    };
    // Check every entry first, so a bad one leaves the pose as it was.
    var entries = object.iterator();
    while (entries.next()) |entry| {
        if (partIndex(world, root, entry.key_ptr.*) == null) return error.NoSuchPart;
        _ = try targetFromValue(entry.value_ptr.*);
    }
    var count: u32 = 0;
    entries = object.iterator();
    while (entries.next()) |entry| {
        try setPart(world, root, entry.key_ptr.*, try targetFromValue(entry.value_ptr.*));
        count += 1;
    }
    return count;
}

fn targetFromValue(value: std.json.Value) Error!?PoseTarget {
    switch (value) {
        .null => return null,
        .integer, .float, .number_string => return targetFromAngle(try number(value), 1),
        .array => |items| {
            if (items.items.len != 3) return error.InvalidPose;
            var degrees: [3]f32 = undefined;
            for (items.items, 0..) |item, lane| degrees[lane] = try number(item);
            return targetFromDegrees(degrees, 1);
        },
        .object => |fields| {
            var strength: f32 = 1;
            if (fields.get("strength")) |field| strength = try number(field);
            if (!std.math.isFinite(strength) or strength < 0 or strength > 4) return error.InvalidPose;
            if (fields.get("degrees")) |field| {
                const items = switch (field) {
                    .array => |array| array,
                    else => return error.InvalidPose,
                };
                if (items.items.len != 3) return error.InvalidPose;
                var degrees: [3]f32 = undefined;
                for (items.items, 0..) |item, lane| degrees[lane] = try number(item);
                return targetFromDegrees(degrees, strength);
            }
            if (fields.get("angle")) |field| return targetFromAngle(try number(field), strength);
            return error.InvalidPose;
        },
        else => return error.InvalidPose,
    }
}

fn number(value: std.json.Value) Error!f32 {
    const wide: f64 = switch (value) {
        .integer => |int| @floatFromInt(int),
        .float => |float| float,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch return error.InvalidPose,
        else => return error.InvalidPose,
    };
    if (!std.math.isFinite(wide) or @abs(wide) > 3600) return error.InvalidPose;
    return @floatCast(wide);
}

test "a pose is written by part name and cleared with null, and a bad entry leaves everything alone" {
    const ragdoll = @import("ragdoll.zig");
    const math = @import("../math/vec.zig");
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const doll = try ragdoll.spawnHumanoid(&world, .{ .at = math.vec3(0, 0, 0) });
    try std.testing.expectError(error.NoActiveRagdoll, setPart(&world, doll.root, "ForearmLeft", targetFromAngle(90, 1)));
    try world.setComponent(doll.root, ActiveRagdoll, .{});
    try std.testing.expectError(error.NoSuchPart, setPart(&world, doll.root, "Tail", targetFromAngle(90, 1)));

    const applied = try applyJson(std.testing.allocator, &world, doll.root,
        \\{"ForearmLeft": 90, "UpperArmLeft": [0, 45, 0], "Head": {"angle": 10, "strength": 0.5}}
    );
    try std.testing.expectEqual(@as(u32, 3), applied);
    const pose = world.getComponent(doll.root, ActiveRagdoll).?.pose;
    // ForearmLeft is child 5, UpperArmLeft child 3, Head child 2 (the
    // humanoid's part order).
    try std.testing.expect(pose[5].set);
    try std.testing.expectEqual(@as(f32, 90), pose[5].angle);
    try std.testing.expect(pose[3].set);
    try std.testing.expect(pose[3].orientation[3] < 1);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), pose[2].strength, 1e-6);
    try std.testing.expect(!pose[0].set);

    // A bad entry: nothing changes, not even the good ones before it.
    try std.testing.expectError(error.InvalidPose, applyJson(std.testing.allocator, &world, doll.root,
        \\{"ForearmRight": 30, "ShinLeft": "bent"}
    ));
    try std.testing.expect(!world.getComponent(doll.root, ActiveRagdoll).?.pose[6].set);
    try std.testing.expectError(error.NoSuchPart, applyJson(std.testing.allocator, &world, doll.root, "{\"Nose\": 1}"));
    try std.testing.expectError(error.InvalidPose, applyJson(std.testing.allocator, &world, doll.root, "[1, 2]"));

    // Null clears.
    _ = try applyJson(std.testing.allocator, &world, doll.root, "{\"ForearmLeft\": null}");
    try std.testing.expect(!world.getComponent(doll.root, ActiveRagdoll).?.pose[5].set);
}
