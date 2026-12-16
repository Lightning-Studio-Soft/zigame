//! **An FBX or an OBJ as a `.glb`** (docs/ASSETS.md → "FBX and OBJ"), through
//! ufbx (vendor/ufbx/PORTING.md). What comes out is in metres with +Y up, like
//! every other model: the hierarchy, the geometry (`fbx_mesh.zig`), skins and
//! morph targets, the materials and their pictures (`fbx_materials.zig`) and
//! the clips (`fbx_anim.zig`). What a game has no use for, or the engine
//! doesn't read, is left out and said once.
//!
//! The file is a stranger's. ufbx is compiled with no way to open a file and
//! is given a ceiling on its memory; the counts below are checked before
//! anything is built from them; and an `.mtl` or a picture is read only
//! through `model_convert.Files`, by a path `gltf.externalPath` accepted.
//!
//! Only the `zigame` executable and the full test binary link ufbx: the import
//! doors reach this through `model_convert.current()`.
const std = @import("std");
pub const c = @import("ufbx");
const gltf = @import("gltf.zig");
const glb_writer = @import("glb_writer.zig");
const model_convert = @import("model_convert.zig");
const mesh_build = @import("fbx_mesh.zig");
const materials = @import("fbx_materials.zig");
const anim = @import("fbx_anim.zig");

const Allocator = std.mem.Allocator;
pub const Error = model_convert.Error;

/// The most of each a file may ask for. A whole city block from a kit is a few
/// thousand nodes and under a million triangles.
pub const max_nodes: usize = 16_384;
pub const max_triangles: usize = 5_000_000;
/// What ufbx may hold at once, its result and its working memory each: a
/// deflated array in a small file can name a thousand times its size.
const max_memory: usize = 1 << 30;

/// Installed by `src/main.zig` (`model_convert.install`).
pub fn convert(arena: Allocator, request: *const model_convert.Request, diag: *gltf.Diag) Error!model_convert.Result {
    if (request.bytes.len == 0) {
        diag.set("the file is empty", .{});
        return error.InvalidModel;
    }
    if (request.bytes.len > gltf.max_file_bytes) {
        diag.set("larger than {d} MB", .{gltf.max_file_bytes >> 20});
        return error.InvalidModel;
    }
    var builder = Builder{ .arena = arena, .request = request, .diag = diag, .stem = std.fs.path.stem(std.fs.path.basename(request.name)) };
    const scene = try builder.load();
    defer c.ufbx_free_scene(scene);
    return builder.build(scene);
}

/// What was left out, counted as it is met and said in one line.
pub const Left = struct {
    lights: usize = 0,
    cameras: usize = 0,
    hidden: usize = 0,
    collision: usize = 0,
    lods: usize = 0,
    curves: usize = 0,
    loose_lines: usize = 0,
    caches: usize = 0,
    constraints: usize = 0,
    between_shapes: usize = 0,
    extra_shapes: usize = 0,
    folded_joints: usize = 0,
    clips: usize = 0,
    /// Maps the engine reads from a `Material`, as "normal wood_n.png".
    maps: std.ArrayList([]const u8) = .empty,
    /// Something whose only colour is its vertices'.
    vertex_colors: bool = false,
};

