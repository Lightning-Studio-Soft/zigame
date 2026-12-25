//! **The geometry of an FBX or an OBJ** (docs/ASSETS.md → "FBX and OBJ"): each
//! ufbx mesh as a glTF mesh with one primitive per material, its corners
//! welded back into shared vertices; its skin; its morph targets.
//!
//! A skinned mesh is written in the space its bones were bound in, so the box
//! around its vertices is the size the character stands at, whatever scale
//! the exporter left on the mesh's own node.
const std = @import("std");
const gltf = @import("gltf.zig");
const morph_targets = @import("morph_targets.zig");
const glb_writer = @import("glb_writer.zig");
const fbx = @import("fbx.zig");
const vector = @import("fbx_vector.zig");
const constants = @import("../gpu/constants.zig");

const c = fbx.c;
const Builder = fbx.Builder;
const Error = fbx.Error;

/// The most bones one draw can pose.
const max_joints: usize = constants.MAX_JOINTS_PER_DRAW;

pub const SkinBuild = struct {
    name: []const u8,
    joints: std.ArrayList(u32) = .empty,
    inverse_bind: std.ArrayList([16]f32) = .empty,
};

/// One corner of a triangle, compared byte for byte to weld it: no padding.
const Corner = extern struct {
    position: [3]f32,
    normal: [3]f32,
    uv: [2]f32,
    color: [4]u8,
    /// The file's own vertex, where a skin or a morph target tells two that
    /// touch apart; 0 everywhere else.
    vertex: u32,
};

pub fn buildAll(self: *Builder) Error!void {
    const scene_nodes = self.scene.unnamed_0.unnamed_0.nodes;
    // What a mesh becomes depends on the mesh and the materials its node
    // gives it: a node with the same of both shares it.
    var built: std.StringHashMapUnmanaged(?u32) = .empty;
    var triangles: usize = 0;
    for (0..scene_nodes.count) |index| {
        const node: *c.ufbx_node = scene_nodes.data[index];
        const placed = self.node_of[index] orelse continue;
        const mesh: *c.ufbx_mesh = @as(?*c.ufbx_mesh, node.mesh) orelse continue;

        const skinned = mesh.skin_deformers.count > 0;
        const key = try keyOf(self, node, mesh, if (skinned) index else null);
        const entry = try built.getOrPut(self.arena, key);
        if (entry.found_existing) {
            self.nodes.items[placed].mesh = entry.value_ptr.*;
            continue;
        }
        entry.value_ptr.* = null;
        if (mesh.num_triangles > fbx.max_triangles - triangles) return self.fail("more than {d} triangles", .{fbx.max_triangles});
        triangles += mesh.num_triangles;

        const skin = if (skinned) try skinOf(self, node, mesh, placed) else null;
        const written = try buildMesh(self, node, mesh, if (skin) |*found| found else null) orelse continue;
        entry.value_ptr.* = written;
        self.nodes.items[placed].mesh = written;
        if (skin) |found| self.nodes.items[placed].skin = found.index;
    }
}

fn keyOf(self: *Builder, node: *c.ufbx_node, mesh: *c.ufbx_mesh, skinned: ?usize) error{OutOfMemory}![]const u8 {
    var key: std.ArrayList(u8) = .empty;
    try key.print(self.arena, "{d}", .{mesh.unnamed_0.unnamed_0.element_id});
    if (skinned) |index| try key.print(self.arena, "@{d}", .{index});
    for (0..partCount(mesh)) |part| {
        const material = materialOf(node, mesh, part);
        try key.print(self.arena, ",{d}", .{if (material) |found| found.unnamed_0.unnamed_0.element_id else std.math.maxInt(u32)});
    }
    return key.items;
}

fn partCount(mesh: *const c.ufbx_mesh) usize {
    return @max(mesh.material_parts.count, 1);
}

fn materialOf(node: *const c.ufbx_node, mesh: *const c.ufbx_mesh, part: usize) ?*c.ufbx_material {
    if (part < node.materials.count) return node.materials.data[part];
    if (part < mesh.materials.count) return mesh.materials.data[part];
    return null;
}

