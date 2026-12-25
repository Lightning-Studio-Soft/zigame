//! **Writing a `.glb`**: a model described as plain slices (`Document`) becomes
//! the bytes of a binary glTF 2.0 file — nodes, meshes with skins and morph
//! targets, materials, pictures and clips. What the FBX and OBJ importer
//! (`fbx.zig`, docs/ASSETS.md → "FBX and OBJ") hands its model to; the fixtures
//! that need one fixed shape write their own JSON (`gltf.encodeGlb`).
//!
//! Core layer: no GPU, no C. The output is deterministic — the same document
//! is the same bytes — which is what lets an import of the same file twice be
//! one file in the project.
const std = @import("std");
const gltf = @import("gltf.zig");

const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;

pub const Error = error{
    OutOfMemory,
    /// The file would be larger than the reader takes (`gltf.max_file_bytes`).
    TooLarge,
};

/// One morph target: how far each vertex moves.
pub const Target = struct {
    /// The vertices it moves, ascending, with an entry below for each; null for
    /// all that the primitive has, in order.
    vertices: ?[]const u32 = null,
    positions: []const [3]f32,
    normals: ?[]const [3]f32 = null,
};

/// Triangles wearing one material. Every slice but `indices` has one entry
/// per vertex.
pub const Primitive = struct {
    positions: []const [3]f32,
    normals: ?[]const [3]f32 = null,
    /// glTF's convention: v runs down from the top of the picture.
    uvs: ?[]const [2]f32 = null,
    /// Linear RGBA.
    colors: ?[]const [4]u8 = null,
    /// Indices into the skin's `joints`.
    joints: ?[]const [4]u16 = null,
    weights: ?[]const [4]f32 = null,
    indices: []const u32,
    material: ?u32 = null,
    targets: []const Target = &.{},
};

pub const Mesh = struct {
    name: []const u8 = "",
    primitives: []const Primitive,
    /// The morph targets' names and resting weights, one per target.
    target_names: []const []const u8 = &.{},
    weights: []const f32 = &.{},
};

pub const Node = struct {
    name: []const u8 = "",
    translation: [3]f32 = .{ 0, 0, 0 },
    /// x, y, z, w.
    rotation: [4]f32 = .{ 0, 0, 0, 1 },
    scale: [3]f32 = .{ 1, 1, 1 },
    children: []const u32 = &.{},
    mesh: ?u32 = null,
    skin: ?u32 = null,
};

pub const Skin = struct {
    name: []const u8 = "",
    joints: []const u32,
    /// Column-major, one per joint.
    inverse_bind: []const [16]f32,
};

pub const Image = struct {
    name: []const u8 = "",
    source: union(enum) {
        /// The encoded picture, held in the file.
        embedded: struct { mime: []const u8, bytes: []const u8 },
        /// A file beside the model: a path in `gltf.externalPath`'s form.
        beside: []const u8,
    },
};

pub const Material = struct {
    name: []const u8 = "",
    base_color: [4]f32 = .{ 1, 1, 1, 1 },
    metallic: f32 = 0,
    roughness: f32 = 1,
    /// Linear radiance: a lane above 1 is written as an emissive strength.
    emissive: [3]f32 = .{ 0, 0, 0 },
    /// Index into `Document.images`: the one picture the reader takes from a
    /// material (docs/ASSETS.md → "The engine reads").
    base_color_image: ?u32 = null,
    alpha: enum { solid, cutout, blend } = .solid,
    double_sided: bool = false,
};

pub const Channel = struct {
    node: u32,
    path: gltf.Path,
    /// Ascending seconds.
    times: []const f32,
    /// `times.len` times 3 (translation, scale), 4 (rotation) or the mesh's
    /// morph targets (weights).
    values: []const f32,
};

pub const Animation = struct {
    name: []const u8,
    channels: []const Channel,
};

pub const Document = struct {
    generator: []const u8 = "zigame",
    nodes: []const Node = &.{},
    /// The nodes with no parent.
    roots: []const u32 = &.{},
    meshes: []const Mesh = &.{},
    skins: []const Skin = &.{},
    images: []const Image = &.{},
    materials: []const Material = &.{},
    animations: []const Animation = &.{},
};

/// `document` as a `.glb`. Caller owns the bytes.
pub fn encode(allocator: Allocator, document: *const Document) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var writer = Writer{ .arena = arena_state.allocator(), .document = document };
    const json = try writer.json();
    if (writer.bin.items.len > gltf.max_file_bytes or json.len > gltf.max_file_bytes - writer.bin.items.len) return error.TooLarge;
    return gltf.encodeGlb(allocator, json, writer.bin.items);
}

