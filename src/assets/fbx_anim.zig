//! **The clips of an FBX** (docs/ASSETS.md → "FBX and OBJ"). Each animation
//! stack is baked to keys 30 times a second with the ones a straight line
//! between their neighbours already says taken out, starting at 0 seconds.
const std = @import("std");
const gltf = @import("gltf.zig");
const glb_writer = @import("glb_writer.zig");
const fbx = @import("fbx.zig");
const vector = @import("fbx_vector.zig");
const mesh_build = @import("fbx_mesh.zig");

const c = fbx.c;
const Builder = fbx.Builder;
const Allocator = std.mem.Allocator;
const Error = fbx.Error;

const keys_per_second: f64 = 30;
/// The longest clip that is baked: an hour of it is a mistake or an attack.
const max_clip_seconds: f64 = 60 * 60;

pub fn buildAll(self: *Builder) Error![]const glb_writer.Animation {
    const stacks = self.scene.unnamed_0.unnamed_0.anim_stacks;
    var clips: std.ArrayList(glb_writer.Animation) = .empty;
    var sources: std.ArrayList([]const u8) = .empty;
    var floats: usize = 0;
    for (0..stacks.count) |index| {
        const stack: *c.ufbx_anim_stack = stacks.data[index];
        if (clips.items.len == gltf.max_animations or floats > gltf.max_animation_floats / 2 or stack.time_end - stack.time_begin > max_clip_seconds) {
            self.left.clips += 1;
            continue;
        }
        const channels = try channelsOf(self, stack);
        if (channels.len == 0) continue;
        const source = fbx.textOf(stack.unnamed_0.unnamed_0.name);
        if (repeats(clips.items, sources.items, channels, source)) continue;
        for (channels) |channel| floats += channel.times.len + channel.values.len;
        try clips.append(self.arena, .{ .name = "", .channels = channels });
        try sources.append(self.arena, source);
    }
    if (floats > gltf.max_animation_floats) return self.fail("its clips hold more keys than the engine loads", .{});
    const names = try clipNames(self.arena, sources.items, self.stem);
    for (clips.items, names) |*clip, name| clip.name = name;
    return clips.items;
}

/// Whether a clip is one already taken: Blender can write a motion once for its
/// strip (`Walk`) and once for its action (`Armature|Walk`).
fn repeats(clips: []const glb_writer.Animation, sources: []const []const u8, channels: []const glb_writer.Channel, source: []const u8) bool {
    for (clips, sources) |clip, other| {
        if (std.mem.eql(u8, shortName(other), shortName(source)) and sameMotion(clip.channels, channels)) return true;
    }
    return false;
}

fn sameMotion(a: []const glb_writer.Channel, b: []const glb_writer.Channel) bool {
    if (a.len != b.len) return false;
    for (a, b) |one, two| {
        if (one.node != two.node or one.path != two.path) return false;
        if (!nearlyEqual(one.times, two.times) or !nearlyEqual(one.values, two.values)) return false;
    }
    return true;
}

fn nearlyEqual(a: []const f32, b: []const f32) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (@abs(x - y) > 1e-4) return false;
    }
    return true;
}