fn buildMesh(self: *Builder, node: *c.ufbx_node, mesh: *c.ufbx_mesh, skin: ?*const MeshSkin) Error!?u32 {
    const shapes = try shapesOf(self, mesh);
    var primitives: std.ArrayList(glb_writer.Primitive) = .empty;
    for (0..partCount(mesh)) |part| {
        if (try buildPart(self, node, mesh, part, skin, shapes)) |primitive| try primitives.append(self.arena, primitive);
    }
    self.left.loose_lines += mesh.num_line_faces + mesh.num_point_faces;
    if (primitives.items.len == 0) return null;

    const names = try self.arena.alloc([]const u8, shapes.len);
    const weights = try self.arena.alloc(f32, shapes.len);
    for (names, weights, shapes) |*name, *weight, shape| {
        name.* = shape.name;
        weight.* = fbx.finite(shape.channel.weight);
    }
    const index: u32 = @intCast(self.meshes.items.len);
    const own_name = fbx.textOf(mesh.unnamed_0.unnamed_0.name);
    try self.meshes.append(self.arena, .{
        .name = if (own_name.len > 0) own_name else fbx.nameOf(node),
        .primitives = primitives.items,
        .target_names = names,
        .weights = weights,
    });
    return index;
}

fn buildPart(self: *Builder, node: *c.ufbx_node, mesh: *c.ufbx_mesh, part: usize, skin: ?*const MeshSkin, shapes: []const Shape) Error!?glb_writer.Primitive {
    const has_parts = part < mesh.material_parts.count;
    const faces = if (has_parts) mesh.material_parts.data[part].num_faces else mesh.num_faces;
    const triangle_count = if (has_parts) mesh.material_parts.data[part].num_triangles else mesh.num_triangles;
    if (triangle_count == 0 or !mesh.vertex_position.exists) return null;

    const look = if (materialOf(node, mesh, part)) |material| try self.materials.get(self, material) else null;
    const uvs = uvsOf(mesh, if (look) |found| found.uv_set else "");
    const colors: ?*const c.ufbx_vertex_vec4 = if (mesh.vertex_color.exists) &mesh.vertex_color else null;
    const keeps_vertex = skin != null or shapes.len > 0;

    var corners = try std.ArrayList(Corner).initCapacity(self.arena, triangle_count * 3);
    const scratch = try self.arena.alloc(u32, @max(mesh.max_face_triangles, 1) * 3);
    var painted = false;
    for (0..faces) |at| {
        const face_index = if (has_parts) mesh.material_parts.data[part].face_indices.data[at] else at;
        if (face_index < mesh.face_hole.count and mesh.face_hole.data[face_index]) continue;
        const face = mesh.faces.data[face_index];
        if (face.num_indices < 3) continue;
        const count = c.ufbx_triangulate_face(scratch.ptr, scratch.len, mesh, face);
        for (0..count) |triangle| {
            if (corners.capacity - corners.items.len < 3) break;
            var three: [3]Corner = undefined;
            for (&three, scratch[triangle * 3 ..][0..3]) |*corner, index| {
                corner.* = cornerAt(mesh, index, skin, uvs, if (look) |found| found.uv else null, colors, keeps_vertex);
                if (!std.mem.eql(u8, &corner.color, &.{ 255, 255, 255, 255 })) painted = true;
            }
            if (skin) |found| {
                if (found.flips) std.mem.swap(Corner, &three[1], &three[2]);
            }
            fillNormals(&three);
            corners.appendSliceAssumeCapacity(&three);
        }
    }
    if (corners.items.len == 0) return null;

    const indices = try self.arena.alloc(u32, corners.items.len);
    var stream = c.ufbx_vertex_stream{ .data = corners.items.ptr, .vertex_count = corners.items.len, .vertex_size = @sizeOf(Corner) };
    var err = std.mem.zeroes(c.ufbx_error);
    const unique = c.ufbx_generate_indices(&stream, 1, indices.ptr, indices.len, null, &err);
    if (err.type != c.UFBX_ERROR_NONE or unique == 0) {
        if (err.type == c.UFBX_ERROR_OUT_OF_MEMORY) return error.OutOfMemory;
        return self.fail("a mesh's vertices couldn't be joined up", .{});
    }
    const vertices = corners.items[0..unique];

    const positions = try self.arena.alloc([3]f32, unique);
    const normals = try self.arena.alloc([3]f32, unique);
    for (vertices, positions, normals) |corner, *position, *normal| {
        position.* = corner.position;
        normal.* = corner.normal;
    }
    var primitive = glb_writer.Primitive{
        .positions = positions,
        .normals = normals,
        .indices = indices,
        .material = if (look) |found| found.index else null,
    };
    if (uvs != null) {
        const out = try self.arena.alloc([2]f32, unique);
        for (out, vertices) |*uv, corner| uv.* = corner.uv;
        primitive.uvs = out;
    }
    if (painted) {
        const out = try self.arena.alloc([4]u8, unique);
        for (out, vertices) |*color, corner| color.* = corner.color;
        primitive.colors = out;
        if (look == null or !look.?.textured) self.left.vertex_colors = true;
    }
    if (skin) |found| try wearSkin(self, found, vertices, &primitive);
    if (shapes.len > 0) primitive.targets = try targetsOf(self, shapes, vertices, skin);
    return primitive;
}

