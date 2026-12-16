//! **Cloth ops and frame integration**: bridges `Session.cloths` with the
//! frame loop (`tick`, `syncStopped`) and the `cloth_stats` op.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const cloth = @import("../cloth/cloth.zig");
const log = @import("../util/log.zig").scoped(.ops);

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;

/// Advance every enabled `Cloth` simulation by `dt` seconds while playing.
pub fn tick(session: *Session, dt: f32) void {
    session.cloths.tick(&session.world, &session.animation_library, dt) catch |err| {
        log.warn("cloth tick skipped ({s})", .{@errorName(err)});
    };
}

/// Synchronise stopped-mode cloth previews so garments render at their authored
/// transforms before Play and respond immediately to inspector edits.
pub fn syncStopped(session: *Session) void {
    session.cloths.syncStopped(&session.world, &session.animation_library) catch |err| {
        log.warn("cloth sync skipped ({s})", .{@errorName(err)});
    };
}

/// `cloth_stats`: every active `Cloth` garment's counts, contacts, penetration
/// metrics, fold curvature, and last step milliseconds.
pub fn stats(session: *Session, allocator: Allocator) api.Error!api.ClothStats {
    if (session.play_state != .playing) {
        syncStopped(session);
    } else {
        session.cloths.sync(&session.world, &session.animation_library) catch |err| {
            log.warn("cloth sync skipped ({s})", .{@errorName(err)});
        };
    }
    const raw = session.cloths.stats(&session.world, allocator) catch return error.OutOfMemory;
    defer cloth.Cloths.freeStats(allocator, raw);

    const list = try allocator.alloc(api.ClothStat, raw.len);
    errdefer allocator.free(list);
    var made: usize = 0;
    errdefer for (list[0..made]) |item| allocator.free(item.name);

    for (raw) |item| {
        list[made] = .{
            .entity = item.entity,
            .name = try allocator.dupe(u8, item.name),
            .preset = @tagName(item.preset),
            .layer = item.layer,
            .particles = item.particles,
            .triangles = item.triangles,
            .substeps = item.substeps,
            .body_contacts = item.body_contacts,
            .self_contacts = item.self_contacts,
            .layer_contacts = item.layer_contacts,
            .max_body_penetration = item.max_body_penetration,
            .max_chord_penetration = item.max_chord_penetration,
            .max_self_penetration = item.max_self_penetration,
            .mean_fold_angle = item.mean_fold_angle,
            .last_tick_ms = item.last_tick_ms,
            .ticks = item.ticks,
        };
        made += 1;
    }
    return .{ .cloths = list };
}

/// Free a `ClothStats` result returned by `clothStats`.
pub fn freeClothStats(allocator: Allocator, result: api.ClothStats) void {
    for (result.cloths) |item| allocator.free(item.name);
    allocator.free(result.cloths);
}

/// Vtable adapter for `Ops.clothStats`.
pub fn opClothStats(ctx: *anyopaque, allocator: Allocator) api.Error!api.ClothStats {
    const self: *Session = @ptrCast(@alignCast(ctx));
    return stats(self, allocator);
}
