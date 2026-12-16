//! **Vertex animation textures** (docs/SCALE.md → "Vertex animation";
//! Phase 25 part 2): a skinned glTF's clips baked, frame by frame, into the
//! positions and normals every vertex has at that frame — so a crowd of a
//! million draws an animated character with no skeleton on the GPU: each
//! instance reads two baked frames and blends them (`shaders/crowd_vs.wgsl`).
//!
//! The pose of every frame is the engine's own animation code's — a one-layer
//! recipe through `animation/motion.zig` (`evaluateSkin`), the joint
//! matrices the skinned pipeline would upload — and the skinning is the
//! shader's (`shaders/standard_skin_vs.wgsl`): four weighted joint matrices,
//! the normal turned by their blend, then the primitive's placement
//! (`Primitive.transform`, the import sidecar's scale and up axis included).
//! So a baked frame IS the skinned pose at that time (`vat_tests.zig` holds
//! it to 1 mm). The clip's horizontal root travel is taken out (as root
//! motion does): a crowd unit walks in place and the rows move it.
//!
//! Every primitive of the model becomes ONE mesh (vertices and triangles
//! concatenated in file order): a crowd wears one material, so one draw.
//! A clip is `frames` samples at `fps`, at times `0, 1/fps, …` — the last
//! wraps to the first when the clip loops, which is how the shader plays it.
//! The layout a frame takes on the GPU is `frames[(frame × vertex_count + v)
//! × 2]` = position, `+ 1` = normal (each a vec4 with w 0): a texture of
//! frames × vertices texels, held in a storage buffer because a model's
//! vertex count passes a texture row's 8,192 limit.
//!
//! Core tier: no GPU, no C — `zig build test` runs all of it.
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("gltf.zig");
const mesh_mod = @import("../scene/mesh/mesh.zig");
const motion = @import("../animation/motion.zig");
const root_motion = @import("../animation/root_motion.zig");

const Allocator = std.mem.Allocator;
const Mat = math.Mat;
const Vec = math.Vec;
const Vertex = mesh_mod.Vertex;

/// The rate clips are baked at when nobody says otherwise.
pub const default_fps: f32 = 30;
/// The most frames one clip bakes (a 10 s clip at 30 fps): a longer clip is
/// sampled more sparsely rather than without bound.
pub const max_frames_per_clip: u32 = 300;
/// The most vertices a baked model may have.
pub const max_vertices: u32 = 65_536;

pub const Options = struct {
    /// Samples per second of clip time.
    fps: f32 = default_fps,
    /// Take the clip's horizontal root travel out (walk in place).
    in_place: bool = true,
    /// Bake only the clips of these names (in this order); empty bakes every
    /// clip in the file. A name the file lacks is skipped.
    clips: []const []const u8 = &.{},
};

/// One clip's frames in the bake.
pub const Clip = struct {
    /// The clip's name in the file (borrowed from the model).
    name: []const u8,
    /// Its first frame and how many it has.
    first: u32,
    frames: u32,
    /// Its length in seconds.
    duration: f32,
    /// The box this clip's frames fit in, in the model's frame: a crowd
    /// scales its unit by the clips it walks and idles by, and culls by every
    /// clip it plays (an attack rears up past the walk).
    bounds_min: [3]f32 = @splat(0),
    bounds_max: [3]f32 = @splat(0),
};

/// An axis-aligned box in the model's frame.
pub const Box = struct {
    min: [3]f32,
    max: [3]f32,
};

pub const Error = error{ OutOfMemory, NoGeometry, TooManyVertices, TooManyFrames } || anyerror;

/// The most bytes one bake's frames may take: the crowd renderer's own cap
/// (`gpu/crowd_draw.zig`'s `max_vat_bytes`), checked here before anything is
/// allocated.
pub const max_bake_bytes: u64 = 128 << 20;

/// What one vertex wears: its primitive's material as an entity draws it
/// (`WorldRenderer.materialFromGltf`) — the base colour factor, metal,
/// roughness and glow (`emissiveFactor` × its strength).
pub const Look = struct {
    albedo: [3]f32,
    metallic: f32,
    roughness: f32,
    emissive: [3]f32,
};

