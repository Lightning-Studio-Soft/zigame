//! **A model written the way the engine doesn't read, rewritten as one it
//! does** (docs/ASSETS.md → "Compressed models"). It happens once, when the
//! model is imported, so a game, the browser build and a packaged game carry no
//! decoder: what they load is a plain `.glb`.
//!
//! `look` says what is in a file; `convert` undoes it:
//!
//! - Draco geometry, meshopt buffers, KTX2 and WebP pictures are unpacked, the
//!   pictures to PNG.
//! - Triangle strips and fans become triangles, `EXT_mesh_gpu_instancing`
//!   becomes a node for each copy, and of more than four bones to a vertex the
//!   four that pull hardest stay.
//!
//! Everything else in the file (nodes, skins, clips, materials, extensions
//! this doesn't know) is carried over as it was.
const std = @import("std");
const gltf = @import("../gltf.zig");
const glb_writer = @import("../glb_writer.zig");
const model_convert = @import("../model_convert.zig");
const png = @import("../../image/png.zig");
const Budget = @import("budget.zig").Budget;
const draco = @import("draco.zig");
const ktx2 = @import("ktx2.zig");
const webp = @import("webp.zig");
const tree_mod = @import("gltf_tree.zig");

const Allocator = std.mem.Allocator;
const Tree = tree_mod.Tree;
const ObjectMap = tree_mod.ObjectMap;
const Value = tree_mod.Value;
const arrayIn = tree_mod.arrayIn;
const extensionIn = tree_mod.extensionIn;
const intIn = tree_mod.intIn;
const objectIn = tree_mod.objectIn;
const stringIn = tree_mod.stringIn;
pub const Error = tree_mod.Error;

const draco_name = "KHR_draco_mesh_compression";
const ktx2_name = "KHR_texture_basisu";
const webp_name = "EXT_texture_webp";
const instancing_name = "EXT_mesh_gpu_instancing";

/// Most nodes a file's instancing may become.
pub const max_copies = 65536;

/// What in a file the engine doesn't read as it is, counted.
pub const Found = struct {
    draco: usize = 0,
    meshopt: usize = 0,
    ktx2: usize = 0,
    webp: usize = 0,
    strips: usize = 0,
    instances: usize = 0,
    weights: usize = 0,

    const keys = @typeInfo(Found).@"struct".field_names;

    pub fn any(self: Found) bool {
        inline for (keys) |key| if (@field(self, key) > 0) return true;
        return false;
    }

    /// "Draco geometry, WebP textures and triangle strips".
    pub fn format(self: Found, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const names = [_][]const u8{
            "Draco geometry",  "meshopt buffers",  "KTX2 textures",                    "WebP textures",
            "triangle strips", "instanced meshes", "more than four bones to a vertex",
        };
        var left: usize = 0;
        inline for (keys) |key| left += @intFromBool(@field(self, key) > 0);
        var first = true;
        inline for (keys, names) |key, name| if (@field(self, key) > 0) {
            if (!first) try writer.writeAll(if (left == 1) " and " else ", ");
            try writer.writeAll(name);
            first = false;
            left -= 1;
        };
    }
};

pub const Result = struct {
    glb: []const u8,
    found: Found,
};

/// What in the model in `bytes` (a `.glb`, or a `.gltf`'s JSON) has to be
/// undone. A file that cannot be read has nothing: the reader says why.
pub fn look(allocator: Allocator, bytes: []const u8) error{OutOfMemory}!Found {
    return lookAt(allocator, bytes, false);
}

/// The same from the JSON alone; `has_bin` says a binary part follows it, which
/// is where a file that can be read both ways keeps its plain copy.
pub fn lookAt(allocator: Allocator, bytes: []const u8, has_bin: bool) error{OutOfMemory}!Found {
    var budget = Budget.init(allocator);
    var arena = std.heap.ArenaAllocator.init(budget.allocator());
    defer arena.deinit();
    var diag = gltf.Diag{};
    var tree = Tree.open(arena.allocator(), &budget, &diag, bytes, null) catch |err| switch (err) {
        error.OutOfMemory => return if (budget.hitLimit()) .{} else error.OutOfMemory,
        else => return .{},
    };
    if (has_bin) tree.bin = "";
    return found(&tree);
}

/// The model in `bytes` as a plain `.glb` in `arena`, or null when there is
/// nothing to undo. `files` reads what a `.gltf` keeps beside itself, all of
/// which ends up inside the `.glb`.
pub fn convert(arena: Allocator, budget: *Budget, bytes: []const u8, files: ?gltf.Resolver, diag: *gltf.Diag) Error!?Result {
    return convertSharing(arena, budget, bytes, files, null, diag);
}

