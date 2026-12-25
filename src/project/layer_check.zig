//! `zigame check` for `AnimationLayers` (docs/RENDERING.md → "Animation" →
//! "Layers"): every name a layer is written with, asked of the model that has
//! to have it. A layer that names nothing real does nothing, and a still arm
//! does not say why.
//!
//! An **error** is a layer that moves nothing as written (its clip is neither
//! a clip nor a tree, or none of its bones is in the model); a **warning** is
//! one that plays, but not as it reads (one bone of several unknown, an
//! unknown reference, a clip that drives none of the bones, two layers of one
//! name). An unknown name comes with the nearest real one.
//!
//! Called from `validate.zig`'s scene pass with its collector. A model that
//! will not load is the mesh check's to report.
const std = @import("std");
const components = @import("../components/mod.zig");
const animation_layers = @import("../components/animation_layers.zig");
const world_mod = @import("../ecs/world.zig");
const project_mod = @import("project.zig");
const asset_path = @import("../assets/asset_path.zig");
const gltf = @import("../assets/gltf.zig");
const layers_mod = @import("../animation/layers.zig");
const kept_clips = @import("../animation/kept_clips.zig");
const layer_names = @import("../animation/layer_names.zig");

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Entity = world_mod.Entity;
const Layer = components.AnimationLayer;

/// Check the layers of every entity in `world`. `collector` has
/// `add(severity, path, line, comptime fmt, args)`.
pub fn check(allocator: Allocator, collector: anytype, project: *const project_mod.Project, world: *const World, rel: []const u8) error{OutOfMemory}!void {
    // Characters of one model usually stand together: the last file is kept.
    var loaded: Loaded = .{};
    defer loaded.deinit();
    for (world.entitiesWith(components.AnimationLayers)) |entity| {
        const stack = world.getComponent(entity, components.AnimationLayers) orelse continue;
        if (stack.list().len == 0) continue;
        var buffer: [96]u8 = undefined;
        const label = labelOf(world, entity, &buffer);
        const mesh: []const u8 = if (world.getComponent(entity, components.MeshRenderer)) |renderer| renderer.getMesh() else "";
        const path = asset_path.parseRef(mesh).path;
        if (asset_path.kindOf(path) != .gltf) {
            try collector.add(.warn, rel, null, "{s}: AnimationLayers has no skeleton to move: it goes on the entity whose MeshRenderer draws the character's .glb", .{label});
            continue;
        }
        const model = (try loaded.get(allocator, project, path)) orelse continue;
        for (stack.list(), 0..) |*layer, index| {
            var who_buffer: [64]u8 = undefined;
            const where = Where{ .rel = rel, .label = label, .layer = layerLabel(&who_buffer, layer, index), .path = path };
            for (stack.list()[0..index]) |*earlier| {
                if (layer.name_len == 0 or !std.mem.eql(u8, earlier.getName(), layer.getName())) continue;
                try collector.add(.warn, rel, null, "{s}: AnimationLayers has two layers called \"{s}\"; a script finds the first", .{ label, layer.getName() });
                break;
            }
            try checkLayer(allocator, collector, world, entity, model, layer, where);
        }
    }
}

/// Where a finding is, for its message.
const Where = struct { rel: []const u8, label: []const u8, layer: []const u8, path: []const u8 };

