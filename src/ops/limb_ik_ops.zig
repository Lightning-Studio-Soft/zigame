//! **Limb IK ops** (docs/RENDERING.md → "Limb IK"): the `limb_stats` op, every
//! `LimbIk` limb of the live world with what the last tick measured — its
//! goal, its reach, its contact's drift and its palm's angle to the surface.
//! The tick itself is `animation.tickWith`'s (`animation/limb_ik_tick.zig`).
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;

/// `limb_stats`: one row per limb, in entity order. Stopped, the limbs are
/// listed as the scene has them, with nothing measured.
pub fn stats(session: *Session, allocator: Allocator) api.Error!api.LimbStats {
    const world = &session.world;
    var count: usize = 0;
    for (world.entitiesWith(components.LimbIk)) |entity| {
        const ik = world.getComponent(entity, components.LimbIk) orelse continue;
        count += ik.list().len;
    }
    const list = try allocator.alloc(api.LimbStat, count);
    errdefer allocator.free(list);
    var made: usize = 0;
    errdefer for (list[0..made]) |item| freeStrings(allocator, item);
    const playing = session.play_state != .stopped;
    for (world.entitiesWith(components.LimbIk)) |entity| {
        const ik = world.getComponent(entity, components.LimbIk) orelse continue;
        const name = world.getName(entity) orelse "";
        for (ik.list()) |*limb| {
            const name_copy = try allocator.dupe(u8, name);
            errdefer allocator.free(name_copy);
            const limb_copy = try allocator.dupe(u8, limb.getName());
            errdefer allocator.free(limb_copy);
            const bone_copy = try allocator.dupe(u8, limb.getBone());
            const measured = playing and !limb.missing;
            list[made] = .{
                .entity = entity,
                .name = name_copy,
                .limb = limb_copy,
                .bone = bone_copy,
                .mode = @tagName(limb.mode),
                .target = lanes(limb.target),
                .goal = lanes(limb.goal),
                .planted = limb.planted,
                .stepping = limb.stepping(),
                .shown = limb.shown,
                .reach = limb.reach_ratio,
                .gap = limb.gap,
                .drift_mm = limb.drift * 1000,
                .palm = if (measured and limb.palm >= 0) limb.palm else null,
                .surface = if (measured and !std.math.isNan(limb.surface)) limb.surface else null,
                .touching = limb.touching,
                .found = limb.found,
                .missing = limb.missing,
            };
            made += 1;
        }
    }
    return .{ .playing = playing, .limbs = list[0..made] };
}

fn lanes(value: @Vector(4, f32)) [3]f32 {
    return .{ value[0], value[1], value[2] };
}

fn freeStrings(allocator: Allocator, item: api.LimbStat) void {
    allocator.free(item.name);
    allocator.free(item.limb);
    allocator.free(item.bone);
}

/// Free a `LimbStats` result returned by `limbStats`.
pub fn freeLimbStats(allocator: Allocator, result: api.LimbStats) void {
    for (result.limbs) |item| freeStrings(allocator, item);
    allocator.free(result.limbs);
}

/// Vtable adapter for `Ops.limbStats`.
pub fn opLimbStats(ctx: *anyopaque, allocator: Allocator) api.Error!api.LimbStats {
    const self: *Session = @ptrCast(@alignCast(ctx));
    return stats(self, allocator);
}