/// The same, with each picture that was a file of its own offered to
/// `share.shareFn`, so the models of a kit go on sharing it.
pub fn convertSharing(arena: Allocator, budget: *Budget, bytes: []const u8, files: ?gltf.Resolver, share: ?model_convert.Files, diag: *gltf.Diag) Error!?Result {
    return convertWithin(arena, budget, bytes, files, share, diag) catch |err| {
        if (err == error.OutOfMemory and budget.hitLimit()) {
            diag.set("unpacked it takes more memory than one import may", .{});
            return error.TooComplex;
        }
        if (err == error.TooComplex and diag.message().len == 0) diag.set("unpacked it is more than one import may take", .{});
        return err;
    };
}

fn convertWithin(arena: Allocator, budget: *Budget, bytes: []const u8, files: ?gltf.Resolver, share: ?model_convert.Files, diag: *gltf.Diag) Error!?Result {
    var tree = try Tree.open(arena, budget, diag, bytes, files);
    const all = found(&tree);
    if (!all.any()) return null;
    var work = Work{ .tree = &tree, .arena = arena, .share = share };
    for (tree.list("meshes")) |*mesh| {
        if (mesh.* != .object) continue;
        for (arrayIn(&mesh.object, "primitives")) |*primitive| {
            if (primitive.* != .object) continue;
            try work.undoDraco(&primitive.object);
            try work.undoStrip(&primitive.object);
            try work.undoWeights(&primitive.object);
        }
    }
    try work.undoPictures();
    try work.undoInstances();
    try work.retireAccessors();
    const undone = [_][]const u8{ draco_name, ktx2_name, webp_name, instancing_name } ++ tree_mod.meshopt_names;
    return .{ .glb = try tree.finish(&undone), .found = all };
}

fn found(tree: *Tree) Found {
    var all = Found{};
    for (tree.list("meshes")) |*mesh| {
        if (mesh.* != .object) continue;
        for (arrayIn(&mesh.object, "primitives")) |*primitive| {
            if (primitive.* != .object) continue;
            const object = &primitive.object;
            if (packedPrimitive(tree, object) != null) all.draco += 1;
            if (isStrip(object)) all.strips += 1;
            if (objectIn(object, "attributes")) |attributes| {
                if (attributes.contains("JOINTS_1") and attributes.contains("WEIGHTS_1")) all.weights += 1;
            }
        }
    }
    for (tree.list("bufferViews")) |*view| {
        if (view.* == .object and tree.packedView(&view.object) != null) all.meshopt += 1;
    }
    for (tree.list("textures")) |*texture| {
        if (texture.* != .object) continue;
        const packed_picture = packedPicture(tree, &texture.object) orelse continue;
        switch (packed_picture.kind) {
            .ktx2 => all.ktx2 += 1,
            .webp => all.webp += 1,
            .plain => {},
        }
    }
    for (tree.list("nodes")) |*node| {
        if (node.* == .object and extensionIn(&node.object, instancing_name) != null) all.instances += 1;
    }
    // A file can ask for one it has no use for, and is refused for asking.
    if (tree.uses("extensionsRequired", draco_name)) all.draco = @max(all.draco, 1);
    for (tree_mod.meshopt_names) |name| if (tree.uses("extensionsRequired", name)) {
        all.meshopt = @max(all.meshopt, 1);
    };
    if (tree.uses("extensionsRequired", ktx2_name)) all.ktx2 = @max(all.ktx2, 1);
    if (tree.uses("extensionsRequired", webp_name)) all.webp = @max(all.webp, 1);
    if (tree.uses("extensionsRequired", instancing_name)) all.instances = @max(all.instances, 1);
    return all;
}

/// The Draco half of a primitive, when it is the only half with data.
fn packedPrimitive(tree: *const Tree, primitive: *const ObjectMap) ?*ObjectMap {
    const how = extensionIn(primitive, draco_name) orelse return null;
    if (tree.uses("extensionsRequired", draco_name)) return how;
    if (primitive.get("indices")) |index| if (isEmpty(tree, index)) return how;
    const attributes = objectIn(primitive, "attributes") orelse return how;
    for (attributes.values()) |index| if (isEmpty(tree, index)) return how;
    return null;
}

/// Whether an accessor says nothing of where its numbers are.
fn isEmpty(tree: *const Tree, index: Value) bool {
    const accessors = tree.list("accessors");
    if (index != .integer or index.integer < 0 or index.integer >= accessors.len) return false;
    const accessor = accessors[@intCast(index.integer)];
    return accessor == .object and !accessor.object.contains("bufferView") and !accessor.object.contains("sparse");
}

const strip_mode = 5;
const fan_mode = 6;

fn isStrip(primitive: *const ObjectMap) bool {
    const mode = intIn(primitive, "mode") orelse return false;
    return mode == strip_mode or mode == fan_mode;
}