fn cornerAt(
    mesh: *const c.ufbx_mesh,
    index: u32,
    skin: ?*const MeshSkin,
    uvs: ?*const c.ufbx_vertex_vec2,
    uv_transform: ?c.ufbx_matrix,
    colors: ?*const c.ufbx_vertex_vec4,
    keeps_vertex: bool,
) Corner {
    var position = attribute(c.ufbx_vec3, &mesh.vertex_position, index);
    var normal = if (mesh.vertex_normal.exists) attribute(c.ufbx_vec3, &mesh.vertex_normal, index) else std.mem.zeroes(c.ufbx_vec3);
    if (skin) |found| {
        position = vector.transformPosition(&found.to_bind, position);
        normal = vector.transformDirection(&found.normal_to_bind, normal);
    }
    var corner = Corner{ .position = fbx.vec3(position), .normal = unit(fbx.vec3(normal)), .uv = .{ 0, 0 }, .color = .{ 255, 255, 255, 255 }, .vertex = 0 };
    if (uvs) |set| {
        const raw = attribute(c.ufbx_vec2, set, index).unnamed_0.v;
        var uv = c.ufbx_vec3{ .unnamed_0 = .{ .v = .{ raw[0], raw[1], 0 } } };
        if (uv_transform) |matrix| uv = vector.transformPosition(&matrix, uv);
        // glTF's v runs down the picture, FBX's and OBJ's up it.
        corner.uv = .{ fbx.finite(uv.unnamed_0.v[0]), fbx.finite(1 - uv.unnamed_0.v[1]) };
    }
    if (colors) |set| {
        const raw = attribute(c.ufbx_vec4, set, index).unnamed_0.v;
        for (0..3) |lane| corner.color[lane] = byteOf(toLinear(raw[lane]));
        corner.color[3] = byteOf(raw[3]);
    }
    if (keeps_vertex) corner.vertex = mesh.vertex_indices.data[index];
    return corner;
}

/// One value of a ufbx attribute. ufbx clamps an index the file got wrong, so
/// `values` always has it; an attribute with no values at all is zero.
fn attribute(comptime Value: type, set: anytype, index: u32) Value {
    const at = set.indices.data[index];
    if (at >= set.values.count) return std.mem.zeroes(Value);
    return set.values.data[at];
}

/// The UV set the base colour is mapped by, else the mesh's first.
fn uvsOf(mesh: *const c.ufbx_mesh, wanted: []const u8) ?*const c.ufbx_vertex_vec2 {
    if (wanted.len > 0) {
        for (0..mesh.uv_sets.count) |index| {
            const set = &mesh.uv_sets.data[index];
            if (set.vertex_uv.exists and std.mem.eql(u8, fbx.textOf(set.name), wanted)) return &set.vertex_uv;
        }
    }
    return if (mesh.vertex_uv.exists) &mesh.vertex_uv else null;
}

fn byteOf(value: f64) u8 {
    if (!std.math.isFinite(value)) return 255;
    return @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
}

/// Exporters write painted colours as they look on screen (sRGB); `COLOR_0`
/// is linear.
fn toLinear(value: f64) f64 {
    if (!std.math.isFinite(value)) return 1;
    const held = std.math.clamp(value, 0, 1);
    return if (held <= 0.04045) held / 12.92 else std.math.pow(f64, (held + 0.055) / 1.055, 2.4);
}

fn unit(value: [3]f32) [3]f32 {
    const length = @sqrt(value[0] * value[0] + value[1] * value[1] + value[2] * value[2]);
    if (!std.math.isFinite(length) or length < 1e-12) return .{ 0, 0, 0 };
    return .{ value[0] / length, value[1] / length, value[2] / length };
}

