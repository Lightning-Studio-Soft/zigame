//! `zigame check` for poses (docs/RENDERING.md → "Poses kept as a file" and
//! "Bones turned by hand"): every `assets/**/<model>.poses.json` reads, its
//! model is there and has a skeleton, and each bone it names is one of it; and
//! in a scene, each bone a `PosedBones` turns is on the model its entity draws.
//! A bone that isn't there stays where the clip has it, and nothing on the
//! screen says why.
//!
//! An **error** is a row or a file that does nothing as written; a **warning**
//! is one that does something else than it says.
const std = @import("std");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const project_mod = @import("project.zig");
const asset_path = @import("../assets/asset_path.zig");
const asset_usage = @import("../assets/usage.zig");
const gltf = @import("../assets/gltf.zig");
const layer_names = @import("../animation/layer_names.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const pose_file = @import("../animation/pose_file.zig");
const layer_check = @import("layer_check.zig");

const Allocator = std.mem.Allocator;
const Project = project_mod.Project;
const World = world_mod.World;
const Hint = layer_check.Hint;

/// Check every file of poses in the project. `collector` has
/// `add(severity, path, line, comptime fmt, args)`.
pub fn checkProject(allocator: Allocator, project: *const Project, collector: anytype) error{OutOfMemory}!void {
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    try asset_usage.listFiles(allocator, project, asset_path.assets_dir, pose_file.suffix, &names);
    for (names.items) |path| try checkFile(allocator, project, collector, path);
}

fn checkFile(allocator: Allocator, project: *const Project, collector: anytype, path: []const u8) error{OutOfMemory}!void {
    const text = project.readFile(allocator, path, pose_file.max_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return collector.add(.err, path, null, "cannot read ({s})", .{@errorName(err)}),
    };
    defer allocator.free(text);
    var problem: pose_file.Problem = .{};
    var file = pose_file.parse(allocator, text, &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return collector.add(.err, path, problem.line, "{s}{s}{s}", .{ problem.where(), if (problem.where().len > 0) ": " else "", problem.what }),
    };
    defer file.deinit();
    if (file.unknown) |unknown| try collector.add(.warn, path, unknown.line, "{s} is no key this zigame knows: it is left out (the file has \"poses\", a bone \"turn\" and \"move\")", .{unknown.where});

    const model_path = pose_file.modelOf(path) orelse return;
    if (asset_path.kindOf(model_path) != .gltf) {
        return collector.add(.warn, path, null, "poses go beside their model and are called after it, like assets/hero.glb" ++ pose_file.suffix, .{});
    }
    if (!project.exists(model_path)) return collector.add(.warn, path, null, "there is no {s} for these to be the poses of", .{model_path});
    var loaded: layer_check.Loaded = .{};
    defer loaded.deinit();
    const model = (try loaded.get(allocator, project, model_path)) orelse
        return collector.add(.warn, path, null, "{s} does not read, so its poses were not looked at", .{model_path});
    if (model.skins.len == 0) return collector.add(.err, path, null, "{s} has no skeleton, so there are no bones for these poses to turn", .{model_path});
    for (file.poses) |*pose| {
        const line = pose_file.lineOf(text, pose.name, "");
        if (ownClip(model, pose.name)) {
            try collector.add(.warn, path, line, "\"{s}\" is a clip of {s} too, and that is what plays: give the pose another name", .{ pose.name, model_path });
        }
        if (pose.bones.len == 0) try collector.add(.warn, path, line, "\"{s}\" turns no bone", .{pose.name});
        for (pose.bones) |*bone| {
            const at = pose_file.lineOf(text, pose.name, bone.name);
            if (limb_ik.nodeNamed(model, bone.name)) |node| {
                if (model.nodes[node].isSheared()) try collector.add(.err, path, at, "\"{s}\" turns \"{s}\", which {s} " ++ stays, .{ pose.name, bone.name, model_path });
                continue;
            }
            var hint = Hint.of(layer_names.nearestBone(model, bone.name));
            try collector.add(.err, path, at, "\"{s}\" turns \"{s}\", which {s} does not have{s}", .{ pose.name, bone.name, model_path, hint.text() });
        }
    }
}

/// What is said of a model whose bone nothing turns (`gltf.Node.isSheared`).
const stays = "gives a matrix that shears or is flat: it stays as it is there; write its move, turn and scale instead";

fn ownClip(model: *const gltf.Model, name: []const u8) bool {
    const clip = model.findAnimation(name) orelse return false;
    return clip.source == .model;
}

/// Check the `PosedBones` of every entity in `world`.
pub fn check(allocator: Allocator, collector: anytype, project: *const Project, world: *const World, rel: []const u8) error{OutOfMemory}!void {
    var loaded: layer_check.Loaded = .{};
    defer loaded.deinit();
    for (world.entitiesWith(components.PosedBones)) |entity| {
        const posed = world.getComponent(entity, components.PosedBones) orelse continue;
        if (posed.list().len == 0) continue;
        var buffer: [96]u8 = undefined;
        const label = layer_check.labelOf(world, entity, &buffer);
        const mesh: []const u8 = if (world.getComponent(entity, components.MeshRenderer)) |renderer| renderer.getMesh() else "";
        const path = asset_path.parseRef(mesh).path;
        if (asset_path.kindOf(path) != .gltf) {
            try collector.add(.err, rel, null, "{s}: PosedBones has no skeleton to turn: it goes on the entity whose MeshRenderer draws the character's .glb", .{label});
            continue;
        }
        const model = (try loaded.get(allocator, project, path)) orelse continue;
        for (posed.list(), 1..) |*row, number| {
            if (row.bone_len == 0) {
                try collector.add(.warn, rel, null, "{s}: PosedBones row {d} names no bone", .{ label, number });
                continue;
            }
            if (limb_ik.nodeNamed(model, row.getBone())) |node| {
                if (model.nodes[node].isSheared()) try collector.add(.err, rel, null, "{s}: PosedBones turns \"{s}\", which {s} " ++ stays, .{ label, row.getBone(), path });
                continue;
            }
            var hint = Hint.of(layer_names.nearestBone(model, row.getBone()));
            try collector.add(.err, rel, null, "{s}: PosedBones turns \"{s}\", which {s} does not have{s}", .{ label, row.getBone(), path, hint.text() });
        }
    }
}

test {
    _ = @import("pose_check_tests.zig");
}