const PictureKind = enum { plain, ktx2, webp };
const PackedPicture = struct { image: usize, kind: PictureKind };

/// Which picture of a texture has to be unpacked; null when it has a plain one.
fn packedPicture(tree: *Tree, texture: *const ObjectMap) ?PackedPicture {
    if (intIn(texture, "source")) |source| {
        const kind = pictureKind(tree, source) orelse return null;
        return if (kind == .plain) null else .{ .image = @intCast(source), .kind = kind };
    }
    // WebP first: of the two it loses less.
    for ([_][]const u8{ webp_name, ktx2_name }, [_]PictureKind{ .webp, .ktx2 }) |name, kind| {
        const source = intIn(extensionIn(texture, name) orelse continue, "source") orelse continue;
        if (source >= 0 and source < tree.list("images").len) return .{ .image = @intCast(source), .kind = kind };
    }
    return null;
}

/// What an image says it is, or what its bytes are when they are at hand.
fn pictureKind(tree: *Tree, index: i64) ?PictureKind {
    const images = tree.list("images");
    if (index < 0 or index >= images.len or images[@intCast(index)] != .object) return null;
    const image = &images[@intCast(index)].object;
    if (stringIn(image, "mimeType")) |mime| {
        if (std.ascii.eqlIgnoreCase(mime, "image/ktx2")) return .ktx2;
        if (std.ascii.eqlIgnoreCase(mime, "image/webp")) return .webp;
    }
    if (stringIn(image, "uri")) |uri| {
        const start = uri[0..@min(uri.len, 32)];
        if (std.ascii.endsWithIgnoreCase(uri, ".ktx2") or std.ascii.startsWithIgnoreCase(start, "data:image/ktx2")) return .ktx2;
        if (std.ascii.endsWithIgnoreCase(uri, ".webp") or std.ascii.startsWithIgnoreCase(start, "data:image/webp")) return .webp;
        return .plain;
    }
    const view = intIn(image, "bufferView") orelse return .plain;
    if (view < 0 or view >= tree.views.items.len) return .plain;
    const bytes = tree.view(@intCast(view)) catch return .plain;
    return if (webp.is(bytes)) .webp else if (std.mem.startsWith(u8, bytes, &ktx2.signature)) .ktx2 else .plain;
}

