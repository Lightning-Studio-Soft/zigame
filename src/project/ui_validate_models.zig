//! **What a 3D model on a screen gets wrong** (docs/UI.md -> "A 3D model on a screen"):
//! nothing to show, a file or somebody of the game that is not there, a clip the model does
//! not have. `ui_validate_rules.zig` asks for every screen file.
const std = @import("std");
const sparse_set = @import("../ecs/sparse_set.zig");
const asset_path = @import("../assets/asset_path.zig");
const components = @import("../components/mod.zig");
const gltf = @import("../assets/gltf.zig");
const bindings = @import("../ui/bindings.zig");
const words = @import("../ui/words.zig");
const rules = @import("ui_validate_rules.zig");
const tip_rules = @import("ui_validate_tips.zig");
const value_rules = @import("ui_validate_values.zig");

const Entity = sparse_set.Entity;
const Judge = rules.Judge;
const Error = error{OutOfMemory};
const ModelView = components.ModelView;

/// The most clips a message names.
const max_told = 12;

pub fn check(judge: *Judge) Error!void {
    const views = judge.screen.entitiesWith(ModelView);
    for (views) |entity| {
        const view = judge.screen.getComponent(entity, ModelView).?;
        const who = judge.nameOf(entity, "a ModelView");
        if (view.model_len == 0 and view.entity_len == 0) {
            try judge.warn("{s} shows nothing: \"model\" is a file, like assets/models/sword.glb, and \"entity\" is somebody of the game by their name", .{who});
        }
        if (view.model_len != 0 and view.entity_len != 0) {
            try judge.warn("{s} names a model and an entity, and only the entity is shown: leave one of them out", .{who});
        }
        try judge.checkEach(who, .model, view.getModel(), entity);
        try judge.checkLines(who, &.{ view.getEntity(), view.getClip() }, entity);
        if (view.entity_len != 0 and !words.hasValues(view.getEntity())) try checkSomebody(judge, who, view);
        if (view.turnable and !tip_rules.isPointedAt(judge)) {
            try judge.warn("{s} is turnable, and its screen takes no input (interactive is none and captures_input is off)", .{who});
        }
        try value_rules.checkBind(judge, who, view.getBind(), .number, entity);
    }
    for (views, 0..) |entity, index| {
        const file = (try fileOf(judge, entity)) orelse continue;
        // Each file is read once, for all who show it.
        for (views[0..index]) |before| {
            if (std.mem.eql(u8, (try fileOf(judge, before)) orelse continue, file)) break;
        } else try checkFile(judge, file, views[index..]);
    }
}

/// The file a widget shows, when it is the same for everybody who looks.
fn fileOf(judge: *Judge, entity: Entity) Error!?[]const u8 {
    const view = judge.screen.getComponent(entity, ModelView).?;
    const name = view.getModel();
    if (name.len == 0 or view.entity_len != 0 or words.hasValues(name) or components.mesh_renderer_mod.isPrimitiveMesh(name)) return null;
    const named = asset_path.parseRef(name).path;
    // What is no model's file is told as it is written.
    if (asset_path.kindOf(named) != .gltf) return named;
    var buffer: [asset_path.max_path_len]u8 = undefined;
    return try judge.arena.dupe(u8, asset_path.normalize(&buffer, named) orelse named);
}

/// A file that is shown: it is there, it is a model, and it has the node and the clip that
/// each of `views` asks for.
fn checkFile(judge: *Judge, file: []const u8, views: []const Entity) Error!void {
    var read: ?gltf.Model = null;
    defer if (read) |*model| model.deinit();
    var diag = gltf.Diag{};
    var why: []const u8 = "";
    if (asset_path.kindOf(file) != .gltf) {
        why = "is no model: that is a .glb or a .gltf file, or one of cube, sphere, plane, cylinder, cone and torus";
    } else if (asset_path.escapesProject(file) or !judge.project.exists(file)) {
        why = "is not in the project";
    } else if (judge.project.resolve(judge.arena, file)) |absolute| {
        if (gltf.loadFile(judge.allocator, absolute, &diag)) |model| {
            read = model;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => why = try std.fmt.allocPrint(judge.arena, "cannot be read: {s}", .{if (diag.message().len != 0) diag.message() else @errorName(err)}),
        }
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathEscapesProject => why = "is not in the project",
    }
    for (views) |entity| {
        const of_this = (try fileOf(judge, entity)) orelse continue;
        if (!std.mem.eql(u8, of_this, file)) continue;
        const view = judge.screen.getComponent(entity, ModelView).?;
        const who = judge.nameOf(entity, "a ModelView");
        const model = if (read) |*found| found else {
            try judge.fail("{s} shows \"{s}\", which {s}", .{ who, file, why });
            continue;
        };
        if (asset_path.parseRef(view.getModel()).fragment) |node| {
            if (!model.hasPrimitiveNamed(node)) try judge.fail("{s} shows \"{s}\", and {s} has no node called \"{s}\"", .{ who, view.getModel(), file, node });
        }
        const clip = view.getClip();
        if (clip.len == 0 or words.hasValues(clip) or model.findAnimation(clip) != null) continue;
        try judge.warn("{s} plays \"{s}\", and {s} has no clip called that{s}: it stands still", .{ who, clip, file, try clipsOf(judge, model) });
    }
}

/// ` (it has Idle and Walk)`, or that there is none.
fn clipsOf(judge: *Judge, model: *const gltf.Model) Error![]const u8 {
    if (model.animations.len == 0) return ", nor any other";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(judge.arena, " (it has ");
    const told = @min(model.animations.len, max_told);
    for (model.animations[0..told], 0..) |*clip, index| {
        try out.print(judge.arena, "{s}{s}", .{ if (index == 0) "" else ", ", clip.name });
    }
    if (told < model.animations.len) try out.print(judge.arena, " and {d} more", .{model.animations.len - told});
    try out.append(judge.arena, ')');
    return out.items;
}

/// Somebody of the game: in the open scene with something to see, or in another scene or a
/// script's hands.
fn checkSomebody(judge: *Judge, who: []const u8, view: *const ModelView) Error!void {
    const name = view.getEntity();
    const entity = bindings.findByName(judge.game, name) orelse {
        if (try judge.isSpokenOf(name)) return;
        return judge.warn("{s} shows the entity \"{s}\", and no scene or script has one called that", .{ who, name });
    };
    if (!drawsSomething(judge, entity, 0)) {
        try judge.warn("{s} shows the entity \"{s}\", which has no MeshRenderer, nor has anything under it, so there is nothing to see", .{ who, name });
    }
}

fn drawsSomething(judge: *const Judge, entity: Entity, depth: usize) bool {
    if (judge.game.hasComponent(entity, components.MeshRenderer)) return true;
    if (depth == 16) return false;
    for (judge.game.getChildren(entity) orelse &.{}) |child| if (drawsSomething(judge, child, depth + 1)) return true;
    return false;
}

test {
    _ = @import("ui_validate_models_tests.zig");
}