const ComponentType = enum(u32) { unsigned_byte = 5121, unsigned_short = 5123, unsigned_int = 5125, float = 5126 };

const View = struct { offset: usize, length: usize, target: ?u32 };

const Accessor = struct {
    /// Null: every element is zero but the sparse ones.
    view: ?usize,
    component: ComponentType,
    normalized: bool = false,
    count: usize,
    kind: []const u8,
    bounds: ?[2][3]f32 = null,
    sparse: ?struct { count: usize, indices: usize, values: usize } = null,
};

const array_buffer: u32 = 34962;
const element_buffer: u32 = 34963;

const Writer = struct {
    arena: Allocator,
    document: *const Document,
    bin: std.ArrayList(u8) = .empty,
    views: std.ArrayList(View) = .empty,
    accessors: std.ArrayList(Accessor) = .empty,

    // ─── The binary half ────────────────────────────────────────────────

    /// Copy `items` into the buffer, aligned to 4. The files zigame reads are
    /// little-endian, and so is every machine it runs on.
    fn view(self: *Writer, items: anytype, target: ?u32) Error!usize {
        const bytes = std.mem.sliceAsBytes(items);
        while (self.bin.items.len % 4 != 0) try self.bin.append(self.arena, 0);
        if (bytes.len > gltf.max_file_bytes or self.bin.items.len > gltf.max_file_bytes - bytes.len) return error.TooLarge;
        const offset = self.bin.items.len;
        try self.bin.appendSlice(self.arena, bytes);
        try self.views.append(self.arena, .{ .offset = offset, .length = bytes.len, .target = target });
        return self.views.items.len - 1;
    }

    fn accessor(self: *Writer, value: Accessor) Error!usize {
        try self.accessors.append(self.arena, value);
        return self.accessors.items.len - 1;
    }

    fn floats(self: *Writer, items: anytype, kind: []const u8, target: ?u32) Error!usize {
        return self.accessor(.{ .view = try self.view(items, target), .component = .float, .count = items.len, .kind = kind });
    }

    fn positions(self: *Writer, items: []const [3]f32) Error!usize {
        return self.accessor(.{ .view = try self.view(items, array_buffer), .component = .float, .count = items.len, .kind = "VEC3", .bounds = boundsOf(items) });
    }

    /// A morph target's deltas: a face shape moves a few hundred vertices of
    /// thousands, so the ones that stay are left out (glTF's sparse accessor,
    /// which the reader takes) when that is the smaller way.
    fn deltas(self: *Writer, count: usize, listed: ?[]const u32, items: []const [3]f32) Error!usize {
        var moved: usize = 0;
        for (items) |delta| {
            if (delta[0] != 0 or delta[1] != 0 or delta[2] != 0) moved += 1;
        }
        if (moved > 0 and moved * 16 >= count * 12) {
            const vertices = listed orelse return self.positions(items);
            const all = try self.arena.alloc([3]f32, count);
            @memset(all, @splat(0));
            for (vertices, items) |vertex, delta| all[vertex] = delta;
            return self.positions(all);
        }
        // What is left out moves by nothing, and counts.
        const bounds = if (listed != null and items.len < count) withZero(items) else boundsOf(items);
        if (moved == 0) return self.accessor(.{ .view = null, .component = .float, .count = count, .kind = "VEC3", .bounds = bounds });
        const indices = try self.arena.alloc(u32, moved);
        const values = try self.arena.alloc([3]f32, moved);
        var at: usize = 0;
        for (items, 0..) |delta, index| {
            if (delta[0] == 0 and delta[1] == 0 and delta[2] == 0) continue;
            indices[at] = if (listed) |vertices| vertices[index] else @intCast(index);
            values[at] = delta;
            at += 1;
        }
        const index_view = try self.view(indices, null);
        const value_view = try self.view(values, null);
        return self.accessor(.{
            .view = null,
            .component = .float,
            .count = count,
            .kind = "VEC3",
            .bounds = bounds,
            .sparse = .{ .count = moved, .indices = index_view, .values = value_view },
        });
    }

    fn boundsOf(items: []const [3]f32) ?[2][3]f32 {
        if (items.len == 0) return null;
        var low = items[0];
        var high = items[0];
        for (items) |item| {
            for (0..3) |lane| {
                low[lane] = @min(low[lane], item[lane]);
                high[lane] = @max(high[lane], item[lane]);
            }
        }
        return .{ low, high };
    }

    /// `boundsOf` with the origin among them.
    fn withZero(items: []const [3]f32) [2][3]f32 {
        var low, var high = boundsOf(items) orelse return @splat(@splat(0));
        for (&low, &high) |*least, *most| {
            least.* = @min(least.*, 0);
            most.* = @max(most.*, 0);
        }
        return .{ low, high };
    }

    fn indicesOf(self: *Writer, items: []const u32, vertex_count: usize) Error!usize {
        if (vertex_count <= std.math.maxInt(u16)) {
            const narrow = try self.arena.alloc(u16, items.len);
            for (narrow, items) |*out, index| out.* = @intCast(index);
            return self.accessor(.{ .view = try self.view(narrow, element_buffer), .component = .unsigned_short, .count = items.len, .kind = "SCALAR" });
        }
        return self.accessor(.{ .view = try self.view(items, element_buffer), .component = .unsigned_int, .count = items.len, .kind = "SCALAR" });
    }

    // ─── The JSON half ──────────────────────────────────────────────────

    /// The document's JSON. The geometry goes into `bin` on the way, so the
    /// accessor and view tables are written last.
    fn json(self: *Writer) Error![]const u8 {
        var text: std.Io.Writer.Allocating = .init(self.arena);
        var out: Stringify = .{ .writer = &text.writer };
        self.write(&out) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            error.OutOfMemory, error.TooLarge => |narrow| return narrow,
        };
        return text.written();
    }

    const WriteError = Error || Stringify.Error;

    fn write(self: *Writer, out: *Stringify) WriteError!void {
        const document = self.document;
        try out.beginObject();
        try out.objectField("asset");
        try out.write(.{ .version = "2.0", .generator = document.generator });
        for (document.materials) |material| {
            if (strengthOf(material.emissive) <= 1) continue;
            try out.objectField("extensionsUsed");
            try out.write([_][]const u8{"KHR_materials_emissive_strength"});
            break;
        }
        try out.objectField("scene");
        try out.write(0);
        try out.objectField("scenes");
        try out.beginArray();
        try out.beginObject();
        if (document.roots.len > 0) {
            try out.objectField("nodes");
            try out.write(document.roots);
        }
        try out.endObject();
        try out.endArray();

        if (document.nodes.len > 0) {
            try out.objectField("nodes");
            try out.beginArray();
            for (document.nodes) |*node| try writeNode(out, node);
            try out.endArray();
        }
        if (document.meshes.len > 0) {
            try out.objectField("meshes");
            try out.beginArray();
            for (document.meshes) |*mesh| try self.writeMesh(out, mesh);
            try out.endArray();
        }
        if (document.skins.len > 0) {
            try out.objectField("skins");
            try out.beginArray();
            for (document.skins) |*skin| {
                try out.beginObject();
                try name(out, skin.name);
                try out.objectField("joints");
                try out.write(skin.joints);
                try out.objectField("inverseBindMatrices");
                try out.write(try self.floats(skin.inverse_bind, "MAT4", null));
                try out.endObject();
            }
            try out.endArray();
        }
        if (document.materials.len > 0) {
            try out.objectField("materials");
            try out.beginArray();
            for (document.materials) |*material| try writeMaterial(out, material);
            try out.endArray();
        }
        if (document.images.len > 0) {
            // One texture per picture, in the same order: a material names
            // either by one index.
            try out.objectField("textures");
            try out.beginArray();
            for (0..document.images.len) |index| try out.write(.{ .source = index });
            try out.endArray();
            try out.objectField("images");
            try out.beginArray();
            for (document.images) |*image| {
                try out.beginObject();
                try name(out, image.name);
                switch (image.source) {
                    .embedded => |held| {
                        try out.objectField("mimeType");
                        try out.write(held.mime);
                        try out.objectField("bufferView");
                        try out.write(try self.view(held.bytes, null));
                    },
                    .beside => |path| {
                        try out.objectField("uri");
                        try out.write(try uriOf(self.arena, path));
                    },
                }
                try out.endObject();
            }
            try out.endArray();
        }
        if (document.animations.len > 0) {
            try out.objectField("animations");
            try out.beginArray();
            for (document.animations) |*animation| try self.writeAnimation(out, animation);
            try out.endArray();
        }
        try self.writeTables(out);
        try out.endObject();
    }

    fn name(out: *Stringify, text: []const u8) WriteError!void {
        if (text.len == 0) return;
        try out.objectField("name");
        try out.write(text);
    }

    fn writeNode(out: *Stringify, node: *const Node) WriteError!void {
        try out.beginObject();
        try name(out, node.name);
        if (!std.mem.eql(f32, &node.translation, &.{ 0, 0, 0 })) {
            try out.objectField("translation");
            try out.write(node.translation);
        }
        if (!std.mem.eql(f32, &node.rotation, &.{ 0, 0, 0, 1 })) {
            try out.objectField("rotation");
            try out.write(node.rotation);
        }
        if (!std.mem.eql(f32, &node.scale, &.{ 1, 1, 1 })) {
            try out.objectField("scale");
            try out.write(node.scale);
        }
        if (node.children.len > 0) {
            try out.objectField("children");
            try out.write(node.children);
        }
        if (node.mesh) |mesh| {
            try out.objectField("mesh");
            try out.write(mesh);
        }
        if (node.skin) |skin| {
            try out.objectField("skin");
            try out.write(skin);
        }
        try out.endObject();
    }

    fn writeMesh(self: *Writer, out: *Stringify, mesh: *const Mesh) WriteError!void {
        try out.beginObject();
        try name(out, mesh.name);
        try out.objectField("primitives");
        try out.beginArray();
        for (mesh.primitives) |*primitive| {
            try out.beginObject();
            try out.objectField("attributes");
            try out.beginObject();
            try out.objectField("POSITION");
            try out.write(try self.positions(primitive.positions));
            if (primitive.normals) |items| {
                try out.objectField("NORMAL");
                try out.write(try self.floats(items, "VEC3", array_buffer));
            }
            if (primitive.uvs) |items| {
                try out.objectField("TEXCOORD_0");
                try out.write(try self.floats(items, "VEC2", array_buffer));
            }
            if (primitive.colors) |items| {
                try out.objectField("COLOR_0");
                try out.write(try self.accessor(.{ .view = try self.view(items, array_buffer), .component = .unsigned_byte, .normalized = true, .count = items.len, .kind = "VEC4" }));
            }
            if (primitive.joints) |items| {
                try out.objectField("JOINTS_0");
                try out.write(try self.accessor(.{ .view = try self.view(items, array_buffer), .component = .unsigned_short, .count = items.len, .kind = "VEC4" }));
            }
            if (primitive.weights) |items| {
                try out.objectField("WEIGHTS_0");
                try out.write(try self.floats(items, "VEC4", array_buffer));
            }
            try out.endObject();
            try out.objectField("indices");
            try out.write(try self.indicesOf(primitive.indices, primitive.positions.len));
            if (primitive.material) |material| {
                try out.objectField("material");
                try out.write(material);
            }
            if (primitive.targets.len > 0) {
                try out.objectField("targets");
                try out.beginArray();
                for (primitive.targets) |target| {
                    try out.beginObject();
                    try out.objectField("POSITION");
                    try out.write(try self.deltas(primitive.positions.len, target.vertices, target.positions));
                    if (target.normals) |items| {
                        try out.objectField("NORMAL");
                        try out.write(try self.deltas(primitive.positions.len, target.vertices, items));
                    }
                    try out.endObject();
                }
                try out.endArray();
            }
            try out.endObject();
        }
        try out.endArray();
        if (mesh.weights.len > 0) {
            try out.objectField("weights");
            try out.write(mesh.weights);
        }
        if (mesh.target_names.len > 0) {
            try out.objectField("extras");
            try out.beginObject();
            try out.objectField("targetNames");
            try out.write(mesh.target_names);
            try out.endObject();
        }
        try out.endObject();
    }

    /// What `emissiveFactor`, held to 1, is multiplied by.
    fn strengthOf(emissive: [3]f32) f32 {
        return @max(emissive[0], @max(emissive[1], emissive[2]));
    }

    fn writeMaterial(out: *Stringify, material: *const Material) WriteError!void {
        try out.beginObject();
        try name(out, material.name);
        try out.objectField("pbrMetallicRoughness");
        try out.beginObject();
        try out.objectField("baseColorFactor");
        try out.write(material.base_color);
        try out.objectField("metallicFactor");
        try out.write(material.metallic);
        try out.objectField("roughnessFactor");
        try out.write(material.roughness);
        if (material.base_color_image) |image| {
            try out.objectField("baseColorTexture");
            try out.write(.{ .index = image });
        }
        try out.endObject();
        const strength = strengthOf(material.emissive);
        if (strength > 0) {
            const over = @max(strength, 1);
            try out.objectField("emissiveFactor");
            try out.write([3]f32{ material.emissive[0] / over, material.emissive[1] / over, material.emissive[2] / over });
            if (strength > 1) {
                try out.objectField("extensions");
                try out.write(.{ .KHR_materials_emissive_strength = .{ .emissiveStrength = strength } });
            }
        }
        switch (material.alpha) {
            .solid => {},
            .cutout => {
                try out.objectField("alphaMode");
                try out.write("MASK");
            },
            .blend => {
                try out.objectField("alphaMode");
                try out.write("BLEND");
            },
        }
        if (material.double_sided) {
            try out.objectField("doubleSided");
            try out.write(true);
        }
        try out.endObject();
    }

    fn writeAnimation(self: *Writer, out: *Stringify, animation: *const Animation) WriteError!void {
        try out.beginObject();
        try name(out, animation.name);
        try out.objectField("channels");
        try out.beginArray();
        for (animation.channels, 0..) |channel, index| {
            try out.write(.{ .sampler = index, .target = .{ .node = channel.node, .path = @tagName(channel.path) } });
        }
        try out.endArray();
        try out.objectField("samplers");
        try out.beginArray();
        for (animation.channels) |channel| {
            // glTF requires the bounds of a clip's times.
            const times = try self.accessor(.{
                .view = try self.view(channel.times, null),
                .component = .float,
                .count = channel.times.len,
                .kind = "SCALAR",
                .bounds = if (channel.times.len > 0) .{ @splat(channel.times[0]), @splat(channel.times[channel.times.len - 1]) } else null,
            });
            const values = try self.view(channel.values, null);
            const width: usize = switch (channel.path) {
                .translation, .scale => 3,
                .rotation => 4,
                .weights => 1,
            };
            const sampled = try self.accessor(.{
                .view = values,
                .component = .float,
                .count = channel.values.len / width,
                .kind = switch (channel.path) {
                    .translation, .scale => "VEC3",
                    .rotation => "VEC4",
                    .weights => "SCALAR",
                },
            });
            try out.write(.{ .input = times, .output = sampled, .interpolation = "LINEAR" });
        }
        try out.endArray();
        try out.endObject();
    }

    fn writeTables(self: *Writer, out: *Stringify) WriteError!void {
        if (self.accessors.items.len > 0) {
            try out.objectField("accessors");
            try out.beginArray();
            for (self.accessors.items) |entry| {
                try out.beginObject();
                if (entry.view) |index| {
                    try out.objectField("bufferView");
                    try out.write(index);
                }
                try out.objectField("componentType");
                try out.write(@backingInt(entry.component));
                if (entry.normalized) {
                    try out.objectField("normalized");
                    try out.write(true);
                }
                try out.objectField("count");
                try out.write(entry.count);
                try out.objectField("type");
                try out.write(entry.kind);
                if (entry.bounds) |bounds| {
                    const lanes: usize = if (std.mem.eql(u8, entry.kind, "SCALAR")) 1 else 3;
                    try out.objectField("min");
                    try out.write(bounds[0][0..lanes]);
                    try out.objectField("max");
                    try out.write(bounds[1][0..lanes]);
                }
                if (entry.sparse) |sparse| {
                    try out.objectField("sparse");
                    try out.write(.{
                        .count = sparse.count,
                        .indices = .{ .bufferView = sparse.indices, .componentType = @backingInt(ComponentType.unsigned_int) },
                        .values = .{ .bufferView = sparse.values },
                    });
                }
                try out.endObject();
            }
            try out.endArray();
        }
        if (self.views.items.len > 0) {
            try out.objectField("bufferViews");
            try out.beginArray();
            for (self.views.items) |entry| {
                try out.beginObject();
                try out.objectField("buffer");
                try out.write(0);
                try out.objectField("byteOffset");
                try out.write(entry.offset);
                try out.objectField("byteLength");
                try out.write(entry.length);
                if (entry.target) |target| {
                    try out.objectField("target");
                    try out.write(target);
                }
                try out.endObject();
            }
            try out.endArray();
        }
        if (self.bin.items.len > 0) {
            try out.objectField("buffers");
            try out.write(.{.{ .byteLength = self.bin.items.len }});
        }
    }
};

/// A path beside the model as the URI a glTF names it by: the bytes a URI may
/// not hold as they are become `%XX`, so `gltf.externalPath` reads the same
/// path back (a file called `50%.png` too). Caller frees.
pub fn uriOf(allocator: Allocator, path: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (path) |byte| {
        const plain = std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, "/-_.~()!$&'*+,;=@", byte) != null;
        if (plain) {
            try out.append(allocator, byte);
        } else {
            try out.print(allocator, "%{X:0>2}", .{byte});
        }
    }
    return out.toOwnedSlice(allocator);
}

test {
    _ = @import("glb_writer_tests.zig");
}