const Work = struct {
    tree: *Tree,
    arena: Allocator,
    /// Draco data several primitives share is unpacked once.
    unpacked: std.ArrayList(Unpacked) = .empty,
    /// Accessors something else took the place of.
    replaced: std.ArrayList(usize) = .empty,
    /// Where pictures that are files of their own may stay files.
    share: ?model_convert.Files = null,

    const Unpacked = struct { view: usize, attributes: []const struct { id: u32, accessor: usize }, indices: usize };
    const Named = @typeInfo(@FieldType(Unpacked, "attributes")).pointer.child;

    // ─── Geometry ────────────────────────────────────────────────────────

    fn undoDraco(self: *Work, primitive: *ObjectMap) Error!void {
        defer tree_mod.dropExtensionIn(primitive, draco_name) catch {};
        const how = packedPrimitive(self.tree, primitive) orelse return;
        const tree = self.tree;
        const view = try tree.sizeIn(how, "bufferView", null);
        const ids = objectIn(how, "attributes") orelse return tree.fail(error.InvalidModel, "its Draco geometry names no attributes", .{});
        const attributes = objectIn(primitive, "attributes") orelse return tree.fail(error.InvalidModel, "a mesh has no attributes", .{});
        const before: ?usize = if (primitive.get("indices") != null) try tree.sizeIn(primitive, "indices", null) else null;
        const unpacked = try self.geometry(view, ids, attributes, before);
        for (ids.keys(), 0..) |name, index| {
            const id = try tree.sizeIn(ids, name, null);
            const accessor = for (unpacked.attributes) |each| {
                if (each.id == id) break each.accessor;
            } else return tree.fail(error.InvalidModel, "its Draco geometry has no {s}", .{ids.keys()[index]});
            try attributes.put(self.arena, name, .{ .integer = @intCast(accessor) });
        }
        try primitive.put(self.arena, "indices", .{ .integer = @intCast(unpacked.indices) });
        // Whatever the primitive was, the decoder gives whole triangles.
        _ = primitive.orderedRemove("mode");
    }

    fn geometry(self: *Work, view: usize, ids: *const ObjectMap, attributes: *const ObjectMap, indices_before: ?usize) Error!Unpacked {
        const tree = self.tree;
        known: for (self.unpacked.items) |each| {
            if (each.view != view) continue;
            for (ids.keys()) |name| {
                const id = try tree.sizeIn(ids, name, null);
                for (each.attributes) |attribute| {
                    if (attribute.id == id) break;
                } else continue :known;
            }
            return each;
        }
        var scratch = std.heap.ArenaAllocator.init(tree.budget.allocator());
        defer scratch.deinit();
        const mesh = draco.decode(scratch.allocator(), tree.budget, try tree.view(view)) catch |err| return tree.failDecode(err, "the Draco geometry in bufferViews[{d}]", view);
        const named = try self.arena.alloc(Named, ids.count());
        for (ids.keys(), named) |name, *slot| {
            const id = try tree.sizeIn(ids, name, null);
            const attribute = mesh.attribute(@intCast(id)) orelse return tree.fail(error.InvalidModel, "its Draco geometry has no {s}", .{name});
            const before: ?usize = if (attributes.get(name) != null) try tree.sizeIn(attributes, name, null) else null;
            slot.* = .{ .id = @intCast(id), .accessor = try self.attributeAccessor(attribute, mesh.point_count, name, before) };
        }
        const corners = @as([*]const u32, @ptrCast(mesh.triangles.ptr))[0 .. mesh.triangles.len * 3];
        const result = Unpacked{ .view = view, .attributes = named, .indices = try tree.addIndices(corners) };
        if (indices_before) |index| try self.replaced.append(self.arena, index);
        try self.unpacked.append(self.arena, result);
        return result;
    }

    /// One attribute of a decoded mesh, kept as the accessor it stands in for
    /// says it is.
    fn attributeAccessor(self: *Work, attribute: *const draco.Attribute, count: usize, name: []const u8, before: ?usize) Error!usize {
        const tree = self.tree;
        const index = before orelse return tree.fail(error.InvalidModel, "its Draco geometry has a {s} its mesh does not", .{name});
        const wanted = try tree.item("accessors", index);
        const kind = try tree.component(wanted);
        const across = try tree.width(wanted);
        if (across != attribute.components) return tree.fail(error.InvalidModel, "its Draco {s} has {d} numbers where {d} belong", .{ name, attribute.components, across });
        const scaled = if (wanted.get("normalized")) |value| value == .bool and value.bool else false;
        const type_name = stringIn(wanted, "type").?;
        const had_bounds = wanted.contains("min") or wanted.contains("max");

        const packed_size = kind.size() * across;
        // A vertex's numbers start on four bytes.
        const stride = (packed_size + 3) / 4 * 4;
        const total = std.math.mul(usize, count, stride) catch return error.TooComplex;
        try tree.budget.spend(total);
        const bytes = try self.arena.alloc(u8, total);
        @memset(bytes, 0);
        const same = sameNumber(attribute.number, kind);
        for (0..count) |point| {
            const from = attribute.at(point);
            const to = bytes[point * stride ..][0..packed_size];
            if (same) {
                @memcpy(to, from);
                continue;
            }
            const size = attribute.number.size();
            for (0..across) |column| {
                var value = numberOf(attribute.number, from[column * size ..][0..size]);
                if (kind == .float and attribute.normalized) value /= mostOf(attribute.number);
                if (kind != .float and scaled and attribute.number == .f32) value *= kind.most();
                kind.write(to[column * kind.size() ..], value);
            }
        }
        const made = try tree.addAccessor(bytes, if (stride == packed_size) null else stride, kind, type_name, count);
        const object = try tree.item("accessors", made);
        if (scaled) try object.put(self.arena, "normalized", .{ .bool = true });
        if (had_bounds or std.mem.eql(u8, name, "POSITION")) try self.putBounds(object, bytes, stride, kind, across);
        try self.replaced.append(self.arena, index);
        return made;
    }

    fn putBounds(self: *Work, accessor: *ObjectMap, bytes: []const u8, stride: usize, kind: Tree.Component, across: usize) Error!void {
        if (bytes.len == 0) return;
        var least: [4]f64 = @splat(std.math.inf(f64));
        var most: [4]f64 = @splat(-std.math.inf(f64));
        var at: usize = 0;
        while (at < bytes.len) : (at += stride) for (0..across) |column| {
            const value = kind.read(bytes[at + column * kind.size() ..]);
            least[column] = @min(least[column], value);
            most[column] = @max(most[column], value);
        };
        for ([_][]const u8{ "min", "max" }, [_]*const [4]f64{ &least, &most }) |name, values| {
            var list = std.json.Array.init(self.arena);
            for (values[0..across]) |value| {
                if (!std.math.isFinite(value)) return;
                try list.append(.{ .float = value });
            }
            try accessor.put(self.arena, name, .{ .array = list });
        }
    }

    fn undoStrip(self: *Work, primitive: *ObjectMap) Error!void {
        if (!isStrip(primitive)) return;
        const tree = self.tree;
        const fan = intIn(primitive, "mode").? == fan_mode;
        const corners = if (primitive.get("indices") != null) listed: {
            const index = try tree.sizeIn(primitive, "indices", null);
            const numbers = try tree.numbers(index);
            if (numbers.width != 1) return tree.fail(error.InvalidModel, "a strip's indices are not single numbers", .{});
            const list = try self.arena.alloc(u32, numbers.values.len);
            for (list, numbers.values) |*to, from| to.* = if (from >= 0 and from <= std.math.maxInt(u32)) @intFromFloat(from) else return tree.fail(error.InvalidModel, "a strip has an index that is no number of a vertex", .{});
            try self.replaced.append(self.arena, index);
            break :listed list;
        } else counted: {
            const attributes = objectIn(primitive, "attributes") orelse return tree.fail(error.InvalidModel, "a mesh has no attributes", .{});
            const position = try tree.item("accessors", try tree.sizeIn(attributes, "POSITION", null));
            const count = try tree.sizeIn(position, "count", null);
            try tree.budget.spend(count);
            const list = try self.arena.alloc(u32, count);
            for (list, 0..) |*to, index| to.* = @intCast(index);
            break :counted list;
        };
        var triangles: std.ArrayList(u32) = .empty;
        try tree.budget.spend(corners.len * 3);
        for (2..@max(corners.len, 2)) |last| {
            // Every other triangle of a strip turns the other way.
            const turned = last % 2 == 1;
            const triangle = if (fan)
                [3]u32{ corners[last - 1], corners[last], corners[0] }
            else
                [3]u32{ corners[last - 2], corners[if (turned) last else last - 1], corners[if (turned) last - 1 else last] };
            // Strips are joined with triangles that have no area.
            if (triangle[0] == triangle[1] or triangle[1] == triangle[2] or triangle[2] == triangle[0]) continue;
            try triangles.appendSlice(self.arena, &triangle);
        }
        if (triangles.items.len == 0) return tree.fail(error.InvalidModel, "a strip has no triangle in it", .{});
        try primitive.put(self.arena, "indices", .{ .integer = @intCast(try tree.addIndices(triangles.items)) });
        _ = primitive.orderedRemove("mode");
    }

    /// The skinning shader reads four bones to a vertex.
    fn undoWeights(self: *Work, primitive: *ObjectMap) Error!void {
        const tree = self.tree;
        const attributes = objectIn(primitive, "attributes") orelse return;
        if (!attributes.contains("JOINTS_1") or !attributes.contains("WEIGHTS_1")) return;
        var joints: [max_bone_sets]Tree.Numbers = undefined;
        var weights: [max_bone_sets]Tree.Numbers = undefined;
        var sets: usize = 0;
        while (sets < max_bone_sets) : (sets += 1) {
            var joint_name: [16]u8 = undefined;
            var weight_name: [16]u8 = undefined;
            const joint_key = std.fmt.bufPrint(&joint_name, "JOINTS_{d}", .{sets}) catch unreachable;
            const weight_key = std.fmt.bufPrint(&weight_name, "WEIGHTS_{d}", .{sets}) catch unreachable;
            if (!attributes.contains(joint_key) or !attributes.contains(weight_key)) break;
            const joint_index = try tree.sizeIn(attributes, joint_key, null);
            const weight_index = try tree.sizeIn(attributes, weight_key, null);
            joints[sets] = try tree.numbers(joint_index);
            weights[sets] = try tree.numbers(weight_index);
            if (joints[sets].width != 4 or weights[sets].width != 4 or joints[sets].values.len != weights[sets].values.len or joints[sets].values.len != joints[0].values.len)
                return tree.fail(error.InvalidModel, "its bones and their weights do not match", .{});
            try self.replaced.appendSlice(self.arena, &.{ joint_index, weight_index });
            _ = attributes.orderedRemove(joint_key);
            _ = attributes.orderedRemove(weight_key);
        }
        if (sets == 0) return tree.fail(error.InvalidModel, "its bones have no first set", .{});
        const count = joints[0].count();
        const joint_bytes = try self.arena.alloc(u8, count * 8);
        const weight_bytes = try self.arena.alloc(u8, count * 16);
        for (0..count) |vertex| {
            var kept: [4]Pull = @splat(.{});
            for (joints[0..sets], weights[0..sets]) |*joint_set, *weight_set| {
                for (joint_set.at(vertex), weight_set.at(vertex)) |bone, weight| keepStrongest(&kept, .{ .bone = bone, .weight = if (weight > 0) weight else 0 });
            }
            var sum: f64 = 0;
            for (kept) |pull| sum += pull.weight;
            for (kept, 0..) |pull, slot| {
                Tree.Component.unsigned_short.write(joint_bytes[vertex * 8 + slot * 2 ..], pull.bone);
                Tree.Component.float.write(weight_bytes[vertex * 16 + slot * 4 ..], if (sum > 0) pull.weight / sum else 0);
            }
        }
        try attributes.put(self.arena, "JOINTS_0", .{ .integer = @intCast(try tree.addAccessor(joint_bytes, null, .unsigned_short, "VEC4", count)) });
        try attributes.put(self.arena, "WEIGHTS_0", .{ .integer = @intCast(try tree.addAccessor(weight_bytes, null, .float, "VEC4", count)) });
    }

    // ─── Pictures ────────────────────────────────────────────────────────

    fn undoPictures(self: *Work) Error!void {
        const tree = self.tree;
        const done = try self.arena.alloc(bool, tree.list("images").len);
        @memset(done, false);
        for (tree.list("textures"), 0..) |*texture, index| {
            if (texture.* != .object) continue;
            const object = &texture.object;
            const which = packedPicture(tree, object);
            try tree_mod.dropExtensionIn(object, webp_name);
            try tree_mod.dropExtensionIn(object, ktx2_name);
            const picture = which orelse continue;
            try object.put(self.arena, "source", .{ .integer = @intCast(picture.image) });
            if (!done[picture.image]) done[picture.image] = try self.undoPicture(picture, index);
        }
        try self.gatherPictures(done);
    }

    /// Whether the picture had to be unpacked, and so is in its place.
    fn undoPicture(self: *Work, which: PackedPicture, texture: usize) Error!bool {
        const tree = self.tree;
        const image = try tree.item("images", which.image);
        const uri = stringIn(image, "uri");
        const bytes = if (uri) |name| try tree.load(name) else try tree.view(try tree.sizeIn(image, "bufferView", null));
        // The bytes say what it is; exporters get the type wrong.
        if (plainType(bytes)) |mime| {
            try image.put(self.arena, "mimeType", .{ .string = mime });
            return false;
        }
        var scratch = std.heap.ArenaAllocator.init(tree.budget.allocator());
        defer scratch.deinit();
        const picture = (if (webp.is(bytes))
            webp.decode(scratch.allocator(), tree.budget, bytes)
        else if (std.mem.startsWith(u8, bytes, &ktx2.signature))
            ktx2.decode(scratch.allocator(), tree.budget, bytes)
        else
            return tree.fail(error.InvalidModel, "textures[{d}] shows a picture that is not what it says it is", .{texture})) catch |err| return tree.failDecode(err, "textures[{d}]", texture);
        const encoded = png.encodeRgba(scratch.allocator(), picture.width, picture.height, std.mem.sliceAsBytes(picture.pixels)) catch |err| return tree.failDecode(err, "textures[{d}]", texture);
        if (!try self.keepBeside(image, uri, encoded, "image/png")) try self.embed(image, try self.arena.dupe(u8, encoded), "image/png");
        return true;
    }

    /// Leave a picture that was a file of its own as one, where the import can.
    fn keepBeside(self: *Work, image: *ObjectMap, uri: ?[]const u8, bytes: []const u8, mime: ?[]const u8) Error!bool {
        const files = self.share orelse return false;
        const shareFn = files.shareFn orelse return false;
        const name = uri orelse return false;
        if (std.ascii.startsWithIgnoreCase(name, "data:")) return false;
        const path = switch (try gltf.externalPath(self.arena, name)) {
            .path => |path| path,
            .refused => return false,
        };
        const extension = std.fs.path.extension(path);
        const now_png = !std.ascii.eqlIgnoreCase(extension, ".png") and mime != null and std.mem.eql(u8, mime.?, "image/png");
        const wanted = if (now_png) try std.fmt.allocPrint(self.arena, "{s}.png", .{path[0 .. path.len - extension.len]}) else path;
        const kept = shareFn(files.ctx, self.arena, wanted, bytes) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else false;
        try image.put(self.arena, "uri", .{ .string = try glb_writer.uriOf(self.arena, kept orelse return false) });
        if (mime) |text| try image.put(self.arena, "mimeType", .{ .string = text });
        return true;
    }

    fn embed(self: *Work, image: *ObjectMap, bytes: []const u8, mime: ?[]const u8) Error!void {
        _ = image.orderedRemove("uri");
        try image.put(self.arena, "bufferView", .{ .integer = @intCast(try self.tree.addView(bytes, null)) });
        if (mime) |name| try image.put(self.arena, "mimeType", .{ .string = name });
    }

    /// Leave out the pictures no texture shows any more, and take in the ones
    /// that are files of their own.
    fn gatherPictures(self: *Work, done: []const bool) Error!void {
        const tree = self.tree;
        const value = tree.root.getPtr("images") orelse return;
        if (value.* != .array) return;
        const places = try self.arena.alloc(?usize, value.array.items.len);
        @memset(places, null);
        for (tree.list("textures")) |*texture| if (texture.* == .object) try self.eachSource(&texture.object, places, .mark);
        var kept = std.json.Array.init(self.arena);
        for (value.array.items, places, done) |image, *place, in_place| if (place.* != null) {
            place.* = kept.items.len;
            try kept.append(image);
            if (image != .object or in_place) continue;
            const object = &kept.items[kept.items.len - 1].object;
            const uri = stringIn(object, "uri") orelse continue;
            const bytes = try tree.load(uri);
            if (!try self.keepBeside(object, uri, bytes, plainType(bytes))) try self.embed(object, bytes, plainType(bytes));
        };
        for (tree.list("textures")) |*texture| if (texture.* == .object) try self.eachSource(&texture.object, places, .renumber);
        if (kept.items.len > 0) value.* = .{ .array = kept } else _ = tree.root.orderedRemove("images");
    }

    fn eachSource(self: *Work, texture: *ObjectMap, places: []?usize, what: enum { mark, renumber }) Error!void {
        if (texture.getPtr("source")) |source| if (source.* == .integer and source.integer >= 0 and source.integer < places.len) {
            const index: usize = @intCast(source.integer);
            switch (what) {
                .mark => places[index] = index,
                .renumber => source.integer = @intCast(places[index].?),
            }
        };
        // An extension this does not know can name one too.
        if (objectIn(texture, "extensions")) |extensions| for (extensions.values()) |*extension| {
            if (extension.* == .object and extension.object.contains("source")) try self.eachSource(&extension.object, places, what);
        };
    }

    // ─── Copies ──────────────────────────────────────────────────────────

    fn undoInstances(self: *Work) Error!void {
        const tree = self.tree;
        var made: usize = 0;
        for (0..tree.list("nodes").len) |index| {
            if (tree.list("nodes")[index] != .object) continue;
            const node = try tree.item("nodes", index);
            const how = extensionIn(node, instancing_name) orelse continue;
            // A skinned mesh stands where its bones are, wherever its node is.
            const mesh = if (node.contains("skin")) null else node.get("mesh");
            if (mesh == null) {
                try tree_mod.dropExtensionIn(node, instancing_name);
                continue;
            }
            const attributes = objectIn(how, "attributes") orelse return tree.fail(error.InvalidModel, "nodes[{d}] is copied without places", .{index});
            const names = [_][]const u8{ "TRANSLATION", "ROTATION", "SCALE" };
            const keys = [_][]const u8{ "translation", "rotation", "scale" };
            const widths = [_]usize{ 3, 4, 3 };
            var places: [3]?Tree.Numbers = @splat(null);
            var count: ?usize = null;
            for (names, widths, &places) |name, width, *place| {
                if (attributes.get(name) == null) continue;
                const accessor = try tree.sizeIn(attributes, name, null);
                // Asked before the numbers are read, which is the cost.
                if (try tree.sizeIn(try tree.item("accessors", accessor), "count", null) > max_copies - made) return tree.fail(error.TooComplex, "it places more than {d} copies", .{max_copies});
                place.* = try tree.numbers(accessor);
                if (place.*.?.width != width or place.*.?.count() != count orelse place.*.?.count()) return tree.fail(error.InvalidModel, "the places of the copies of nodes[{d}] do not match", .{index});
                count = place.*.?.count();
                try self.replaced.append(self.arena, accessor);
            }
            const copies = count orelse 1;
            made += copies;
            if (made > max_copies) return tree.fail(error.TooComplex, "it places more than {d} copies", .{max_copies});
            const shown = node.get("name");
            const weights = node.get("weights");
            _ = node.orderedRemove("mesh");
            _ = node.orderedRemove("weights");
            try tree_mod.dropExtensionIn(node, instancing_name);
            var children = std.json.Array.init(self.arena);
            try children.appendSlice(arrayIn(node, "children"));
            for (0..copies) |copy| {
                var object: ObjectMap = .empty;
                // All called what the one was, so `mesh: "x.glb#Name"` still
                // finds every copy.
                if (shown) |name| try object.put(self.arena, "name", name);
                try object.put(self.arena, "mesh", mesh.?);
                if (weights) |value| try object.put(self.arena, "weights", value);
                for (places, keys) |maybe, key| {
                    const numbers = maybe orelse continue;
                    var length: f64 = 1;
                    if (numbers.width == 4) {
                        length = 0;
                        for (numbers.at(copy)) |value| length += value * value;
                        length = @sqrt(length);
                        if (!(length > 0)) continue;
                    }
                    var list = std.json.Array.init(self.arena);
                    for (numbers.at(copy)) |value| try list.append(.{ .float = if (std.math.isFinite(value)) value / length else 0 });
                    try object.put(self.arena, key, .{ .array = list });
                }
                try children.append(.{ .integer = @intCast(try tree.append("nodes", object)) });
            }
            const parent = try tree.item("nodes", index);
            if (children.items.len > 0) try parent.put(self.arena, "children", .{ .array = children });
        }
    }

    /// Accessors are named by number in places this may not know, so one that
    /// nothing known uses keeps its number and lets go of its data.
    fn retireAccessors(self: *Work) Error!void {
        const tree = self.tree;
        const used = try self.arena.alloc(bool, tree.list("accessors").len);
        @memset(used, false);
        for (tree.list("meshes")) |*mesh| if (mesh.* == .object) for (arrayIn(&mesh.object, "primitives")) |*primitive| if (primitive.* == .object) {
            markOne(used, primitive.object.get("indices"));
            if (objectIn(&primitive.object, "attributes")) |attributes| markAll(used, attributes);
            for (arrayIn(&primitive.object, "targets")) |*target| if (target.* == .object) markAll(used, &target.object);
        };
        for (tree.list("animations")) |*animation| if (animation.* == .object) for (arrayIn(&animation.object, "samplers")) |*sampler| if (sampler.* == .object) {
            markOne(used, sampler.object.get("input"));
            markOne(used, sampler.object.get("output"));
        };
        for (tree.list("skins")) |*skin| if (skin.* == .object) markOne(used, skin.object.get("inverseBindMatrices"));
        for (self.replaced.items) |index| {
            if (index >= used.len or used[index]) continue;
            const object = try tree.item("accessors", index);
            for ([_][]const u8{ "bufferView", "byteOffset", "sparse", "min", "max", "normalized" }) |name| _ = object.orderedRemove(name);
            try object.put(self.arena, "count", .{ .integer = 1 });
        }
    }
};