/// A corner the file gave no direction faces the way its triangle does.
fn fillNormals(three: *[3]Corner) void {
    for (three) |corner| {
        if (corner.normal[0] == 0 and corner.normal[1] == 0 and corner.normal[2] == 0) break;
    } else return;
    const a = three[0].position;
    var u: [3]f32 = undefined;
    var v: [3]f32 = undefined;
    for (0..3) |lane| {
        u[lane] = three[1].position[lane] - a[lane];
        v[lane] = three[2].position[lane] - a[lane];
    }
    var facing = unit(.{ u[1] * v[2] - u[2] * v[1], u[2] * v[0] - u[0] * v[2], u[0] * v[1] - u[1] * v[0] });
    if (facing[0] == 0 and facing[1] == 0 and facing[2] == 0) facing = .{ 0, 1, 0 };
    for (three) |*corner| {
        if (corner.normal[0] == 0 and corner.normal[1] == 0 and corner.normal[2] == 0) corner.normal = facing;
    }
}

// ─── Skins ──────────────────────────────────────────────────────────────────

/// How one mesh wears its skin.
const MeshSkin = struct {
    index: u32,
    deformer: *c.ufbx_skin_deformer,
    /// By cluster: the joint its weights go to.
    joint_of: []?u16,
    /// The mesh's own node as a joint, for a vertex no bone moves.
    own_joint: ?u16,
    /// From the mesh's space to the one its bones were bound in.
    to_bind: c.ufbx_matrix,
    normal_to_bind: c.ufbx_matrix,
    /// `to_bind` without its size, for how a morph target turns a normal.
    turn_to_bind: c.ufbx_matrix,
    flips: bool,
};

fn skinOf(self: *Builder, node: *c.ufbx_node, mesh: *c.ufbx_mesh, placed: u32) Error!?MeshSkin {
    const deformer: *c.ufbx_skin_deformer = mesh.skin_deformers.data[0];
    const clusters = deformer.clusters;
    const boned = try self.arena.alloc(bool, clusters.count);
    var heaviest: ?usize = null;
    for (boned, 0..) |*has_bone, index| {
        const cluster: *c.ufbx_skin_cluster = clusters.data[index];
        has_bone.* = boneNode(self, cluster) != null;
        if (!has_bone.* or cluster.num_weights == 0) continue;
        if (heaviest == null or cluster.num_weights > clusters.data[heaviest.?].*.num_weights) heaviest = index;
    }
    const reference = heaviest orelse return null;

    // Where the mesh stood when it was bound. Every bone should say the same;
    // when they don't, the mesh's own node is as good an answer as any, since
    // the inverse binds below undo whichever is taken.
    const bound = bindOf(clusters.data[reference]);
    var agreed = usable(&bound);
    for (boned, 0..) |has_bone, index| {
        if (!agreed) break;
        if (!has_bone or clusters.data[index].*.num_weights == 0) continue;
        if (!close(&bound, &bindOf(clusters.data[index]), 1e-3)) agreed = false;
    }
    const to_bind = if (agreed) bound else if (usable(&node.geometry_to_world)) node.geometry_to_world else c.ufbx_identity_matrix;
    const from_bind = c.ufbx_matrix_invert(&to_bind);

    // Which clusters get a joint of their own: the ones with the most weight,
    // when there are more than a draw can pose.
    const order = try self.arena.alloc(usize, clusters.count);
    for (order, 0..) |*slot, index| slot.* = index;
    const room = max_joints - 1;
    if (clusters.count > room) {
        std.mem.sort(usize, order, deformer, struct {
            fn heavier(of: *c.ufbx_skin_deformer, left: usize, right: usize) bool {
                const a = of.clusters.data[left].*.num_weights;
                const b = of.clusters.data[right].*.num_weights;
                return if (a != b) a > b else left < right;
            }
        }.heavier);
        std.mem.sort(usize, order[0..room], {}, std.sort.asc(usize));
    }
    var wanted: std.ArrayList(Joint) = .empty;
    const slot_of = try self.arena.alloc(?usize, clusters.count);
    @memset(slot_of, null);
    for (order[0..@min(order.len, room)]) |index| {
        const cluster: *c.ufbx_skin_cluster = clusters.data[index];
        const bone = boneNode(self, cluster) orelse continue;
        const inverse = if (agreed and usable(&cluster.bind_to_world)) c.ufbx_matrix_invert(&cluster.bind_to_world) else c.ufbx_matrix_mul(&cluster.geometry_to_bone, &from_bind);
        slot_of[index] = wanted.items.len;
        try wanted.append(self.arena, .{ .node = bone, .inverse = columns(&inverse) });
    }
    // A vertex nothing moves stays with the mesh's node.
    var own_slot: ?usize = null;
    for (0..deformer.vertices.count) |vertex| {
        if (deformer.vertices.data[vertex].num_weights > 0) continue;
        const inverse = c.ufbx_matrix_mul(&node.geometry_to_node, &from_bind);
        own_slot = wanted.items.len;
        try wanted.append(self.arena, .{ .node = placed, .inverse = columns(&inverse) });
        break;
    }

    const joined = try joinSkin(self, fbx.textOf(deformer.unnamed_0.unnamed_0.name), wanted.items);
    const joint_of = try self.arena.alloc(?u16, clusters.count);
    for (joint_of, slot_of) |*joint, slot| joint.* = if (slot) |found| joined.joints[found] else null;
    if (clusters.count > room) {
        // The rest lean on the nearest bone above them that has one.
        for (joint_of, 0..) |*joint, index| {
            if (joint.* != null or !boned[index]) continue;
            self.left.folded_joints += 1;
            var above: ?*c.ufbx_node = clusters.data[index].*.bone_node.*.parent;
            while (above) |bone| : (above = bone.parent) {
                const target = self.node_of[bone.unnamed_0.unnamed_0.typed_id] orelse continue;
                joint.* = for (wanted.items, 0..) |candidate, slot| {
                    if (candidate.node == target) break joined.joints[slot];
                } else continue;
                break;
            }
        }
    }
    return .{
        .index = joined.skin,
        .deformer = deformer,
        .joint_of = joint_of,
        .own_joint = if (own_slot) |slot| joined.joints[slot] else null,
        .to_bind = to_bind,
        .normal_to_bind = c.ufbx_matrix_for_normals(&to_bind),
        .turn_to_bind = unscaled(&to_bind),
        .flips = c.ufbx_matrix_determinant(&to_bind) < 0,
    };
}