/// A primitive with no material: the grey an untextured `MeshRenderer`
/// draws (`WorldRenderer.default_material`).
pub const default_look = Look{ .albedo = .{ 0.8, 0.8, 0.8 }, .metallic = 0, .roughness = 0.5, .emissive = .{ 0, 0, 0 } };

/// Floats one vertex's look takes on the GPU: albedo + metal, glow + roughness.
pub const look_floats: usize = 8;

/// A baked model. Owns everything but the clip names (the model's).
pub const Vat = struct {
    allocator: Allocator,
    /// The rest mesh: every primitive's vertices (uv kept) and triangles.
    vertices: []Vertex,
    indices: []u32,
    /// Every frame of every clip: two vec4 a vertex (position, normal).
    frames: []f32,
    frame_count: u32,
    clips: []Clip,
    fps: f32,
    /// The box every baked frame fits in, in the model's frame.
    bounds_min: [3]f32,
    bounds_max: [3]f32,
    /// Every vertex's look (`look_floats` each, `look`): what a crowd that
    /// wears its model's look draws, laid out to follow the frames on the GPU.
    looks: []f32,
    /// Primitives whose base-colour texture the look leaves out (their
    /// factor stays): a crowd says so once.
    textured_primitives: u32,
    /// The mesh is closed (`isClosed`): its shadow may cull back faces — the
    /// faces toward the light are the whole shadow, at half the triangles.
    closed: bool,

    pub fn deinit(self: *Vat) void {
        self.allocator.free(self.vertices);
        self.allocator.free(self.indices);
        self.allocator.free(self.frames);
        self.allocator.free(self.clips);
        self.allocator.free(self.looks);
        self.* = undefined;
    }

    /// Vertex `vertex`'s look.
    pub fn look(self: *const Vat, vertex: u32) Look {
        const at = self.looks[@as(usize, vertex) * look_floats ..][0..look_floats];
        return .{ .albedo = at[0..3].*, .metallic = at[3], .emissive = at[4..7].*, .roughness = at[7] };
    }

    /// The looks' bytes, as the GPU takes them (after the frames).
    pub fn lookBytes(self: *const Vat) []const u8 {
        return std.mem.sliceAsBytes(self.looks);
    }

    pub fn vertexCount(self: *const Vat) u32 {
        return @intCast(self.vertices.len);
    }

    /// The clip of that name, or null.
    pub fn clip(self: *const Vat, name: []const u8) ?Clip {
        for (self.clips) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry;
        }
        return null;
    }

    /// The box the frames of the clips named fit in (a name the bake lacks
    /// is skipped), or null when none of them is baked.
    pub fn boxOf(self: *const Vat, names: []const []const u8) ?Box {
        var box: ?Box = null;
        for (names) |name| {
            const entry = self.clip(name) orelse continue;
            if (box) |*grown| {
                for (0..3) |axis| {
                    grown.min[axis] = @min(grown.min[axis], entry.bounds_min[axis]);
                    grown.max[axis] = @max(grown.max[axis], entry.bounds_max[axis]);
                }
            } else box = .{ .min = entry.bounds_min, .max = entry.bounds_max };
        }
        return box;
    }

    /// Vertex `vertex`'s baked position at absolute frame `frame`.
    pub fn position(self: *const Vat, frame: u32, vertex: u32) [3]f32 {
        const base = (@as(usize, frame) * self.vertices.len + vertex) * 8;
        return .{ self.frames[base], self.frames[base + 1], self.frames[base + 2] };
    }

    /// Its baked normal.
    pub fn normal(self: *const Vat, frame: u32, vertex: u32) [3]f32 {
        const base = (@as(usize, frame) * self.vertices.len + vertex) * 8 + 4;
        return .{ self.frames[base], self.frames[base + 1], self.frames[base + 2] };
    }

    /// The frames' bytes, as the GPU takes them.
    pub fn frameBytes(self: *const Vat) []const u8 {
        return std.mem.sliceAsBytes(self.frames);
    }
};

