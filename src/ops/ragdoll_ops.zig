//! **`ragdoll_stats`** (docs/PHYSICS.md → "A character that falls"): every
//! `Ragdoll` of the open scene — what carries it, the body it falls with, how
//! it gets up, how it lies now — and why one can't fall.
const std = @import("std");
const math = @import("../math/vec.zig");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const body_sample = @import("../animation/body_sample.zig");
const rig_mod = @import("../animation/rig.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const body_plan = @import("../physics/body_plan.zig");
const getting_up = @import("../physics/getting_up.zig");

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;

/// One row per `Ragdoll`, in entity order.
pub fn stats(session: *Session, allocator: Allocator) api.Error!api.RagdollStats {
    const arena_state = try api.newArena(allocator);
    errdefer api.freeArena(arena_state);
    const arena = arena_state.allocator();
    const world = &session.world;
    const found = world.entitiesWith(components.Ragdoll);
    const rows = try arena.alloc(api.RagdollStat, found.len);
    for (found, rows) |entity, *row| row.* = try rowOf(session, arena, entity);
    const parts: struct { u32, u32 } = if (session.physics) |simulation| simulation.partCounts() else .{ 0, 0 };
    return .{ .arena = arena_state, .playing = session.play_state != .stopped, .bodies = parts[0], .awake = parts[1], .ragdolls = rows };
}

fn rowOf(session: *Session, arena: Allocator, entity: api.Entity) api.Error!api.RagdollStat {
    const world = &session.world;
    const ragdoll = world.getComponent(entity, components.Ragdoll) orelse return error.NotFound;
    const carrier = components.ragdoll_mod.carrierOf(world, entity);
    var row = api.RagdollStat{
        .entity = entity,
        .name = try arena.dupe(u8, world.getName(entity) orelse ""),
        .carrier = carrier,
        .carrier_name = try arena.dupe(u8, world.getName(carrier) orelse ""),
        .state = @tagName(ragdoll.state),
        .time = ragdoll.time,
        .side = @tagName(ragdoll.side),
        .settled = ragdoll.settled,
        .position = if (ragdoll.state == .animated) null else .{ ragdoll.position[0], ragdoll.position[1], ragdoll.position[2] },
        .model = "",
        .body = try arena.dupe(u8, ragdoll.getBody()),
        .parts = 0,
        .mass = 0,
        .clips = "",
        .problem = "",
    };
    const mesh = body_sample.meshOf(world, entity) orelse {
        row.problem = "it draws no model: a Ragdoll goes on the entity with the skinned MeshRenderer";
        return row;
    };
    row.model = try arena.dupe(u8, mesh);
    const loaded = session.animation_library.get(mesh) orelse {
        row.problem = "its model does not load";
        return row;
    };
    const body = session.animation_library.body(mesh, ragdoll.getBody()) orelse {
        row.problem = try std.fmt.allocPrint(arena, "its model {s}", .{rig_mod.whyNone(&loaded.model)});
        return row;
    };
    const stands = world_matrices.worldOf(world, entity);
    const scale = body_plan.Frame.of(stands).scale;
    row.parts = body.plan.count;
    row.mass = body.mass * body.heavier(ragdoll.mass, scale);
    if (body.fitted) row.body = "" else if (row.body.len == 0) row.body = try std.fmt.allocPrint(arena, "{s}.body.json", .{mesh});
    var clips: std.ArrayList(u8) = .empty;
    for (std.enums.values(components.RagdollSide)) |side| {
        const clip = ragdoll.getClip(side);
        if (clip.len == 0) continue;
        if (clips.items.len > 0) try clips.appendSlice(arena, ", ");
        const missing = if (getting_up.clipNamed(&loaded.model, clip) == null) " (the model has no such clip)" else "";
        try clips.print(arena, "{s} {s}{s}", .{ @tagName(side), clip, missing });
    }
    row.clips = clips.items;
    if (body.unfit(stands)) |why| row.problem = why;
    if (session.physics) |simulation| {
        if (!simulation.canFall()) row.problem = "characters fall in 3D projects only";
        row.no_room = simulation.lacksRoom(entity);
    }
    return row;
}

/// The lines `zigame ragdolls` prints.
pub fn writeText(out: *std.Io.Writer, result: *const api.RagdollStats) std.Io.Writer.Error!void {
    if (result.ragdolls.len == 0) return out.writeAll("no Ragdoll in the scene\n");
    try out.print("{d} character(s) that can fall", .{result.ragdolls.len});
    if (result.bodies > 0) try out.print("; {d} parts in the simulation, {d} moving", .{ result.bodies, result.awake });
    try out.writeAll("\n");
    for (result.ragdolls) |*row| {
        try out.print("  {d} \"{s}\"", .{ row.entity, row.name });
        if (row.carrier != row.entity) try out.print(" on {d} \"{s}\"", .{ row.carrier, row.carrier_name });
        if (row.problem.len > 0) {
            try out.print(": CAN'T FALL, {s}\n", .{row.problem});
            continue;
        }
        try out.print(": {s}", .{row.state});
        if (row.position) |at| {
            try out.print(" for {d:.1} s", .{row.time});
            if (row.settled) try out.print(", then still, on its {s}", .{row.side});
            if (row.no_room) try out.writeAll(", no room to get up");
            try out.print(", pelvis at ({d:.2}, {d:.2}, {d:.2})", .{ at[0], at[1], at[2] });
        }
        try out.print("; {s}, {s}, {d} parts, {d:.1} kg; ", .{ row.model, if (row.body.len > 0) row.body else "a fitted body (zigame body make saves it)", row.parts, row.mass });
        if (row.clips.len > 0) try out.print("gets up by {s}\n", .{row.clips}) else try out.writeAll("gets up without a clip\n");
    }
}

/// Vtable adapter for `Ops.ragdollStats`.
pub fn opRagdollStats(ctx: *anyopaque, allocator: Allocator) api.Error!api.RagdollStats {
    const self: *Session = @ptrCast(@alignCast(ctx));
    return stats(self, allocator);
}

test {
    _ = @import("ragdoll_ops_tests.zig");
}
