//! `zigame check` for `LimbIk` (docs/RENDERING.md → "Limb IK"): every bone a
//! limb, its fingers, its body and its look are written with, asked of the
//! model that has to have it. A hand that names no real bone stays where the
//! clip has it, and does not say why.
//!
//! An **error** is a limb that moves nothing as written (its end bone is not
//! in the model, or has fewer bones above it than it bends); a **warning** is
//! one that moves, but not as it reads (an unknown finger, body or look bone,
//! two limbs of one name or one bone, a look with no bones to turn, joint
//! limits on an arm). An unknown name comes with the nearest real one.
//!
//! Called from `validate.zig`'s scene pass with its collector. A model that
//! will not load is the mesh check's to report.
const std = @import("std");
const components = @import("../components/mod.zig");
const limb_ik_component = @import("../components/limb_ik.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const project_mod = @import("project.zig");
const asset_path = @import("../assets/asset_path.zig");
const gltf = @import("../assets/gltf.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const layer_names = @import("../animation/layer_names.zig");
const layer_check = @import("layer_check.zig");

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Limb = components.LimbIkLimb;
const Hint = layer_check.Hint;

/// Check the limbs of every entity in `world`. `collector` has
/// `add(severity, path, line, comptime fmt, args)`.
pub fn check(allocator: Allocator, collector: anytype, project: *const project_mod.Project, world: *const World, rel: []const u8) error{OutOfMemory}!void {
    var loaded: layer_check.Loaded = .{};
    defer loaded.deinit();
    for (world.entitiesWith(components.LimbIk)) |entity| {
        const ik = world.getComponent(entity, components.LimbIk) orelse continue;
        const looks = ik.look_weight > 0 or ik.look_entity != sparse_set.null_entity;
        if (ik.list().len == 0 and ik.look_bones_len == 0 and !looks) continue;
        var buffer: [96]u8 = undefined;
        const label = layer_check.labelOf(world, entity, &buffer);
        const mesh: []const u8 = if (world.getComponent(entity, components.MeshRenderer)) |renderer| renderer.getMesh() else "";
        const path = asset_path.parseRef(mesh).path;
        if (asset_path.kindOf(path) != .gltf) {
            try collector.add(.warn, rel, null, "{s}: LimbIk has no skeleton to bend: it goes on the entity whose MeshRenderer draws the character's .glb", .{label});
            continue;
        }
        const model = (try loaded.get(allocator, project, path)) orelse continue;
        for (ik.list(), 0..) |*limb, index| {
            var who_buffer: [64]u8 = undefined;
            const who = limbLabel(&who_buffer, limb, index);
            for (ik.list()[0..index]) |*earlier| {
                if (limb.name_len > 0 and std.mem.eql(u8, earlier.getName(), limb.getName())) {
                    try collector.add(.warn, rel, null, "{s}: LimbIk has two limbs called \"{s}\"; a script finds the first", .{ label, limb.getName() });
                    break;
                }
                if (limb.bone_len > 0 and std.mem.eql(u8, earlier.getBone(), limb.getBone())) {
                    try collector.add(.warn, rel, null, "{s}: LimbIk bends \"{s}\" twice; the later limb wins", .{ label, limb.getBone() });
                    break;
                }
            }
            try checkLimb(collector, model, limb, rel, label, who, path);
        }
        if (ik.body_len > 0 and limb_ik.nodeNamed(model, ik.getBody()) == null) {
            var hint = Hint.of(layer_names.nearestBone(model, ik.getBody()));
            try collector.add(.warn, rel, null, "{s}: LimbIk moves the body by \"{s}\", which {s} does not have{s}; the body stays where the clip has it", .{ label, ik.getBody(), path, hint.text() });
        }
        var names = limb_ik_component.LookBones.init(ik.getLookBones());
        while (names.next()) |named| {
            if (limb_ik.nodeNamed(model, named.name) != null) continue;
            var hint = Hint.of(layer_names.nearestBone(model, named.name));
            try collector.add(.warn, rel, null, "{s}: LimbIk looks with the bone \"{s}\", which {s} does not have{s}", .{ label, named.name, path, hint.text() });
        }
        if (looks and ik.look_bones_len == 0) {
            try collector.add(.warn, rel, null, "{s}: LimbIk looks at something with no look_bones to turn (\"Neck 30, Head 50, LeftEye 25, RightEye 25\")", .{label});
        }
    }
}

fn checkLimb(collector: anytype, model: *const gltf.Model, limb: *const Limb, rel: []const u8, label: []const u8, who: []const u8, path: []const u8) error{OutOfMemory}!void {
    if (limb.bone_len == 0) {
        try collector.add(.err, rel, null, "{s}: limb {s} names no bone; it does nothing", .{ label, who });
        return;
    }
    const end = limb_ik.nodeNamed(model, limb.getBone()) orelse {
        var hint = Hint.of(layer_names.nearestBone(model, limb.getBone()));
        try collector.add(.err, rel, null, "{s}: limb {s} ends at the bone \"{s}\", which {s} does not have{s}; the limb does nothing", .{ label, who, limb.getBone(), path, hint.text() });
        return;
    };
    var chain: [limb_ik.max_bends + 1]u32 = undefined;
    if (limb_ik.chainOf(model, end, limb.bends, &chain) == null) {
        try collector.add(.err, rel, null, "{s}: limb {s} bends {d} bones above \"{s}\", which has fewer in {s}; the limb does nothing", .{ label, who, limb.bends, limb.getBone(), path });
    }
    if (limb.limits and limb.bends <= 2) {
        try collector.add(.warn, rel, null, "{s}: limb {s} bends {d} bone{s}, which `limits` does nothing for: an elbow or a knee is a hinge by itself, and `limits` is for a chain of 3 or more", .{ label, who, limb.bends, if (limb.bends == 1) "" else "s" });
    }
    var fingers = limb_ik_component.FingerNames.init(limb.getFingers());
    var count: usize = 0;
    while (fingers.next()) |finger| {
        count += 1;
        if (count > limb_ik.max_fingers) {
            try collector.add(.warn, rel, null, "{s}: limb {s} names more than {d} fingers; the rest do not close", .{ label, who, limb_ik.max_fingers });
            break;
        }
        if (limb_ik.nodeNamed(model, finger) != null) continue;
        var hint = Hint.of(layer_names.nearestBone(model, finger));
        try collector.add(.warn, rel, null, "{s}: limb {s} closes the finger \"{s}\", which {s} does not have{s}", .{ label, who, finger, path, hint.text() });
    }
}

/// `"LeftHand"`, or `2` (counted from 1, as scripts do) for one with no name.
fn limbLabel(buffer: []u8, limb: *const Limb, index: usize) []const u8 {
    if (limb.name_len > 0) return std.fmt.bufPrint(buffer, "\"{s}\"", .{limb.getName()}) catch "?";
    return std.fmt.bufPrint(buffer, "{d}", .{index + 1}) catch "?";
}

test {
    _ = @import("limb_check_tests.zig");
}