fn plainType(bytes: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, bytes, "\x89PNG")) return "image/png";
    if (std.mem.startsWith(u8, bytes, "\xff\xd8")) return "image/jpeg";
    return null;
}

/// Sixteen bones to a vertex, more than any exporter writes.
const max_bone_sets = 4;
const Pull = struct { bone: f64 = 0, weight: f64 = 0 };

fn keepStrongest(kept: *[4]Pull, pull: Pull) void {
    var weakest: usize = 0;
    for (kept, 0..) |each, slot| if (each.weight < kept[weakest].weight) {
        weakest = slot;
    };
    if (pull.weight > kept[weakest].weight) kept[weakest] = pull;
}

fn markAll(used: []bool, object: *const ObjectMap) void {
    for (object.values()) |value| markOne(used, value);
}

fn markOne(used: []bool, value: ?Value) void {
    const index = value orelse return;
    if (index == .integer and index.integer >= 0 and index.integer < used.len) used[@intCast(index.integer)] = true;
}

fn sameNumber(number: draco.Number, kind: Tree.Component) bool {
    return switch (kind) {
        .byte => number == .i8,
        .unsigned_byte => number == .u8 or number == .bool,
        .short => number == .i16,
        .unsigned_short => number == .u16,
        .unsigned_int => number == .u32,
        .float => number == .f32,
    };
}