fn checkLayer(allocator: Allocator, collector: anytype, world: *const World, entity: Entity, model: *const gltf.Model, layer: *const Layer, where: Where) error{OutOfMemory}!void {
    const name = layer.getClip();
    const known = name.len == 0 or layer_names.plays(world, entity, model, name);
    if (!known) {
        var hint = Hint.of(layer_names.nearestClip(model, name));
        try collector.add(.err, where.rel, null, "{s}: layer {s} plays \"{s}\", which is no clip of {s} and no BlendTree on this entity or a child of it{s}; the layer does nothing", .{ where.label, where.layer, name, where.path, hint.text() });
    }
    if (layer.mode == .additive and layer.reference_len > 0 and model.findAnimation(layer.getReference()) == null) {
        var hint = Hint.of(layer_names.nearestClip(model, layer.getReference()));
        try collector.add(.warn, where.rel, null, "{s}: layer {s} measures from \"{s}\", which is no clip of {s}{s}; it measures from its own first frame", .{ where.label, where.layer, layer.getReference(), where.path, hint.text() });
    }

    const moves = try allocator.alloc(bool, model.nodes.len);
    defer allocator.free(moves);
    const moves_any = try layers_mod.bonesOf(allocator, model, layer.getBones(), moves);
    var names = animation_layers.BoneNames.init(layer.getBones());
    while (names.next()) |named| {
        if (layer_names.hasBone(model, named.name)) continue;
        var hint = Hint.of(layer_names.nearestBone(model, named.name));
        if (moves_any) {
            try collector.add(.warn, where.rel, null, "{s}: layer {s} names the bone \"{s}\", which {s} does not have{s}", .{ where.label, where.layer, named.name, where.path, hint.text() });
        } else {
            try collector.add(.err, where.rel, null, "{s}: layer {s} names the bone \"{s}\", which {s} does not have{s}; the layer moves nothing", .{ where.label, where.layer, named.name, where.path, hint.text() });
        }
    }
    if (!moves_any) return;
    const clip = model.findAnimation(name) orelse return;
    for (clip.channels) |channel| {
        if (channel.node < moves.len and moves[channel.node]) return;
    }
    try collector.add(.warn, where.rel, null, "{s}: layer {s} plays \"{s}\", which moves none of its bones (\"{s}\"); nothing of it shows", .{ where.label, where.layer, name, layer.getBones() });
}

/// `, did you mean "Spine"?` in a message's middle, or nothing.
pub const Hint = struct {
    buffer: [128]u8 = undefined,
    length: usize = 0,

    /// The hint for `nearest` (nothing for null).
    pub fn of(nearest: ?[]const u8) Hint {
        var hint: Hint = .{};
        const name = nearest orelse return hint;
        const written = std.fmt.bufPrint(&hint.buffer, " (did you mean \"{s}\"?)", .{name}) catch return hint;
        hint.length = written.len;
        return hint;
    }

    /// The words to put in the message.
    pub fn text(self: *const Hint) []const u8 {
        return self.buffer[0..self.length];
    }
};

/// The model of the last path asked for (the state machines' check reads
/// models through it too).
pub const Loaded = struct {
    path_buffer: [asset_path.max_path_len]u8 = undefined,
    path_length: usize = 0,
    model: ?gltf.Model = null,

    /// The model at `path`, loaded if it is not the last one; null when it will not load.
    pub fn get(self: *Loaded, allocator: Allocator, project: *const project_mod.Project, path: []const u8) error{OutOfMemory}!?*const gltf.Model {
        if (path.len > self.path_buffer.len) return null;
        if (!std.mem.eql(u8, self.path_buffer[0..self.path_length], path)) {
            self.deinit();
            @memcpy(self.path_buffer[0..path.len], path);
            self.path_length = path.len;
            self.model = try load(allocator, project, path);
        }
        return if (self.model) |*model| model else null;
    }

    fn load(allocator: Allocator, project: *const project_mod.Project, path: []const u8) error{OutOfMemory}!?gltf.Model {
        if (asset_path.escapesProject(path) or !project.exists(path)) return null;
        const absolute = project.resolve(allocator, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.PathEscapesProject => return null,
        };
        defer allocator.free(absolute);
        var model = gltf.loadFile(allocator, absolute, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        errdefer model.deinit();
        try kept_clips.addTo(.disk, allocator, absolute, path, &model);
        return model;
    }

    /// Let the model go.
    pub fn deinit(self: *Loaded) void {
        if (self.model) |*model| model.deinit();
        self.model = null;
        self.path_length = 0;
    }
};

/// `"Arms"`, or `2` (counted from 1, as scripts do) for one with no name.
fn layerLabel(buffer: []u8, layer: *const Layer, index: usize) []const u8 {
    if (layer.name_len > 0) return std.fmt.bufPrint(buffer, "\"{s}\"", .{layer.getName()}) catch "?";
    return std.fmt.bufPrint(buffer, "{d}", .{index + 1}) catch "?";
}

/// `"Name" (id 3)`, or `entity 3` for one with no name: who a message is about.
pub fn labelOf(world: *const World, entity: Entity, buffer: []u8) []const u8 {
    if (world.getName(entity)) |name| {
        return std.fmt.bufPrint(buffer, "\"{s}\" (id {d})", .{ name, entity }) catch "entity";
    }
    return std.fmt.bufPrint(buffer, "entity {d}", .{entity}) catch "entity";
}

test {
    _ = @import("layer_check_tests.zig");
}
