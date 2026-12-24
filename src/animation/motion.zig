//! What an entity's skeleton is doing this frame, as data: a **recipe** of
//! weighted clip samples (docs/RENDERING.md → "Animation"). The renderer and
//! the simulation both build one from the same components and evaluate it
//! the same way, so what root motion moves and what the screen shows cannot
//! drift apart.
//!
//! A recipe is plain bytes — an `extern struct` with every unused layer
//! zeroed — so two entities in the same state produce byte-equal recipes, and
//! the renderer's pose cache (`gpu/world_renderer.zig`) can key on them.
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const pose_mod = @import("pose.zig");
const animator = @import("animator.zig");
const components = @import("../components/mod.zig");
const blend = @import("blend.zig");
const root_motion = @import("root_motion.zig");
const foot_ik = @import("foot_ik.zig");
const layers_mod = @import("layers.zig");

const Allocator = std.mem.Allocator;
const Mat = math.Mat;
const Pose = pose_mod.Pose;

/// Most clip samples one recipe blends: a cross-fade between two blend trees
/// of eight motions each.
pub const max_layers = 16;

/// One clip sampled at one time, weighted.
pub const Layer = extern struct {
    /// Index into `model.animations`.
    clip: u32 = 0,
    /// Seconds into the clip, already wrapped or clamped to its duration.
    time: f32 = 0,
    weight: f32 = 0,
};

/// `Recipe.root` when root motion is off.
pub const no_root: u32 = std.math.maxInt(u32);

pub const Recipe = extern struct {
    layers: [max_layers]Layer = @splat(.{}),
    count: u32 = 0,
    /// The root joint whose horizontal travel the pose takes out (root
    /// motion moves the entity instead — `root_motion.zig`), or `no_root`.
    root: u32 = no_root,

    /// The layers in use.
    pub fn slice(self: *const Recipe) []const Layer {
        return self.layers[0..self.count];
    }

    /// Add a layer; past `max_layers` (never, with the component limits) the
    /// rest are dropped.
    pub fn add(self: *Recipe, layer: Layer) void {
        if (self.count >= max_layers) return;
        self.layers[self.count] = layer;
        self.count += 1;
    }

    /// Byte equality — the pose cache's comparison.
    pub fn eql(self: *const Recipe, other: *const Recipe) bool {
        return std.mem.eql(u8, std.mem.asBytes(self), std.mem.asBytes(other));
    }

    /// A 64-bit digest of the bytes, for hashing.
    pub fn digest(self: *const Recipe) u64 {
        return std.hash.Wyhash.hash(0x5EED_A11A, std.mem.asBytes(self));
    }
};

comptime {
    // Plain bytes, no padding: the cache compares recipes with `std.mem.eql`.
    std.debug.assert(@sizeOf(Layer) == 12);
    std.debug.assert(@sizeOf(Recipe) == max_layers * 12 + 8);
}

/// `time` wrapped into `[0, duration)` when looping, clamped to
/// `[0, duration]` otherwise — the one place the rule lives.
pub fn clipTime(clip: *const gltf.Animation, time: f32, loop: bool) f32 {
    if (!(clip.duration > 0)) return 0;
    if (loop) return @mod(time, clip.duration);
    return std.math.clamp(time, 0, clip.duration);
}

/// Stepped animation (docs/RENDERING.md → "Presentation"): `time` held at the
/// last whole step of `step_fps` steps per second — "on twos" is 12 of a
/// 24 fps clip — so the pose changes `step_fps` times a second while the
/// clip's own clock (and root motion, and a cross-fade) keeps running
/// smoothly. `step_fps` at or below 0 (or not finite) leaves `time` alone.
/// Because the recipe is the renderer's pose-cache key, a stepped clip also
/// evaluates its skin only when the step changes.
pub fn steppedTime(time: f32, step_fps: f32) f32 {
    if (!(step_fps > 0) or !std.math.isFinite(step_fps) or !std.math.isFinite(time)) return time;
    return @floor(time * step_fps) / step_fps;
}

/// The index of `clip` in `model.animations`.
pub fn indexOf(model: *const gltf.Model, clip: *const gltf.Animation) u32 {
    return @intCast((@intFromPtr(clip) - @intFromPtr(model.animations.ptr)) / @sizeOf(gltf.Animation));
}

/// The recipe an `Animator` asks for on `model`, or null when it plays
/// nothing (no clip or tree of that name — the mesh then draws at rest).
///
/// `Animator.clip` names a **motion**: a clip in the file, or the entity's
/// `BlendTree` when it matches the tree's `name` — every weighted motion of
/// the tree becomes a layer (`addTree`). A running cross-fade
/// (`Animator.getFromClip`, kept by `animation.tick`) puts the motion fading
/// out first, weighted `1 - fadeWeight()`, and the one fading in after it,
/// weighted `fadeWeight()`; a motion fading out that the file does not have
/// adds nothing, and the new one plays alone.
pub fn recipeFor(model: *const gltf.Model, state: *const components.Animator, tree: ?*const components.BlendTree) ?Recipe {
    var recipe = Recipe{};
    const fade_in = state.fadeWeight();
    if (fade_in < 1) addMotion(&recipe, model, state.getFromClip(), steppedTime(state.from_time, state.step_fps), state.from_loop, tree, 1 - fade_in);
    const fading = recipe.count > 0;
    const before = recipe.count;
    addMotion(&recipe, model, state.getClip(), steppedTime(state.time, state.step_fps), state.loop, tree, if (fading) fade_in else 1);
    // The target plays nothing: rest pose, whatever was fading out.
    if (recipe.count == before) return null;
    if (state.root_motion) {
        if (root_motion.rootJoint(model)) |root| recipe.root = root;
    }
    return recipe;
}