fn numberOf(number: draco.Number, bytes: []const u8) f64 {
    return switch (number) {
        .i8 => @floatFromInt(@as(i8, @bitCast(bytes[0]))),
        .u8, .bool => @floatFromInt(bytes[0]),
        .i16 => @floatFromInt(std.mem.readInt(i16, bytes[0..2], .little)),
        .u16 => @floatFromInt(std.mem.readInt(u16, bytes[0..2], .little)),
        .i32 => @floatFromInt(std.mem.readInt(i32, bytes[0..4], .little)),
        .u32 => @floatFromInt(std.mem.readInt(u32, bytes[0..4], .little)),
        .i64 => @floatFromInt(std.mem.readInt(i64, bytes[0..8], .little)),
        .u64 => @floatFromInt(std.mem.readInt(u64, bytes[0..8], .little)),
        .f32 => @as(f32, @bitCast(std.mem.readInt(u32, bytes[0..4], .little))),
        .f64 => @bitCast(std.mem.readInt(u64, bytes[0..8], .little)),
    };
}

/// What a normalized number of this kind is divided by.
fn mostOf(number: draco.Number) f64 {
    return switch (number) {
        .i8 => 127,
        .u8 => 255,
        .i16 => 32767,
        .u16 => 65535,
        .i32 => 2147483647,
        .u32 => 4294967295,
        else => 1,
    };
}

test {
    _ = @import("convert_tests.zig");
}