fn boneNode(self: *Builder, cluster: *const c.ufbx_skin_cluster) ?u32 {
    const bone: *c.ufbx_node = @as(?*c.ufbx_node, cluster.bone_node) orelse return null;
    return self.node_of[bone.unnamed_0.unnamed_0.typed_id];
}

fn bindOf(cluster: *const c.ufbx_skin_cluster) c.ufbx_matrix {
    return c.ufbx_matrix_mul(&cluster.bind_to_world, &cluster.geometry_to_bone);
}

const Joint = struct { node: u32, inverse: [16]f32 };

/// The skin that holds every one of `wanted`, and where each is in it. A body
/// and its clothes bound to one skeleton share one skin.
fn joinSkin(self: *Builder, name: []const u8, wanted: []const Joint) error{OutOfMemory}!struct { skin: u32, joints: []u16 } {
    const joints = try self.arena.alloc(u16, wanted.len);
    const fresh = try self.arena.alloc(bool, wanted.len);
    const skin_index = search: {
        for (self.skins.items, 0..) |*skin, index| {
            var new: usize = 0;
            const fits = for (wanted, fresh, joints) |joint, *is_new, *at| {
                is_new.* = true;
                for (skin.joints.items, skin.inverse_bind.items, 0..) |node, inverse, slot| {
                    if (node != joint.node) continue;
                    if (!closeColumns(&inverse, &joint.inverse)) continue;
                    is_new.* = false;
                    at.* = @intCast(slot);
                    break;
                }
                if (!is_new.*) continue;
                // The same bone bound another way needs a skin of its own.
                if (std.mem.indexOfScalar(u32, skin.joints.items, joint.node) != null) break false;
                new += 1;
            } else skin.joints.items.len + new <= max_joints;
            if (fits) break :search index;
        }
        try self.skins.append(self.arena, .{ .name = name });
        @memset(fresh, true);
        break :search self.skins.items.len - 1;
    };
    const skin = &self.skins.items[skin_index];
    for (wanted, fresh, joints) |joint, is_new, *at| {
        if (!is_new) continue;
        at.* = @intCast(skin.joints.items.len);
        try skin.joints.append(self.arena, joint.node);
        try skin.inverse_bind.append(self.arena, joint.inverse);
    }
    return .{ .skin = @intCast(skin_index), .joints = joints };
}