fn channelsOf(self: *Builder, stack: *c.ufbx_anim_stack) Error![]const glb_writer.Channel {
    var opts = std.mem.zeroes(c.ufbx_bake_opts);
    opts.temp_allocator.memory_limit = 1 << 30;
    opts.result_allocator.memory_limit = 1 << 30;
    opts.trim_start_time = true;
    opts.resample_rate = keys_per_second;
    // A step is two keys a thousandth of a second apart, not two at one time.
    opts.step_handling = c.UFBX_BAKE_STEP_HANDLING_CUSTOM_DURATION;
    opts.step_custom_duration = 0.001;
    opts.key_reduction_enabled = true;
    opts.key_reduction_rotation = true;
    var err = std.mem.zeroes(c.ufbx_error);
    const baked: *c.ufbx_baked_anim = @as(?*c.ufbx_baked_anim, c.ufbx_bake_anim(self.scene, stack.anim, &opts, &err)) orelse {
        if (err.type == c.UFBX_ERROR_OUT_OF_MEMORY) return error.OutOfMemory;
        return self.fail("its clip \"{s}\" couldn't be read ({s})", .{ fbx.textOf(stack.unnamed_0.unnamed_0.name), fbx.textOf(err.description) });
    };
    defer c.ufbx_free_baked_anim(baked);

    var channels: std.ArrayList(glb_writer.Channel) = .empty;
    for (0..baked.nodes.count) |index| {
        const moved = &baked.nodes.data[index];
        if (moved.typed_id >= self.node_of.len) continue;
        const node = self.node_of[moved.typed_id] orelse continue;
        const rest = &self.nodes.items[node];
        try addVec3(self.arena, &channels, node, .translation, moved.translation_keys, moved.constant_translation, rest.translation);
        try addQuat(self.arena, &channels, node, moved.rotation_keys, moved.constant_rotation, rest.rotation);
        try addVec3(self.arena, &channels, node, .scale, moved.scale_keys, moved.constant_scale, rest.scale);
    }
    try addWeights(self, &channels, baked);
    return channels.items;
}

/// Times that only ever grow, whatever the file said.
fn timesOf(arena: Allocator, keys: anytype) error{OutOfMemory}![]f32 {
    const times = try arena.alloc(f32, keys.count);
    for (times, 0..) |*time, index| {
        time.* = @max(0, fbx.finite(keys.data[index].time));
        if (index > 0 and time.* <= times[index - 1]) time.* = std.math.nextAfter(f32, times[index - 1], std.math.inf(f32));
    }
    return times;
}

fn addVec3(arena: Allocator, channels: *std.ArrayList(glb_writer.Channel), node: u32, path: gltf.Path, keys: c.ufbx_baked_vec3_list, constant: bool, rest: [3]f32) error{OutOfMemory}!void {
    if (keys.count == 0) return;
    if (constant) {
        const held = fbx.vec3(keys.data[0].value);
        for (held, rest) |a, b| {
            if (@abs(a - b) > 1e-5) break;
        } else return;
    }
    const values = try arena.alloc([3]f32, keys.count);
    for (values, 0..) |*value, index| value.* = fbx.vec3(keys.data[index].value);
    try channels.append(arena, .{ .node = node, .path = path, .times = try timesOf(arena, keys), .values = std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(values)) });
}

fn addQuat(arena: Allocator, channels: *std.ArrayList(glb_writer.Channel), node: u32, keys: c.ufbx_baked_quat_list, constant: bool, rest: [4]f32) error{OutOfMemory}!void {
    if (keys.count == 0) return;
    if (constant) {
        const held = fbx.quat(keys.data[0].value);
        const along = held[0] * rest[0] + held[1] * rest[1] + held[2] * rest[2] + held[3] * rest[3];
        if (@abs(along) > 1 - 1e-7) return;
    }
    const values = try arena.alloc([4]f32, keys.count);
    for (values, 0..) |*value, index| value.* = fbx.quat(keys.data[index].value);
    try channels.append(arena, .{ .node = node, .path = .rotation, .times = try timesOf(arena, keys), .values = std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(values)) });
}

// ─── Morph target weights ───────────────────────────────────────────────────