/// How many frames a clip of `duration` seconds bakes at `fps`: one per
/// step of its length (at least one, at most `max_frames_per_clip`).
pub fn framesFor(duration: f32, fps: f32) u32 {
    if (!(duration > 0) or !(fps > 0) or !std.math.isFinite(duration)) return 1;
    const steps = @ceil(duration * fps - 1e-4);
    return @intFromFloat(std.math.clamp(steps, 1, @as(f32, @floatFromInt(max_frames_per_clip))));
}

/// The time frame `index` of `frames` samples of a clip of `duration` shows.
pub fn frameTime(index: u32, frames: u32, duration: f32) f32 {
    if (frames <= 1 or !(duration > 0)) return 0;
    return duration * @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(frames));
}

/// **Bake the clips of `model`** (already through `applyImport`, as the
/// renderer's cache holds it): every clip, or `options.clips`. A model with
/// no animation (or none of the names) bakes one frame: its rest pose.
pub fn bake(allocator: Allocator, model: *const gltf.Model, options: Options) Error!Vat {
    var vertex_total: usize = 0;
    var index_total: usize = 0;
    for (model.primitives) |primitive| {
        vertex_total += primitive.mesh.vertices.len;
        index_total += primitive.mesh.indices.len;
    }
    if (vertex_total == 0 or index_total == 0) return error.NoGeometry;
    if (vertex_total > max_vertices) return error.TooManyVertices;

    const vertices = try allocator.alloc(Vertex, vertex_total);
    errdefer allocator.free(vertices);
    const indices = try allocator.alloc(u32, index_total);
    errdefer allocator.free(indices);
    const looks = try allocator.alloc(f32, vertex_total * look_floats);
    errdefer allocator.free(looks);
    var textured_primitives: u32 = 0;
    {
        var vertex_at: usize = 0;
        var index_at: usize = 0;
        for (model.primitives) |primitive| {
            @memcpy(vertices[vertex_at..][0..primitive.mesh.vertices.len], primitive.mesh.vertices);
            for (primitive.mesh.indices, 0..) |index, offset| indices[index_at + offset] = index + @as(u32, @intCast(vertex_at));
            const worn = lookOf(model, &primitive);
            if (worn.textured) textured_primitives += 1;
            const packed_look = [look_floats]f32{
                worn.look.albedo[0],   worn.look.albedo[1],   worn.look.albedo[2],   worn.look.metallic,
                worn.look.emissive[0], worn.look.emissive[1], worn.look.emissive[2], worn.look.roughness,
            };
            for (0..primitive.mesh.vertices.len) |offset| looks[(vertex_at + offset) * look_floats ..][0..look_floats].* = packed_look;
            vertex_at += primitive.mesh.vertices.len;
            index_at += primitive.mesh.indices.len;
        }
    }

    const fps = if (options.fps > 0 and std.math.isFinite(options.fps)) options.fps else default_fps;
    // Which of the file's clips, in bake order.
    const chosen = try allocator.alloc(u32, if (options.clips.len > 0) options.clips.len else model.animations.len);
    defer allocator.free(chosen);
    var chosen_count: usize = 0;
    if (options.clips.len > 0) {
        for (options.clips) |name| {
            for (model.animations, 0..) |animation, index| {
                if (!std.mem.eql(u8, animation.name, name)) continue;
                chosen[chosen_count] = @intCast(index);
                chosen_count += 1;
                break;
            }
        }
    } else for (0..model.animations.len) |index| {
        chosen[chosen_count] = @intCast(index);
        chosen_count += 1;
    }
    const clips = try allocator.alloc(Clip, @max(chosen_count, 1));
    errdefer allocator.free(clips);
    const clip_indices = try allocator.alloc(u32, clips.len);
    defer allocator.free(clip_indices);
    var frame_total: u32 = 0;
    if (chosen_count == 0) {
        clips[0] = .{ .name = "", .first = 0, .frames = 1, .duration = 0 };
        clip_indices[0] = 0;
        frame_total = 1;
    } else for (chosen[0..chosen_count], clips, clip_indices) |index, *entry, *clip_index| {
        const animation = model.animations[index];
        const frames = framesFor(animation.duration, fps);
        entry.* = .{ .name = animation.name, .first = frame_total, .frames = frames, .duration = animation.duration };
        clip_index.* = index;
        frame_total +|= frames;
    }
    // The bytes are counted BEFORE they are asked for: 200 ten-second clips
    // over 65,536 vertices were 125 GB on 64-bit (and a `usize` overflow on
    // wasm32) from a 3 MB file, before any later cap ran.
    const frame_bytes = (@as(u64, frame_total) +| 1) *| @as(u64, vertex_total) *| (8 * @sizeOf(f32));
    if (frame_bytes > max_bake_bytes) return error.TooManyFrames;

    const frames = try allocator.alloc(f32, @as(usize, frame_total) * vertex_total * 8);
    errdefer allocator.free(frames);
    var bounds_min: [3]f32 = @splat(std.math.inf(f32));
    var bounds_max: [3]f32 = @splat(-std.math.inf(f32));

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const root = if (options.in_place) root_motion.rootJoint(model) else null;
    for (clips, clip_indices) |*entry, clip_index| {
        var clip_min: [3]f32 = @splat(std.math.inf(f32));
        var clip_max: [3]f32 = @splat(-std.math.inf(f32));
        defer {
            entry.bounds_min = clip_min;
            entry.bounds_max = clip_max;
            for (0..3) |axis| {
                bounds_min[axis] = @min(bounds_min[axis], clip_min[axis]);
                bounds_max[axis] = @max(bounds_max[axis], clip_max[axis]);
            }
        }
        for (0..entry.frames) |frame_offset| {
            _ = arena_state.reset(.retain_capacity);
            const arena = arena_state.allocator();
            var recipe = motion.Recipe{};
            if (chosen_count > 0) {
                recipe.add(.{ .clip = clip_index, .time = frameTime(@intCast(frame_offset), entry.frames, entry.duration), .weight = 1 });
                if (root) |joint| recipe.root = joint;
            }
            // One joint palette per skin this frame.
            const palettes = try arena.alloc(?[]Mat, model.skins.len);
            @memset(palettes, null);
            const frame = entry.first + @as(u32, @intCast(frame_offset));
            var vertex_at: usize = 0;
            for (model.primitives) |*primitive| {
                var palette: ?[]const Mat = null;
                if (primitive.skin) |skin_index| {
                    if (primitive.skin_vertices != null and skin_index < model.skins.len) {
                        if (palettes[skin_index] == null) palettes[skin_index] = try motion.evaluateSkin(arena, model, &recipe, &model.skins[skin_index]);
                        palette = palettes[skin_index].?;
                    }
                }
                for (primitive.mesh.vertices, 0..) |vertex, index| {
                    const baked = bakeVertex(vertex, if (palette != null) primitive.skin_vertices.?[index] else null, palette, primitive.transform);
                    const base = (@as(usize, frame) * vertex_total + vertex_at + index) * 8;
                    frames[base..][0..8].* = .{ baked.position[0], baked.position[1], baked.position[2], 0, baked.normal[0], baked.normal[1], baked.normal[2], 0 };
                    for (0..3) |axis| {
                        clip_min[axis] = @min(clip_min[axis], baked.position[axis]);
                        clip_max[axis] = @max(clip_max[axis], baked.position[axis]);
                    }
                }
                vertex_at += primitive.mesh.vertices.len;
            }
        }
    }
    return .{
        .allocator = allocator,
        .vertices = vertices,
        .indices = indices,
        .frames = frames,
        .frame_count = frame_total,
        .clips = clips,
        .fps = fps,
        .bounds_min = bounds_min,
        .bounds_max = bounds_max,
        .looks = looks,
        .textured_primitives = textured_primitives,
        .closed = try isClosed(allocator, vertices, indices),
    };
}