pub const Builder = struct {
    arena: Allocator,
    request: *const model_convert.Request,
    diag: *gltf.Diag,
    /// The file's name without its extension.
    stem: []const u8,
    scene: *c.ufbx_scene = undefined,

    nodes: std.ArrayList(glb_writer.Node) = .empty,
    children: std.ArrayList(std.ArrayList(u32)) = .empty,
    /// By ufbx `typed_id`: the node written for it, if any.
    node_of: []?u32 = &.{},
    meshes: std.ArrayList(glb_writer.Mesh) = .empty,
    skins: std.ArrayList(mesh_build.SkinBuild) = .empty,
    materials: materials.Store = .{},
    animations: []const glb_writer.Animation = &.{},

    left: Left = .{},
    warnings: std.ArrayList([]const u8) = .empty,
    missing_mtl: ?[]const u8 = null,
    found_mtl: bool = false,

    pub fn fail(self: *Builder, comptime fmt: []const u8, args: anytype) Error {
        self.diag.set(fmt, args);
        return error.InvalidModel;
    }

    pub fn warn(self: *Builder, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
        try self.warnings.append(self.arena, try std.fmt.allocPrint(self.arena, fmt, args));
    }

    // ─── Reading ────────────────────────────────────────────────────────

    fn load(self: *Builder) Error!*c.ufbx_scene {
        const is_obj = self.request.format == .obj;
        var opts = std.mem.zeroes(c.ufbx_load_opts);
        opts.temp_allocator.memory_limit = max_memory;
        opts.result_allocator.memory_limit = max_memory;
        opts.file_format = if (is_obj) c.UFBX_FILE_FORMAT_OBJ else c.UFBX_FILE_FORMAT_FBX;
        opts.filename = stringOf(self.request.name);
        // An `.obj` opens its `.mtl`, and nothing else is ever opened.
        opts.load_external_files = is_obj;
        opts.ignore_missing_external_files = true;
        opts.obj_search_mtl_by_filename = true;
        opts.open_file_cb = .{ .@"fn" = openFile, .user = self };
        // The reader walks 64 levels; one is the root ufbx adds.
        opts.node_depth_limit = gltf.max_node_depth - 1;
        opts.generate_missing_normals = true;
        opts.normalize_normals = true;
        opts.clean_skin_weights = true;
        opts.use_blender_pbr_material = true;
        // Metres and +Y up, in the geometry itself: a bone or a node scaled
        // by 0.01 would leave every child a game attaches a hundredth its size.
        opts.target_axes = c.ufbx_axes_right_handed_y_up;
        opts.target_unit_meters = 1;
        opts.space_conversion = c.UFBX_SPACE_CONVERSION_MODIFY_GEOMETRY;
        opts.geometry_transform_handling = c.UFBX_GEOMETRY_TRANSFORM_HANDLING_MODIFY_GEOMETRY;
        opts.inherit_mode_handling = c.UFBX_INHERIT_MODE_HANDLING_COMPENSATE;

        var err = std.mem.zeroes(c.ufbx_error);
        const scene: ?*c.ufbx_scene = c.ufbx_load_memory(self.request.bytes.ptr, self.request.bytes.len, &opts, &err);
        return scene orelse {
            if (err.type == c.UFBX_ERROR_OUT_OF_MEMORY) return error.OutOfMemory;
            return self.fail("{s}", .{describeError(&err)});
        };
    }

    /// ufbx asks for an `.mtl`: answered from beside the model, by the same
    /// rule as every file a model names.
    fn openFile(user: ?*anyopaque, stream: [*c]c.ufbx_stream, path: [*c]const u8, path_len: usize, info: [*c]const c.ufbx_open_file_info) callconv(.c) bool {
        const self: *Builder = @ptrCast(@alignCast(user.?));
        if (info.*.type != c.UFBX_OPEN_FILE_OBJ_MTL) return false;
        // As the `.obj` wrote it, or the name ufbx makes from the model's own.
        const written: []const u8 = if (info.*.original_filename.size > 0)
            @as([*]const u8, @ptrCast(info.*.original_filename.data.?))[0..info.*.original_filename.size]
        else
            path[0..path_len];
        const base = baseName(written);
        const bytes = (self.readBeside(written) catch null) orelse
            (if (base.len < written.len) self.readBeside(base) catch null else null) orelse
            {
                // The first name asked for is the one the file gave; what ufbx
                // tries after it is a guess nobody would know.
                if (self.missing_mtl == null) self.missing_mtl = self.arena.dupe(u8, base) catch null;
                return false;
            };
        self.found_mtl = true;
        return c.ufbx_open_memory(stream, bytes.ptr, bytes.len, null, null);
    }

    /// The file `path` names beside the model (a path as an exporter wrote
    /// it), or null when there is none or it points elsewhere.
    pub fn readBeside(self: *Builder, path: []const u8) error{OutOfMemory}!?[]u8 {
        const files = self.request.files orelse return null;
        const inside = try self.insidePath(path) orelse return null;
        return files.loadFn(files.ctx, self.arena, inside) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
    }

    /// `path` held to `gltf.externalPath`'s rule: inside the model's folder,
    /// or null.
    pub fn insidePath(self: *Builder, path: []const u8) error{OutOfMemory}!?[]const u8 {
        if (path.len == 0 or path.len > 1024) return null;
        const uri = try glb_writer.uriOf(self.arena, path);
        return switch (try gltf.externalPath(self.arena, uri)) {
            .path => |inside| inside,
            .refused => null,
        };
    }

    // ─── Building ───────────────────────────────────────────────────────

    fn build(self: *Builder, scene: *c.ufbx_scene) Error!model_convert.Result {
        self.scene = scene;
        const scene_nodes = scene.unnamed_0.unnamed_0.nodes;
        if (scene_nodes.count > max_nodes) return self.fail("{d} nodes; an import takes at most {d}", .{ scene_nodes.count, max_nodes });
        try self.materials.init(self);
        try self.placeNodes();
        try mesh_build.buildAll(self);
        self.animations = try anim.buildAll(self);
        for (self.nodes.items, self.children.items) |*node, list| node.children = list.items;

        var roots: std.ArrayList(u32) = .empty;
        const parented = try self.arena.alloc(bool, self.nodes.items.len);
        @memset(parented, false);
        for (self.children.items) |list| {
            for (list.items) |child| parented[child] = true;
        }
        for (parented, 0..) |has_parent, index| {
            if (!has_parent) try roots.append(self.arena, @intCast(index));
        }
        const skins = try self.arena.alloc(glb_writer.Skin, self.skins.items.len);
        for (skins, self.skins.items) |*out, *skin| out.* = .{ .name = skin.name, .joints = skin.joints.items, .inverse_bind = skin.inverse_bind.items };

        if (self.meshes.items.len == 0 and self.animations.len == 0) {
            return self.fail("it holds no mesh and no clip", .{});
        }
        const document = glb_writer.Document{
            .generator = "zigame (from " ++ "FBX or OBJ, read by ufbx)",
            .nodes = self.nodes.items,
            .roots = roots.items,
            .meshes = self.meshes.items,
            .skins = skins,
            .images = self.materials.images.items,
            .materials = self.materials.list.items,
            .animations = self.animations,
        };
        const glb = glb_writer.encode(self.arena, &document) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLarge => return self.fail("as a .glb it is larger than {d} MB", .{gltf.max_file_bytes >> 20}),
        };
        try self.sayWhatWasLeft();
        return .{ .glb = glb, .metres = self.request.format == .fbx, .warnings = self.warnings.items };
    }

    /// Every node a game has a use for, in the file's order.
    fn placeNodes(self: *Builder) Error!void {
        const scene = self.scene.unnamed_0.unnamed_0;
        const count = scene.nodes.count;
        self.node_of = try self.arena.alloc(?u32, count);
        @memset(self.node_of, null);
        const skip_tree = try self.arena.alloc(bool, count);
        @memset(skip_tree, false);
        const skip_mesh = try self.arena.alloc(bool, count);
        @memset(skip_mesh, false);
        try self.findLevelsOfDetail(skip_tree);

        // A file whose every mesh is hidden was hidden by its exporter.
        var any_visible = false;
        for (0..count) |index| {
            const node: *c.ufbx_node = scene.nodes.data[index];
            if (node.mesh != null and node.visible and !isCollision(nameOf(node))) any_visible = true;
        }

        // ufbx lists a parent before its children.
        for (0..count) |index| {
            const node: *c.ufbx_node = scene.nodes.data[index];
            const parent: ?*c.ufbx_node = node.parent;
            if (parent) |above| {
                if (skip_tree[above.unnamed_0.unnamed_0.typed_id]) skip_tree[index] = true;
            }
            if (skip_tree[index]) {
                if (node.mesh != null) self.left.lods += 1;
                continue;
            }
            if (node.light != null) self.left.lights += 1;
            if (node.camera != null) self.left.cameras += 1;
            if (node.mesh != null) {
                if (isCollision(nameOf(node))) {
                    self.left.collision += 1;
                    skip_mesh[index] = true;
                } else if (!node.visible and any_visible) {
                    self.left.hidden += 1;
                    skip_mesh[index] = true;
                }
            }
            const is_leaf = node.children.count == 0;
            if (node.is_root) {
                // The root ufbx adds is nothing unless it turns or scales.
                if (isIdentity(&node.local_transform)) continue;
            } else if (is_leaf and (skip_mesh[index] or (node.mesh == null and (node.light != null or node.camera != null)))) {
                continue;
            }
            const written: u32 = @intCast(self.nodes.items.len);
            const local = cleanTransform(&node.local_transform);
            const named = nameOf(node);
            try self.nodes.append(self.arena, .{
                .name = if (named.len > 0) named else if (node.is_root or node.mesh != null) self.stem else "",
                .translation = local.translation,
                .rotation = local.rotation,
                .scale = local.scale,
            });
            try self.children.append(self.arena, .empty);
            self.node_of[index] = written;
            if (parent) |above| {
                if (self.node_of[above.unnamed_0.unnamed_0.typed_id]) |parent_index| {
                    try self.children.items[parent_index].append(self.arena, written);
                }
            }
            if (skip_mesh[index]) node.mesh = null;
        }

        self.left.curves = scene.line_curves.count + scene.nurbs_curves.count + scene.nurbs_surfaces.count;
        self.left.caches = scene.cache_deformers.count;
        self.left.constraints = scene.constraints.count;
    }

    /// Only the most detailed of each set is kept: an LOD group's first child,
    /// or the `_LOD0` among siblings named `_LOD0`, `_LOD1`, ...
    fn findLevelsOfDetail(self: *Builder, skip_tree: []bool) Error!void {
        const scene_nodes = self.scene.unnamed_0.unnamed_0.nodes;
        var best: std.StringHashMapUnmanaged(void) = .empty;
        for (0..scene_nodes.count) |index| {
            const node: *c.ufbx_node = scene_nodes.data[index];
            if (node.attrib_type == c.UFBX_ELEMENT_LOD_GROUP) {
                for (1..@max(node.children.count, 1)) |child| skip_tree[node.children.data[child].*.unnamed_0.unnamed_0.typed_id] = true;
            }
            const level = lodOf(nameOf(node)) orelse continue;
            if (level.number == 0) try best.put(self.arena, try self.lodKey(node, level.stem), {});
        }
        if (best.count() == 0) return;
        for (0..scene_nodes.count) |index| {
            const node: *c.ufbx_node = scene_nodes.data[index];
            const level = lodOf(nameOf(node)) orelse continue;
            if (level.number > 0 and best.contains(try self.lodKey(node, level.stem))) skip_tree[index] = true;
        }
    }

    fn lodKey(self: *Builder, node: *const c.ufbx_node, stem: []const u8) error{OutOfMemory}![]const u8 {
        const parent: ?*c.ufbx_node = node.parent;
        const above = if (parent) |found| found.unnamed_0.unnamed_0.typed_id else std.math.maxInt(u32);
        return std.fmt.allocPrint(self.arena, "{d}/{s}", .{ above, stem });
    }

    fn sayWhatWasLeft(self: *Builder) Error!void {
        // An `.obj` that names no materials file never had any: nothing is missing.
        const named = std.mem.indexOf(u8, self.request.bytes, "mtllib") != null;
        if (self.missing_mtl != null and named and !self.found_mtl) {
            const name = self.missing_mtl.?;
            try self.warn("materials file {s} wasn't found beside the model, so it has no colours or textures", .{name});
        }
        const left = &self.left;
        var said: std.Io.Writer.Allocating = .init(self.arena);
        const out = &said.writer;
        const rows = [_]struct { count: usize, one: []const u8, many: []const u8 }{
            .{ .count = left.lights, .one = "light", .many = "lights" },
            .{ .count = left.cameras, .one = "camera", .many = "cameras" },
            .{ .count = left.lods, .one = "mesh of a lower level of detail", .many = "meshes of lower levels of detail" },
            .{ .count = left.collision, .one = "collision mesh (UCX_, UBX_, USP_, UCP_)", .many = "collision meshes (UCX_, UBX_, USP_, UCP_)" },
            .{ .count = left.hidden, .one = "hidden mesh", .many = "hidden meshes" },
            .{ .count = left.curves, .one = "curve or NURBS surface", .many = "curves or NURBS surfaces" },
            .{ .count = left.loose_lines, .one = "loose edge or point", .many = "loose edges or points" },
            .{ .count = left.caches, .one = "geometry cache", .many = "geometry caches" },
            .{ .count = left.constraints, .one = "constraint", .many = "constraints" },
            .{ .count = left.between_shapes, .one = "in-between shape", .many = "in-between shapes" },
            .{ .count = left.extra_shapes, .one = "morph target past the 64th", .many = "morph targets past the 64th" },
            .{ .count = left.clips, .one = "clip past what the engine loads", .many = "clips past what the engine loads" },
        };
        var any = false;
        for (rows) |row| {
            if (row.count == 0) continue;
            out.print("{s}{d} {s}", .{ if (any) ", " else "left out: ", row.count, if (row.count == 1) row.one else row.many }) catch return error.OutOfMemory;
            any = true;
        }
        if (left.maps.items.len > 0) {
            out.writeAll(if (any) "; " else "") catch return error.OutOfMemory;
            out.writeAll("of its textures a model draws only the base colour, so these are for a Material: ") catch return error.OutOfMemory;
            const shown = @min(left.maps.items.len, 6);
            for (left.maps.items[0..shown], 0..) |name, index| out.print("{s}{s}", .{ if (index > 0) ", " else "", name }) catch return error.OutOfMemory;
            if (left.maps.items.len > shown) out.print(" and {d} more", .{left.maps.items.len - shown}) catch return error.OutOfMemory;
            any = true;
        }
        if (left.folded_joints > 0) {
            out.print("{s}{d} bones past the 256 one mesh can have were folded into their parents", .{ if (any) "; " else "", left.folded_joints }) catch return error.OutOfMemory;
            any = true;
        }
        if (left.vertex_colors) {
            out.print("{s}its vertex colours are kept, but only an Outline and a custom shader read them: give it a Material for its colour", .{if (any) "; " else ""}) catch return error.OutOfMemory;
            any = true;
        }
        if (any) try self.warnings.append(self.arena, said.written());
    }
};