/// Whether `name` is the tree's name (and so plays the tree, not a clip).
pub fn isTree(tree: ?*const components.BlendTree, name: []const u8) bool {
    const blend_tree = tree orelse return false;
    return name.len > 0 and std.mem.eql(u8, name, blend_tree.getName());
}

/// Add what `name` plays at `time` to `recipe`, weighted `weight`: `tree`'s
/// motions when it names the tree, else the clip. Nothing when the model has
/// neither.
pub fn addMotion(recipe: *Recipe, model: *const gltf.Model, name: []const u8, time: f32, loop: bool, tree: ?*const components.BlendTree, weight: f32) void {
    if (isTree(tree, name)) return addTree(recipe, model, tree.?, time, weight);
    const clip = model.findAnimation(name) orelse return;
    recipe.add(.{ .clip = indexOf(model, clip), .time = clipTime(clip, time, loop), .weight = weight });
}

/// The tree's motions as layers: each weighted by `blend.weights` (shared out
/// again over the motions whose clips the file has), sampled on the shared
/// cycle (`sync`: `phase` of each clip's own length) or on its own time
/// (`time * speed`, looping).
fn addTree(recipe: *Recipe, model: *const gltf.Model, tree: *const components.BlendTree, time: f32, weight: f32) void {
    var weights: [components.blend_tree_mod.max_motions]f32 = undefined;
    blend.weights(tree, &weights);
    const motions = tree.list();
    var present: f32 = 0;
    for (motions, 0..) |motion, index| {
        if (weights[index] > 0 and model.findAnimation(motion.getClip()) != null) present += weights[index];
    }
    if (!(present > 0)) return;
    for (motions, 0..) |motion, index| {
        if (!(weights[index] > 0)) continue;
        const clip = model.findAnimation(motion.getClip()) orelse continue;
        const clip_time = if (tree.sync)
            std.math.clamp(tree.phase, 0, 1) * clip.duration
        else
            clipTime(clip, time * motion.speed, true);
        recipe.add(.{ .clip = indexOf(model, clip), .time = clip_time, .weight = weight * weights[index] / present });
    }
}

/// The pose a recipe describes: the first layer sampled over the rest pose,
/// each further layer blended in with its share of the weight so far. One
/// layer is exactly `animator.evaluateLocals`'s pose. Caller `deinit`s.
pub fn evaluatePose(allocator: Allocator, model: *const gltf.Model, recipe: *const Recipe) !Pose {
    var pose = try Pose.initRest(allocator, model);
    errdefer pose.deinit(allocator);
    const layers = recipe.slice();
    if (layers.len == 0) return pose;
    sampleLayer(&pose, model, recipe, layers[0]);
    if (layers.len == 1) return pose;

    var scratch = try Pose.initRest(allocator, model);
    defer scratch.deinit(allocator);
    var total = layers[0].weight;
    for (layers[1..]) |layer| {
        if (!(layer.weight > 0)) continue;
        total += layer.weight;
        scratch.reset(model);
        sampleLayer(&scratch, model, recipe, layer);
        pose.blendToward(&scratch, layer.weight / total);
    }
    return pose;
}

/// One layer into `pose`, with the clip's horizontal root travel taken out
/// when the recipe has root motion (each clip's own travel, before the blend,
/// so a blend of two gaits keeps the hips over the entity too).
fn sampleLayer(pose: *Pose, model: *const gltf.Model, recipe: *const Recipe, layer: Layer) void {
    const clip = &model.animations[layer.clip];
    pose.sample(clip, layer.time);
    if (recipe.root != no_root and pose.follows(clip, recipe.root)) root_motion.strip(pose.translations, model, clip, recipe.root, layer.time);
}

/// The joint matrices of `skin` for `recipe` — `animator.evaluateSkin`'s
/// three steps with the recipe's pose as step one. Caller frees.
pub fn evaluateSkin(allocator: Allocator, model: *const gltf.Model, recipe: *const Recipe, skin: *const gltf.Skin) ![]Mat {
    return evaluateSkinWithIk(allocator, model, recipe, skin, null);
}

/// The model's front, the way a knee bends by default (glTF faces +Z).
pub const knee_pole = math.vec3(0, 0, 1);

/// `evaluateSkin`, with the legs of `ik` bent toward their targets after the
/// clip's pose is sampled (`foot_ik.apply`). Null `ik` is `evaluateSkin`.
pub fn evaluateSkinWithIk(allocator: Allocator, model: *const gltf.Model, recipe: *const Recipe, skin: *const gltf.Skin, ik: ?*const foot_ik.Targets) ![]Mat {
    return evaluateSkinLayered(allocator, model, &.{ .base = recipe.* }, skin, ik);
}

/// The joint matrices of a whole plan: the base recipe, the layers over it
/// (`layers.apply`), then the legs of `ik`.
pub fn evaluateSkinLayered(allocator: Allocator, model: *const gltf.Model, plan: *const layers_mod.Plan, skin: *const gltf.Skin, ik: ?*const foot_ik.Targets) ![]Mat {
    var pose = try layers_mod.evaluate(allocator, model, plan);
    defer pose.deinit(allocator);
    if (ik) |targets| try foot_ik.apply(allocator, model, &pose, targets, knee_pole);
    const locals = try pose.locals(allocator, model);
    defer allocator.free(locals);
    const world = try animator.worldMatrices(allocator, model, locals);
    defer allocator.free(world);
    return animator.jointMatrices(allocator, skin, world);
}

test {
    _ = @import("motion_tests.zig");
    // Stepped animation: the pose held at whole steps of `Animator.step_fps`.
    _ = @import("stepped_animation_tests.zig");
}