fn wearSkin(self: *Builder, skin: *const MeshSkin, vertices: []const Corner, primitive: *glb_writer.Primitive) error{OutOfMemory}!void {
    const joints = try self.arena.alloc([4]u16, vertices.len);
    const weights = try self.arena.alloc([4]f32, vertices.len);
    for (vertices, joints, weights) |corner, *joint, *weight| {
        joint.* = .{ 0, 0, 0, 0 };
        weight.* = .{ 0, 0, 0, 0 };
        if (corner.vertex < skin.deformer.vertices.count) {
            const held = skin.deformer.vertices.data[corner.vertex];
            // ufbx sorts a vertex's weights, the strongest first. Two bones
            // folded into one parent add up.
            for (0..held.num_weights) |offset| {
                const at = @as(usize, held.weight_begin) + offset;
                if (at >= skin.deformer.weights.count) break;
                const entry = skin.deformer.weights.data[at];
                if (entry.cluster_index >= skin.joint_of.len) continue;
                const target = skin.joint_of[entry.cluster_index] orelse continue;
                const amount = fbx.finite(entry.weight);
                if (amount <= 0) continue;
                for (joint, weight) |*slot, *sum| {
                    if (sum.* > 0 and slot.* != target) continue;
                    slot.* = target;
                    sum.* += amount;
                    break;
                }
            }
        }
        const total = weight[0] + weight[1] + weight[2] + weight[3];
        if (total > 1e-6 and std.math.isFinite(total)) {
            for (weight) |*lane| lane.* /= total;
        } else {
            joint.* = .{ skin.own_joint orelse 0, 0, 0, 0 };
            weight.* = .{ 1, 0, 0, 0 };
        }
    }
    primitive.joints = joints;
    primitive.weights = weights;
}

// ─── Morph targets ──────────────────────────────────────────────────────────

pub const Shape = struct { name: []const u8, channel: *c.ufbx_blend_channel, shape: *c.ufbx_blend_shape };

/// The mesh's morph targets. The same list, in the same order, is what a
/// clip's weights are written by.
pub fn shapesOf(self: *Builder, mesh: *const c.ufbx_mesh) Error![]const Shape {
    var shapes: std.ArrayList(Shape) = .empty;
    for (0..mesh.blend_deformers.count) |index| {
        const deformer: *c.ufbx_blend_deformer = mesh.blend_deformers.data[index];
        const deformer_name = fbx.textOf(deformer.unnamed_0.unnamed_0.name);
        for (0..deformer.channels.count) |channel_index| {
            const channel: *c.ufbx_blend_channel = deformer.channels.data[channel_index];
            if (channel.keyframes.count == 0) continue;
            if (shapes.items.len == gltf.max_morph_targets) return self.fail("a mesh in it has more than {d} shapes (morph targets), the most one part of a model may have", .{gltf.max_morph_targets});
            self.left.between_shapes += channel.keyframes.count - 1;
            // Maya writes `blendShape1.smile`.
            var name = fbx.textOf(channel.unnamed_0.unnamed_0.name);
            if (deformer_name.len > 0 and name.len > deformer_name.len + 1 and std.mem.startsWith(u8, name, deformer_name) and name[deformer_name.len] == '.') name = name[deformer_name.len + 1 ..];
            try shapes.append(self.arena, .{ .name = name, .channel = channel, .shape = channel.keyframes.data[channel.keyframes.count - 1].shape });
        }
    }
    return shapes.items;
}