// ─── Small readers of ufbx's types ──────────────────────────────────────────

pub fn textOf(string: c.ufbx_string) []const u8 {
    if (string.length == 0) return "";
    return string.data[0..string.length];
}

fn stringOf(text: []const u8) c.ufbx_string {
    return .{ .data = text.ptr, .length = text.len };
}

pub fn nameOf(node: *const c.ufbx_node) []const u8 {
    return textOf(node.unnamed_0.unnamed_0.name);
}

/// The last part of a path from any system: an exporter writes its own.
pub fn baseName(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfAny(u8, path, "/\\") orelse return path;
    return path[slash + 1 ..];
}

/// Unreal's names for the shapes a body collides with (and what Blender's
/// exporters for it write).
fn isCollision(name: []const u8) bool {
    for ([_][]const u8{ "UCX_", "UBX_", "USP_", "UCP_" }) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return true;
    }
    return false;
}

const Level = struct { stem: []const u8, number: u32 };

fn lodOf(name: []const u8) ?Level {
    var end = name.len;
    while (end > 0 and std.ascii.isDigit(name[end - 1])) end -= 1;
    if (end == name.len or end < 4) return null;
    if (!std.ascii.eqlIgnoreCase(name[end - 3 .. end], "lod")) return null;
    if (name[end - 4] != '_' and name[end - 4] != '.' and name[end - 4] != ' ') return null;
    return .{ .stem = name[0 .. end - 4], .number = std.fmt.parseInt(u32, name[end..], 10) catch return null };
}