/// **Whether a mesh is closed**: with the vertices that share a rest position
/// welded (an exporter splits one at every material and normal seam), every
/// directed edge of every triangle meets its reverse in exactly one other
/// triangle — a watertight, consistently wound surface, whose back faces are
/// never the nearest to a light.
pub fn isClosed(allocator: Allocator, vertices: []const Vertex, indices: []const u32) error{OutOfMemory}!bool {
    if (indices.len == 0 or indices.len % 3 != 0) return false;
    // Each vertex's weld: the first vertex at the same position, bit for bit.
    var first_at = std.AutoHashMap([3]u32, u32).init(allocator);
    defer first_at.deinit();
    const welded = try allocator.alloc(u32, vertices.len);
    defer allocator.free(welded);
    for (vertices, welded, 0..) |vertex, *weld, index| {
        const key = [3]u32{ @bitCast(vertex.px), @bitCast(vertex.py), @bitCast(vertex.pz) };
        const slot = try first_at.getOrPut(key);
        if (!slot.found_existing) slot.value_ptr.* = @intCast(index);
        weld.* = slot.value_ptr.*;
    }
    // Every directed edge, counted.
    var edges = std.AutoHashMap(u64, u32).init(allocator);
    defer edges.deinit();
    var triangle: usize = 0;
    while (triangle < indices.len) : (triangle += 3) {
        const corners = [3]u32{ welded[indices[triangle]], welded[indices[triangle + 1]], welded[indices[triangle + 2]] };
        for (0..3) |side| {
            const from = corners[side];
            const to = corners[(side + 1) % 3];
            if (from == to) return false;
            const slot = try edges.getOrPut((@as(u64, from) << 32) | to);
            slot.value_ptr.* = if (slot.found_existing) slot.value_ptr.* + 1 else 1;
        }
    }
    var walk = edges.iterator();
    while (walk.next()) |edge| {
        if (edge.value_ptr.* != 1) return false;
        const reverse = (edge.key_ptr.* << 32) | (edge.key_ptr.* >> 32);
        if (edges.get(reverse) != 1) return false;
    }
    return true;
}