fn targetsOf(self: *Builder, shapes: []const Shape, vertices: []const Corner, skin: ?*const MeshSkin) Error![]const glb_writer.Target {
    const targets = try self.arena.alloc(glb_writer.Target, shapes.len);
    // Where each of the file's vertices went: one becomes several at a seam.
    var highest: u32 = 0;
    for (vertices) |corner| highest = @max(highest, corner.vertex);
    const first = try self.arena.alloc(u32, @as(usize, highest) + 2);
    @memset(first, 0);
    for (vertices) |corner| first[corner.vertex + 1] += 1;
    for (1..first.len) |index| first[index] += first[index - 1];
    const members = try self.arena.alloc(u32, vertices.len);
    const filled = try self.arena.alloc(u32, @as(usize, highest) + 1);
    @memcpy(filled, first[0..filled.len]);
    for (vertices, 0..) |corner, index| {
        members[filled[corner.vertex]] = @intCast(index);
        filled[corner.vertex] += 1;
    }

    // How the shape at hand moves each vertex, and in which it is not zero yet.
    const moves = try self.arena.alloc([3]f32, vertices.len);
    const turns = try self.arena.alloc([3]f32, vertices.len);
    const moved_by = try self.arena.alloc(u32, vertices.len);
    @memset(moved_by, 0);
    var touched: std.ArrayList(u32) = .empty;
    for (targets, shapes, 1..) |*target, shape, turn| {
        touched.clearRetainingCapacity();
        const offsets = shape.shape;
        const has_normals = offsets.normal_offsets.count >= offsets.num_offsets;
        for (0..offsets.num_offsets) |at| {
            const vertex = offsets.offset_vertices.data[at];
            if (vertex > highest or first[vertex] == first[vertex + 1]) continue;
            var delta = offsets.position_offsets.data[at];
            if (skin) |found| delta = vector.transformDirection(&found.to_bind, delta);
            const moved = fbx.vec3(delta);
            var turned: [3]f32 = .{ 0, 0, 0 };
            if (has_normals) {
                var normal = offsets.normal_offsets.data[at];
                if (skin) |found| normal = vector.transformDirection(&found.turn_to_bind, normal);
                turned = fbx.vec3(normal);
            }
            for (members[first[vertex]..first[vertex + 1]]) |index| {
                if (moved_by[index] != turn) try touched.append(self.arena, index);
                moved_by[index] = @intCast(turn);
                moves[index] = moved;
                turns[index] = turned;
            }
        }
        self.shape_points += touched.items.len;
        if (self.shape_points > morph_targets.max_moved) return self.fail("its shapes (morph targets) move more than {d} points in all: too many to load", .{morph_targets.max_moved});
        std.mem.sort(u32, touched.items, {}, std.sort.asc(u32));
        const listed = try self.arena.dupe(u32, touched.items);
        const positions = try self.arena.alloc([3]f32, listed.len);
        for (positions, listed) |*position, index| position.* = moves[index];
        target.* = .{ .vertices = listed, .positions = positions };
        if (!has_normals or listed.len == 0) continue;
        const normals = try self.arena.alloc([3]f32, listed.len);
        for (normals, listed) |*normal, index| normal.* = turns[index];
        target.normals = normals;
    }
    return targets;
}

// ─── Matrices ───────────────────────────────────────────────────────────────

/// ufbx's 3x4 matrix as glTF's sixteen, column by column.
fn columns(matrix: *const c.ufbx_matrix) [16]f32 {
    var out: [16]f32 = undefined;
    for (0..4) |column| {
        for (0..3) |row| out[column * 4 + row] = fbx.finite(matrix.unnamed_0.v[column * 3 + row]);
        out[column * 4 + 3] = if (column == 3) 1 else 0;
    }
    return out;
}

/// Finite, and not flat: something that can be undone.
fn usable(matrix: *const c.ufbx_matrix) bool {
    for (matrix.unnamed_0.v) |lane| {
        if (!std.math.isFinite(lane)) return false;
    }
    const size = c.ufbx_matrix_determinant(matrix);
    return std.math.isFinite(size) and @abs(size) > 1e-18;
}

fn unscaled(matrix: *const c.ufbx_matrix) c.ufbx_matrix {
    var out = matrix.*;
    const size = std.math.cbrt(@abs(c.ufbx_matrix_determinant(matrix)));
    if (!std.math.isFinite(size) or size < 1e-9) return out;
    for (out.unnamed_0.v[0..9]) |*lane| lane.* /= size;
    return out;
}

fn close(left: *const c.ufbx_matrix, right: *const c.ufbx_matrix, tolerance: f64) bool {
    for (left.unnamed_0.v, right.unnamed_0.v) |a, b| {
        if (!(@abs(a - b) <= tolerance * (1 + @abs(a)))) return false;
    }
    return true;
}

fn closeColumns(left: *const [16]f32, right: *const [16]f32) bool {
    for (left, right) |a, b| {
        if (!(@abs(a - b) <= 1e-4 * (1 + @abs(a)))) return false;
    }
    return true;
}