pub fn finite(value: f64) f32 {
    const narrow: f32 = @floatCast(value);
    return if (std.math.isFinite(narrow)) narrow else 0;
}

pub fn vec3(value: c.ufbx_vec3) [3]f32 {
    return .{ finite(value.unnamed_0.v[0]), finite(value.unnamed_0.v[1]), finite(value.unnamed_0.v[2]) };
}

/// A unit quaternion, or no turn at all from one that isn't a rotation.
pub fn quat(value: c.ufbx_quat) [4]f32 {
    const lanes = value.unnamed_0.v;
    const length = @sqrt(lanes[0] * lanes[0] + lanes[1] * lanes[1] + lanes[2] * lanes[2] + lanes[3] * lanes[3]);
    if (!std.math.isFinite(length) or length < 1e-9) return .{ 0, 0, 0, 1 };
    return .{ finite(lanes[0] / length), finite(lanes[1] / length), finite(lanes[2] / length), finite(lanes[3] / length) };
}

pub const Local = struct { translation: [3]f32, rotation: [4]f32, scale: [3]f32 };

pub fn cleanTransform(transform: *const c.ufbx_transform) Local {
    return .{ .translation = vec3(transform.translation), .rotation = quat(transform.rotation), .scale = vec3(transform.scale) };
}