const Worn = struct { look: Look, textured: bool };

/// A primitive's material as an entity draws it (`materialFromGltf`, its
/// factors clamped the same way), or `default_look` with none.
fn lookOf(model: *const gltf.Model, primitive: *const gltf.Primitive) Worn {
    const index = primitive.material orelse return .{ .look = default_look, .textured = false };
    if (index >= model.materials.len) return .{ .look = default_look, .textured = false };
    const material = &model.materials[index];
    return .{
        .look = .{
            .albedo = material.base_color[0..3].*,
            .metallic = std.math.clamp(material.metallic, 0.0, 1.0),
            .roughness = std.math.clamp(material.roughness, 0.0, 1.0),
            .emissive = material.emissive,
        },
        .textured = material.base_color_image != null,
    };
}

const Baked = struct { position: [3]f32, normal: [3]f32 };

/// One vertex skinned like `standard_skin_vs.wgsl` (or not, with no
/// palette), then placed by `transform`.
fn bakeVertex(vertex: Vertex, skin: ?gltf.SkinVertex, palette: ?[]const Mat, transform: Mat) Baked {
    var position = math.vec4(vertex.px, vertex.py, vertex.pz, 1);
    var normal = math.vec4(vertex.nx, vertex.ny, vertex.nz, 0);
    if (palette) |joints| {
        var blended_position = math.vec4(0, 0, 0, 0);
        var blended_normal = math.vec4(0, 0, 0, 0);
        for (0..4) |slot| {
            const weight = skin.?.weights[slot];
            if (weight == 0) continue;
            const joint = joints[@min(skin.?.joints[slot], joints.len - 1)];
            blended_position += math.splat(weight) * math.mul(position, joint);
            blended_normal += math.splat(weight) * math.mul(normal, joint);
        }
        position = blended_position;
        position[3] = 1;
        normal = blended_normal;
        normal[3] = 0;
    }
    const placed = math.mul(position, transform);
    var turned = math.mul(normal, transform);
    turned[3] = 0;
    const length = @sqrt(turned[0] * turned[0] + turned[1] * turned[1] + turned[2] * turned[2]);
    const unit = if (length > 0) turned / math.splat(length) else math.vec4(0, 1, 0, 0);
    return .{ .position = .{ placed[0], placed[1], placed[2] }, .normal = .{ unit[0], unit[1], unit[2] } };
}

test {
    _ = @import("vat_tests.zig");
    // The look every vertex carries (a crowd with `look: model`).
    _ = @import("vat_look_tests.zig");
}
