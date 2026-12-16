//! **How big a glTF model is, where the editor's hit tests can see it.**
//!
//! Picking, box select, framing (`F`/`Home`), `End`'s drop-to-surface and a
//! file dropped onto a model all ask the same question — "what space does this
//! entity's mesh take up?" — through pure functions over a `World`
//! (`editor/inspect_drawer.zig`). For a primitive the answer is a constant.
//! For a glTF model it is a measurement of the file, with its import sidecar
//! applied (`scale`, `up_axis`), and only the loader can make it; until this
//! file existed those functions answered with a 0.75 m stand-in sphere around
//! the entity's origin, whatever the model's size or where its origin sat.
//!
//! The measurement travels as a **hidden component**, `MeshBounds`, the way
//! `particles.Pool` does: it is in no registry, so no scene file, schema,
//! inspector, digest or undo step ever sees it, and a Stop or a scene load that
//! rebuilds the world simply drops it until the next `sync`. A host that can
//! measure (the editor's preview, which owns the renderer's asset cache — the
//! same loaded model the picture is drawn from) calls `sync` once a frame; the
//! hit tests read `measured`. A world nobody syncs keeps the stand-in.
//!
//! Core tier: no GPU, no file access. The measuring is a `Lookup` the host
//! supplies.
const std = @import("std");
const gltf = @import("gltf.zig");
const asset_path = @import("asset_path.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;

/// The box a glTF-drawing entity's mesh occupies in the ENTITY's own frame:
/// the file's node transforms and its import sidecar applied, the entity's
/// `Transform` (and its parents') not. Hidden: registered nowhere.
pub const MeshBounds = struct {
    min: [3]f32 = .{ 0, 0, 0 },
    max: [3]f32 = .{ 0, 0, 0 },
    /// False when the file could not be measured (missing, broken, a `#Node`
    /// that names nothing): the hit tests keep their stand-in.
    measured: bool = false,
    /// What this was measured from — the mesh reference and the measurer's
    /// generation. Either changing re-measures; neither changing costs one
    /// hash per entity per `sync`.
    signature: u64 = 0,
};

/// How a host measures one mesh reference (`assets/x.glb`, `assets/x.glb#Node`).
pub const Lookup = struct {
    ctx: *anyopaque,
    boundsFn: *const fn (ctx: *anyopaque, reference: []const u8) ?gltf.Bounds,

    pub fn bounds(self: Lookup, reference: []const u8) ?gltf.Bounds {
        return self.boundsFn(self.ctx, reference);
    }
};

/// The signature of a measurement of `reference` at `generation`.
pub fn signatureOf(reference: []const u8, generation: u32) u64 {
    var hash = std.hash.Wyhash.init(0x6d6f64656c626f78);
    hash.update(reference);
    hash.update(std.mem.asBytes(&generation));
    return hash.final();
}

/// True when a `MeshRenderer.mesh` names a model file rather than a
/// primitive (`cube`) or nothing.
pub fn isModelReference(mesh: []const u8) bool {
    if (mesh.len == 0) return false;
    const ref = asset_path.parseRef(mesh);
    return asset_path.kindOf(ref.path) == .gltf;
}

/// Bring every entity's `MeshBounds` in line with its `MeshRenderer`: measure
/// the ones that draw a model and have not been measured for this reference
/// and `generation` (a host bumps it when a file or a sidecar changes), and
/// drop it from the ones that no longer draw a model. Failing to allocate a
/// component leaves that entity on the stand-in; nothing here fails.
pub fn sync(world: *World, lookup: Lookup, generation: u32) void {
    for (world.entitiesWith(components.MeshRenderer)) |entity| {
        const renderer = world.getComponent(entity, components.MeshRenderer) orelse continue;
        const mesh = renderer.getMesh();
        if (!isModelReference(mesh)) continue;
        const signature = signatureOf(mesh, generation);
        if (world.getComponent(entity, MeshBounds)) |existing| {
            if (existing.signature == signature) continue;
        }
        var measured = MeshBounds{ .signature = signature };
        if (lookup.bounds(mesh)) |box| {
            measured.min = box.min;
            measured.max = box.max;
            measured.measured = true;
        }
        world.setComponent(entity, MeshBounds, measured) catch {};
    }
    // Backwards, because removing from a store moves its last entity into the
    // hole: a forward walk would skip that one.
    const stale = world.entitiesWith(MeshBounds);
    var index = stale.len;
    while (index > 0) {
        index -= 1;
        const entity = stale[index];
        const renderer = world.getComponent(entity, components.MeshRenderer);
        const keeps = if (renderer) |live| isModelReference(live.getMesh()) else false;
        if (!keeps) world.removeComponent(entity, MeshBounds);
    }
}

/// The measured box of `entity`'s model, or null when there is none (not a
/// model, not synced, or not measurable).
pub fn of(world: *const World, entity: Entity) ?*const MeshBounds {
    const found = world.getComponent(entity, MeshBounds) orelse return null;
    return if (found.measured) found else null;
}

test {
    _ = @import("model_bounds_tests.zig");
}