/// glTF drives all of a mesh's weights with one channel, FBX each with its
/// own: the keys are the times any of them has one.
fn addWeights(self: *Builder, channels: *std.ArrayList(glb_writer.Channel), baked: *const c.ufbx_baked_anim) Error!void {
    if (baked.elements.count == 0) return;
    const scene_nodes = self.scene.unnamed_0.unnamed_0.nodes;
    for (0..scene_nodes.count) |index| {
        const node: *c.ufbx_node = scene_nodes.data[index];
        const placed = self.node_of[index] orelse continue;
        if (self.nodes.items[placed].mesh == null) continue;
        const mesh: *c.ufbx_mesh = @as(?*c.ufbx_mesh, node.mesh) orelse continue;
        if (mesh.blend_deformers.count == 0) continue;
        var uncounted = self.left;
        const shapes = try mesh_build.shapesOf(self, mesh);
        std.mem.swap(fbx.Left, &uncounted, &self.left);

        const tracks = try self.arena.alloc(?*const c.ufbx_baked_prop, shapes.len);
        var times: std.ArrayList(f32) = .empty;
        for (tracks, shapes) |*track, shape| {
            track.* = trackOf(baked, shape.channel.unnamed_0.unnamed_0.element_id);
            const found = track.* orelse continue;
            try times.appendSlice(self.arena, try timesOf(self.arena, found.keys));
        }
        if (times.items.len == 0) continue;
        std.mem.sort(f32, times.items, {}, std.sort.asc(f32));
        var kept: usize = 1;
        for (times.items[1..]) |time| {
            if (time - times.items[kept - 1] < 1e-5) continue;
            times.items[kept] = time;
            kept += 1;
        }
        const values = try self.arena.alloc(f32, kept * shapes.len);
        for (shapes, tracks, 0..) |shape, track, lane| {
            for (times.items[0..kept], 0..) |time, key| {
                values[key * shapes.len + lane] = if (track) |found| sample(found, time) else fbx.finite(shape.channel.weight);
            }
        }
        try channels.append(self.arena, .{ .node = placed, .path = .weights, .times = times.items[0..kept], .values = values });
    }
}

fn trackOf(baked: *const c.ufbx_baked_anim, element_id: u32) ?*const c.ufbx_baked_prop {
    for (0..baked.elements.count) |index| {
        const element = &baked.elements.data[index];
        if (element.element_id != element_id) continue;
        for (0..element.props.count) |at| {
            const prop = &element.props.data[at];
            if (prop.keys.count > 0 and std.mem.eql(u8, fbx.textOf(prop.name), "DeformPercent")) return prop;
        }
    }
    return null;
}

fn sample(prop: *const c.ufbx_baked_prop, time: f32) f32 {
    return fbx.finite(vector.evaluateBaked(prop.keys.data[0..prop.keys.count], time).unnamed_0.v[0] / 100);
}

// ─── Names ──────────────────────────────────────────────────────────────────

/// What a game plays each clip by. Blender writes `Armature|Walk` and tools
/// after it add their layer's name; a file of one clip called `mixamo.com` or
/// `Take 001` is named after itself. Two that would share a name keep their
/// whole ones.
pub fn clipNames(arena: Allocator, sources: []const []const u8, stem: []const u8) error{OutOfMemory}![]const []const u8 {
    const names = try arena.alloc([]const u8, sources.len);
    for (names, sources) |*name, source| {
        name.* = shortName(source);
        if (sources.len == 1 and isPlaceholder(name.*) and stem.len > 0) name.* = stem;
    }
    for (names, 0..) |*name, index| {
        for (sources, 0..) |other, at| {
            if (at != index and std.mem.eql(u8, shortName(other), name.*)) {
                name.* = sources[index];
                break;
            }
        }
        if (name.len == 0) name.* = try std.fmt.allocPrint(arena, "clip_{d}", .{index + 1});
        var attempt: u32 = 2;
        const wanted = name.*;
        while (contains(names[0..index], name.*)) : (attempt += 1) name.* = try std.fmt.allocPrint(arena, "{s}_{d}", .{ wanted, attempt });
    }
    return names;
}

fn contains(names: []const []const u8, wanted: []const u8) bool {
    for (names) |name| {
        if (std.mem.eql(u8, name, wanted)) return true;
    }
    return false;
}

fn shortName(source: []const u8) []const u8 {
    var name = std.mem.trim(u8, source, " ");
    for ([_][]const u8{ "|BaseLayer", "|Base Layer", "|Layer0", "|BaseAnimation" }) |layer| {
        if (std.ascii.endsWithIgnoreCase(name, layer) and name.len > layer.len) name = name[0 .. name.len - layer.len];
    }
    const bar = std.mem.lastIndexOfScalar(u8, name, '|') orelse return name;
    return if (bar + 1 < name.len) name[bar + 1 ..] else name[0..bar];
}

fn isPlaceholder(name: []const u8) bool {
    for ([_][]const u8{ "", "mixamo.com", "Take 001", "Take001", "Unreal Take", "Default Take", "Scene", "Animation" }) |known| {
        if (std.ascii.eqlIgnoreCase(name, known)) return true;
    }
    return false;
}