fn isIdentity(transform: *const c.ufbx_transform) bool {
    const local = cleanTransform(transform);
    for (local.translation) |lane| if (@abs(lane) > 1e-6) return false;
    for (local.rotation[0..3]) |lane| if (@abs(lane) > 1e-6) return false;
    for (local.scale) |lane| if (@abs(lane - 1) > 1e-6) return false;
    return true;
}

/// ufbx's own words for what is wrong, with the place it names.
fn describeError(err: *const c.ufbx_error) []const u8 {
    return switch (err.type) {
        c.UFBX_ERROR_TRUNCATED_FILE => "the file is cut short",
        c.UFBX_ERROR_EMPTY_FILE => "the file is empty",
        c.UFBX_ERROR_UNRECOGNIZED_FILE_FORMAT => "it isn't an FBX or OBJ file",
        c.UFBX_ERROR_MEMORY_LIMIT, c.UFBX_ERROR_ALLOCATION_LIMIT => "it would take more than 1 GB of memory to read",
        c.UFBX_ERROR_NODE_DEPTH_LIMIT => "its nodes are nested deeper than the 64 levels the engine walks",
        c.UFBX_ERROR_UNSUPPORTED_VERSION => "its FBX version isn't one that can be read",
        c.UFBX_ERROR_BAD_INDEX => "its faces name vertices it doesn't have",
        else => if (err.description.length > 0) textOf(err.description) else "it couldn't be read",
    };
}

test {
    _ = @import("fbx_tests.zig");
    _ = @import("fbx_vector.zig");
}
