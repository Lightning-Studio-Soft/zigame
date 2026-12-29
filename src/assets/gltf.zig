//! Dependency-free glTF 2.0 loader: `.gltf` (JSON, with data-URI or external
//! buffers) and `.glb` (binary container) → a flat list of primitives ready
//! for the renderer. Meshes become `scene.Mesh` (position + normal + uv0 +
//! indices, flat normals computed when the file has none), the node hierarchy is
//! flattened into world transforms, and each material keeps its base-colour
//! factor, metallic/roughness factors and base-colour image (PNG or JPEG bytes, embedded
//! or external). Everything a `Model` holds lives in one arena; `deinit` frees it.
//!
//! Skinned animation (docs/RENDERING.md → "Animation"): `skins`, the node
//! hierarchy (`Model.nodes`, parents resolved), `animations` (LINEAR/STEP/
//! CUBICSPLINE) and each skinned primitive's `JOINTS_0`/`WEIGHTS_0` (as
//! `SkinVertex`, skin-local joint indices, weights renormalised to sum 1) are
//! all parsed; `animation/animator.zig` evaluates a clip into joint matrices
//! from this data.
//!
//! Supported subset: TRIANGLES primitives (other modes are skipped with a
//! warning), accessor component types BYTE..FLOAT with `normalized` (plus MAT4
//! for `inverseBindMatrices`), interleaved buffer views (`byteStride`), `matrix`
//! or TRS nodes, `scene`/`scenes`, skins, animations, morph targets, sparse
//! accessors (over a buffer view or over zeros, `Loader.sparse`), PNG and JPEG
//! images, and the extensions in `read_extensions`. A file that requires any
//! other extension is refused by name; what else it asks for and does not get
//! is in `Model.notes` (docs/ASSETS.md -> "glTF extensions"). Not supported:
//! cameras, texture samplers.
const std = @import("std");
const math = @import("../math/vec.zig");
const matrix_parts = @import("../math/matrix_parts.zig");
const mesh_mod = @import("../scene/mesh/mesh.zig");
const blocking_io = @import("../util/blocking_io.zig");
const gltf_material = @import("gltf_material.zig");
const surface_layers = @import("surface_layers.zig");
const bounds = @import("../util/span.zig");
const picture = @import("../image/picture.zig");
const mesh_simplify = @import("mesh_simplify.zig");
const morph_targets = @import("morph_targets.zig");
const pose_bounds = @import("pose_bounds.zig");

const Mesh = mesh_mod.Mesh;
const Vertex = mesh_mod.Vertex;
const Mat = math.Mat;
const Vec = math.Vec;
const Quat = math.Quat;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const log = @import("../util/log.zig").scoped(.assets);

/// `glTF` in little-endian ASCII: the first four bytes of a `.glb`.
pub const glb_magic: u32 = 0x46546C67;
pub const glb_version: u32 = 2;
pub const json_chunk: u32 = 0x4E4F534A;
pub const bin_chunk: u32 = 0x004E4942;

/// Upper bound on a mesh file (and on each external buffer or image).
pub const max_file_bytes: usize = 256 * 1024 * 1024;

/// Deepest node nesting the flattener follows (glTF forbids cycles; this caps a
/// malformed file).
pub const max_node_depth: u32 = 64;
/// Most animation clips one model may carry.
pub const max_animations: usize = 512;
/// Most floats across every animation's keyframe times and values (64 MiB):
/// stops a small file from naming one accessor from hundreds of samplers.
pub const max_animation_floats: usize = 16 * 1024 * 1024;

pub const Error = error{
    /// Not a `.glb` (bad magic/version/chunk layout).
    InvalidGlb,
    /// The JSON document does not parse.
    InvalidJson,
    /// The document parses but breaks the glTF schema (missing arrays, indices
    /// out of range, accessor past its buffer, ...). `Diag` says where.
    InvalidDocument,
    /// A construct this loader does not handle (non-base64 data URIs, an
    /// accessor type such as MAT3, ...).
    Unsupported,
    /// An external buffer or image could not be loaded (no resolver, or it failed).
    MissingResource,
    /// An external URI names something other than a file inside the model's
    /// own folder: a `..` that climbs out, an absolute path, a drive, a
    /// scheme other than `data:`, a control byte (`externalPath`). `Diag`
    /// names the URI.
    RefusedUri,
    OutOfMemory,
};

/// The glTF extensions this loader reads (docs/ASSETS.md → "glTF extensions").
/// A name goes here in the change that reads it.
pub const read_extensions = [_][]const u8{
    // By the import, as entities (`gltf_lights.zig`); a loaded model has none.
    "KHR_lights_punctual",
    "KHR_materials_anisotropy",
    "KHR_materials_clearcoat",
    "KHR_materials_diffuse_transmission",
    "KHR_materials_emissive_strength",
    "KHR_materials_ior",
    "KHR_materials_iridescence",
    "KHR_materials_sheen",
    "KHR_materials_specular",
    "KHR_materials_variants",
    "KHR_materials_transmission",
    "KHR_materials_unlit",
    "KHR_materials_volume",
    "KHR_mesh_quantization",
    "KHR_texture_transform",
};

/// The extensions that only store a file smaller: `zigame asset <dir> add`
/// writes the file out plain, and this loader never reads them.
pub const converted_extensions = [_]struct { name: []const u8, what: []const u8 }{
    .{ .name = "KHR_draco_mesh_compression", .what = "Draco geometry" },
    .{ .name = "EXT_meshopt_compression", .what = "meshopt buffers" },
    .{ .name = "KHR_meshopt_compression", .what = "meshopt buffers" },
    .{ .name = "KHR_texture_basisu", .what = "KTX2 (Basis) textures" },
    .{ .name = "EXT_texture_webp", .what = "WebP textures" },
};

/// Whether the loader reads the extension `name`.
pub fn readsExtension(name: []const u8) bool {
    for (read_extensions) |known| {
        if (std.mem.eql(u8, known, name)) return true;
    }
    return false;
}

/// What a file holds that names the extension `name`, when an import converts
/// it (`"Draco geometry"`); null for any other extension.
pub fn convertedExtension(name: []const u8) ?[]const u8 {
    for (converted_extensions) |known| {
        if (std.mem.eql(u8, known.name, name)) return known.what;
    }
    return null;
}

/// The message behind an `Error`, for `zigame check` and the log.
pub const Diag = struct {
    buffer: [256]u8 = undefined,
    len: usize = 0,

    pub fn set(self: *Diag, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&self.buffer, fmt, args) catch &self.buffer;
        self.len = text.len;
    }

    pub fn message(self: *const Diag) []const u8 {
        return self.buffer[0..self.len];
    }
};

/// What a file asks for that this loader leaves out, one line each, for the
/// person importing it and the log. Bounded and held inline: a stranger's file
/// cannot make it long, and adding a line never fails. A line said twice is
/// kept once.
pub const Notes = struct {
    buffer: [768]u8 = @splat(0),
    len: usize = 0,

    pub fn add(self: *Notes, comptime fmt: []const u8, args: anytype) void {
        const line = std.fmt.bufPrint(self.buffer[self.len..], fmt ++ "\n", args) catch return;
        var said = self.lines();
        while (said.next()) |earlier| {
            if (std.mem.eql(u8, earlier, line[0 .. line.len - 1])) return;
        }
        self.len += line.len;
    }

    pub fn lines(self: *const Notes) std.mem.TokenIterator(u8, .scalar) {
        return std.mem.tokenizeScalar(u8, self.buffer[0..self.len], '\n');
    }
};

/// Loads the bytes behind an external buffer or image. The loader hands it the
/// file's path relative to the model's folder AFTER `externalPath` accepted
/// it — percent-decoded, `/`-separated, no `.` or `..` left — never the raw
/// URI, so a resolver only joins it to a folder and must not decode it again.
/// The bytes must be allocated with the given allocator (the model's arena).
pub const Resolver = struct {
    ctx: *anyopaque,
    loadFn: *const fn (ctx: *anyopaque, allocator: Allocator, uri: []const u8) anyerror![]u8,

    pub fn load(self: Resolver, allocator: Allocator, uri: []const u8) anyerror![]u8 {
        return self.loadFn(self.ctx, allocator, uri);
    }
};

/// A map a material may name (`Material.imageOf`).
pub const Map = gltf_material.Map;
pub const MapSet = gltf_material.MapSet;
pub const Wear = gltf_material.Wear;

/// PBR material facts the renderer uses.
pub const Material = struct {
    name: []const u8 = "",
    /// Linear RGBA base-colour factor.
    base_color: [4]f32 = .{ 1, 1, 1, 1 },
    metallic: f32 = 1.0,
    roughness: f32 = 1.0,
    /// Index into `Model.images` of the base-colour texture, if any.
    base_color_image: ?u32 = null,
    /// Every other map's index into `Model.images` (`imageOf`).
    images: std.EnumArray(Map, ?u32) = .initFill(null),
    /// `normalTexture.scale`: how far the normal map bends the surface.
    normal_scale: f32 = 1,
    /// `occlusionTexture.strength`, 0 to 1.
    occlusion_strength: f32 = 1,
    /// Linear RGB radiance the surface emits: `emissiveFactor` times
    /// `KHR_materials_emissive_strength` (1 without it). Black glows not at
    /// all; every lane is finite and in `[0, max_emissive_strength]`.
    emissive: [3]f32 = .{ 0, 0, 0 },
    /// The alpha test `alphaMode: "MASK"` asks for: a fragment whose alpha is
    /// below it is discarded (`alphaCutoff`, 0.5 by default, held to [0, 1]).
    /// 0 is no test — `OPAQUE`, `BLEND` or no mode — which is what
    /// `InstanceData.Material.alpha_cutoff` takes. A character's drawn eyes
    /// and mouth are cut-out decals: read as opaque they drew as black
    /// rectangles.
    alpha_cutoff: f32 = 0,
    /// `doubleSided`: both faces are drawn, so a single sheet (a collar's
    /// inside, a hair card) shows its back instead of the outline behind it.
    double_sided: bool = false,
    /// `KHR_materials_unlit`: the base colour and its texture as they are, with
    /// no light on them.
    unlit: bool = false,
    /// What it wears over metal and roughness: a clear coat, sheen, glass
    /// (`surface_layers.zig`). Plain when `unlit`.
    layers: surface_layers.Layers = .{},

    /// The image behind `map`, if the file names one.
    pub fn imageOf(self: *const Material, map: Map) ?u32 {
        return if (map == .base_color) self.base_color_image else self.images.get(map);
    }
};

/// The most a material's emissive lane may reach (`emissiveFactor`'s 1 times
/// a strength): far past any glow a scene wants, short of an infinity a
/// stranger's file could ask for.
pub const max_emissive_strength: f32 = 1000;

/// An image the file references; `bytes` is the encoded file (PNG or JPEG) or null when
/// the format is not supported.
pub const Image = struct {
    name: []const u8 = "",
    mime_type: []const u8 = "",
    /// The external URI it came from (relative to the model file), for cache
    /// invalidation; null for embedded images.
    uri: ?[]const u8 = null,
    bytes: ?[]const u8 = null,
};

/// Per-vertex skinning influences, parallel to `Mesh.vertices` (same length,
/// same order — including the flat-normal unweld, which duplicates vertices).
/// Four influences is glTF's `JOINTS_0`/`WEIGHTS_0` set; a file with more sets
/// keeps only the first (logged).
pub const SkinVertex = extern struct {
    /// Indices into `Skin.joints` (NOT node indices).
    joints: [4]u16 = .{ 0, 0, 0, 0 },
    /// Influence weights, normalised to sum 1 by the loader.
    weights: [4]f32 = .{ 0, 0, 0, 0 },
};

/// Most shapes one part of a model has (`morph_targets.zig`): a file with more
/// is refused.
pub const max_morph_targets = morph_targets.max_targets;
pub const MorphTarget = morph_targets.MorphTarget;
pub const Morph = morph_targets.Morph;

/// One drawable: a mesh primitive placed by a node.
pub const Primitive = struct {
    /// The node's name, else the mesh's, else `node<i>`; `mesh:"x.glb#Name"` selects by it.
    name: []const u8,
    mesh: Mesh,
    /// World transform of the node (row-major, `math.Mat` convention).
    /// **Identity when `skin != null`**: glTF requires the skinned mesh node's
    /// own transform to be ignored, because the joint matrices already carry
    /// every joint's full global transform.
    transform: Mat,
    material: ?u32,
    /// Index into `Model.skins` when this primitive is skinned.
    skin: ?u32 = null,
    /// Same length and order as `mesh.vertices`; null on an unskinned primitive.
    skin_vertices: ?[]const SkinVertex = null,
    /// The file's `COLOR_0` vertex colours as RGBA bytes (a VEC3 gets alpha
    /// 255), same length and order as `mesh.vertices` (the flat-normal unweld
    /// included); null when the file has none. What an `Outline` with
    /// `vertex_alpha_width` and a custom material read
    /// (docs/RENDERING.md → "Outlines").
    colors: ?[]const [4]u8 = null,
    /// The UVs of the maps that `mesh.vertices`' own do not lay out (another
    /// `TEXCOORD_n`, or a `KHR_texture_transform` of their own), same length
    /// and order as `mesh.vertices`; null when one layout does for them all.
    uvs1: ?[]const [2]f32 = null,
    /// The maps of `material` that read `uvs1`.
    second_uv: MapSet = .empty,
    /// What it wears in each of `Model.variants`, in their order (null = its
    /// own); empty when no variant names it.
    variants: []const ?Wear = &.{},
    /// The node that placed this primitive (an animator retargets by node).
    node: u32 = 0,
    /// Its morph targets, when the file gives any.
    morph: ?Morph = null,
    /// The same mesh with fewer triangles, finest first. The parser makes none:
    /// `mesh_levels.attach` does, for a renderer (docs/ASSETS.md → "Detail levels").
    levels: []const mesh_simplify.Level = &.{},
    /// Coarser still, for scattered copies occupying a handful of pixels.
    scatter_levels: []const mesh_simplify.Level = &.{},
    /// How closely each of its UV layouts packs a picture (`uv_density.zig`),
    /// for a renderer that streams them; 0 is not known.
    uv_density: [2]f32 = .{ 0, 0 },
    /// Where one that bends (a skin, morph targets) can be, whatever pose it is
    /// in; null for one that may be anywhere. `pose_bounds.attach` works it out.
    pose_bounds: ?pose_bounds.PoseBounds = null,
    /// Local box measured by the renderer's worker, before the node transform.
    local_bounds: ?Bounds = null,

    /// What it wears in `variant` (an index into `Model.variants`), or as the
    /// file leaves it.
    pub fn wear(self: *const Primitive, variant: ?u32) Wear {
        if (variant) |index| if (index < self.variants.len) if (self.variants[index]) |other| return other;
        return .{ .material = self.material, .second_uv = self.second_uv };
    }
};

/// A node of the file's hierarchy, in file order, with its parent resolved.
pub const Node = struct {
    name: []const u8 = "",
    parent: ?u32 = null,
    children: []const u32 = &.{},
    /// Rest-pose TRS. When `has_matrix` the file gave a `matrix` instead and
    /// these hold its decomposition-free identity defaults — use `matrix`, or
    /// `rest` for what turns it.
    translation: Vec = math.vec3(0, 0, 0),
    rotation: Quat = math.qidentity,
    scale: Vec = math.vec3(1, 1, 1),
    /// The file gave `matrix` (glTF forbids `matrix` together with any of TRS).
    has_matrix: bool = false,
    /// The local matrix: the file's `matrix`, else T·R·S composed.
    matrix: Mat = math.identity(),
    mesh: ?u32 = null,
    skin: ?u32 = null,

    /// How it rests in what it hangs from as a move, a turn and a size: the
    /// file's own three, or its `matrix` taken apart.
    pub fn rest(self: *const Node) matrix_parts.Parts {
        if (self.has_matrix) return matrix_parts.of(self.matrix);
        return .{ .move = self.translation, .turn = self.rotation, .size = self.scale };
    }

    /// Whether the file gives it a `matrix` that no move, turn and size make.
    /// Nothing turns such a bone: it stays as the file has it.
    pub fn isSheared(self: *const Node) bool {
        return self.has_matrix and !matrix_parts.comesApart(self.matrix);
    }
};

/// A skin: the joint nodes and their inverse bind matrices.
pub const Skin = struct {
    name: []const u8 = "",
    /// Node indices, in the order `SkinVertex.joints` indexes them.
    joints: []const u32 = &.{},
    /// One per joint, same order. Identity-filled when the file omits
    /// `inverseBindMatrices` (glTF says that means identity). They undo the
    /// vertices as `Primitive.mesh` has them, which the loader may have carried
    /// to where the skin rests (`Loader.restSkins`), not as the file has them.
    inverse_bind: []const Mat = &.{},
    /// The file's `skeleton` hint (the common root of `joints`). **Not used to
    /// build joint matrices** — see `animation/animator.zig`.
    skeleton: ?u32 = null,
};

/// How a sampler interpolates between its keyframes.
pub const Interpolation = enum { linear, step, cubicspline };

/// What an animation channel drives on its target node.
pub const Path = enum { translation, rotation, scale, weights };

/// Keyframes: `times` ascending seconds, `values` flattened.
pub const Sampler = struct {
    times: []const f32 = &.{},
    /// `times.len * components` floats for LINEAR/STEP; three times that for
    /// CUBICSPLINE (in-tangent, value, out-tangent per key).
    values: []const f32 = &.{},
    /// 3 (translation/scale), 4 (rotation) or the morph-target count (weights).
    components: usize = 3,
    interpolation: Interpolation = .linear,
};

/// One driven property of one node.
pub const Channel = struct {
    node: u32,
    path: Path,
    sampler: u32,
};

/// Where one of a model's clips comes from.
pub const ClipSource = enum {
    /// The model's own file.
    model,
    /// A pose of the file beside it (`animation/pose_file.zig`): it stands still.
    pose,
    /// Another model's, made over for this one's skeleton
    /// (`animation/retarget.zig`).
    borrowed,
};

/// A named clip.
pub const Animation = struct {
    name: []const u8 = "",
    channels: []const Channel = &.{},
    samplers: []const Sampler = &.{},
    /// The largest keyframe time over every sampler, in seconds.
    duration: f32 = 0,
    source: ClipSource = .model,
};

/// A loaded file. All slices live in `arena`; call `deinit` once.
pub const Model = struct {
    arena: *std.heap.ArenaAllocator,
    primitives: []Primitive = &.{},
    materials: []Material = &.{},
    images: []Image = &.{},
    /// The external files this model loaded (buffers, images), each a path
    /// relative to the model's folder in `externalPath`'s form: decoded,
    /// `/`-separated, inside the folder. Once per file.
    dependencies: []const []const u8 = &.{},
    /// The other models it borrows clips from (`animation/kept_clips.zig`), by
    /// their paths in the project: when one changes, so does this.
    lenders: []const []const u8 = &.{},
    /// The file's node hierarchy in file order, parents resolved.
    nodes: []Node = &.{},
    skins: []Skin = &.{},
    animations: []Animation = &.{},
    /// The looks the file offers (`KHR_materials_variants`), by name.
    variants: []const []const u8 = &.{},
    /// The names of all its shapes, whichever parts have them.
    shapes: morph_targets.Names = .{},
    /// What the file asks for that was left out (docs/ASSETS.md → "glTF
    /// extensions").
    notes: Notes = .{},
    /// What its import settings put between the file's space and the entity's
    /// (scale, up axis): what `applyImport` composed onto every primitive.
    import_root: Mat = math.identity(),

    fn init(parent: Allocator) error{OutOfMemory}!Model {
        const arena = try parent.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(parent);
        return .{ .arena = arena };
    }

    pub fn deinit(self: *Model) void {
        const parent = self.arena.child_allocator;
        self.arena.deinit();
        parent.destroy(self.arena);
        self.* = undefined;
    }

    /// True when some primitive carries `name` (the `#Name` selector matches).
    pub fn hasPrimitiveNamed(self: *const Model, name: []const u8) bool {
        for (self.primitives) |primitive| {
            if (std.mem.eql(u8, primitive.name, name)) return true;
        }
        return false;
    }

    /// The look named `name`, whatever its case, or null.
    pub fn findVariant(self: *const Model, name: []const u8) ?u32 {
        for (self.variants, 0..) |variant, index| {
            if (std.ascii.eqlIgnoreCase(variant, name)) return @intCast(index);
        }
        return null;
    }

    /// The clip named `name`, or null.
    pub fn findAnimation(self: *const Model, name: []const u8) ?*const Animation {
        for (self.animations) |*clip| {
            if (std.mem.eql(u8, clip.name, name)) return clip;
        }
        return null;
    }

    /// True when some primitive is skinned (the renderer needs the skinned pipeline).
    pub fn isSkinned(self: *const Model) bool {
        for (self.primitives) |primitive| {
            if (primitive.skin != null) return true;
        }
        return false;
    }

    /// Total triangles over every primitive.
    pub fn triangleCount(self: *const Model) usize {
        var total: usize = 0;
        for (self.primitives) |primitive| total += primitive.mesh.triangleCount();
        return total;
    }

    /// The axis-aligned box around every vertex as it is DRAWN: each primitive's
    /// vertices through its `transform` (so after `applyImport`, in the engine's
    /// frame). Null for a file with no vertices at all. Skinned primitives count
    /// at their bind pose, which is what they draw without an `Animator`, and
    /// where the skin rests (`Loader.restSkins`).
    pub fn bounds(self: *const Model) ?Bounds {
        return self.boundsNamed(null);
    }

    /// `bounds` over the primitives a `#Node` selector draws: every one named
    /// `name`, or all of them when `name` is null. Null when none match —
    /// the selector names nothing, and nothing is drawn.
    pub fn boundsNamed(self: *const Model, name: ?[]const u8) ?Bounds {
        var box = Bounds.empty;
        var seen = false;
        for (self.primitives) |*primitive| {
            if (name) |wanted| {
                if (!std.mem.eql(u8, primitive.name, wanted)) continue;
            }
            for (primitive.mesh.vertices) |vertex| {
                box.include(placePoint(primitive.transform, .{ vertex.px, vertex.py, vertex.pz }));
                seen = true;
            }
        }
        return if (seen) box else null;
    }

    /// Bring the file into the engine's frame the way its import settings say
    /// (docs/ASSETS.md → "Import settings"). A default `options` changes
    /// nothing. Allocates in the model's arena, so the result is freed by
    /// `deinit` like everything else.
    ///
    /// **Merge** (first, when asked): every UNSKINNED primitive's vertices are
    /// carried through its node transform — positions by the matrix, normals by
    /// its inverse transpose and renormalised, triangles re-wound where the
    /// node mirrors (a negative determinant), so a mirrored copy still faces
    /// out — and concatenated in file order into ONE primitive named
    /// `merged_name`, placed at identity and wearing the material of the first
    /// primitive that has one. A skinned primitive is never merged: its
    /// vertices follow joints, not a node, and baking would freeze it. A file
    /// with fewer than two unskinned primitives has nothing to merge.
    ///
    /// **Scale and up axis** (then): `ImportOptions.rootMatrix` is composed
    /// onto every primitive's placement, AFTER its node transform. The vertices
    /// themselves are not touched — a skinned mesh's inverse bind matrices are
    /// written against them — so the renderer, the importer and the physics
    /// all see the change through `Primitive.transform`.
    pub fn applyImport(self: *Model, options: ImportOptions) Error!void {
        if (options.isNone()) return;
        if (options.merge) try self.mergeStatic();
        const root = options.rootMatrix();
        for (self.primitives) |*primitive| primitive.transform = math.mul(primitive.transform, root);
        self.import_root = math.mul(self.import_root, root);
    }

    /// The `merge` half of `applyImport`.
    fn mergeStatic(self: *Model) Error!void {
        const arena = self.arena.allocator();
        var vertex_total: usize = 0;
        var index_total: usize = 0;
        var static_count: usize = 0;
        // The first primitive with a material: the whole mesh wears its look.
        var worn: ?*const Primitive = null;
        var first_node: u32 = 0;
        for (self.primitives) |*primitive| {
            if (primitive.skin != null or primitive.morph != null) continue;
            if (static_count == 0) first_node = primitive.node;
            static_count += 1;
            vertex_total += primitive.mesh.vertices.len;
            index_total += primitive.mesh.indices.len;
            if (worn == null and primitive.material != null) worn = primitive;
        }
        if (static_count < 2) return;
        if (vertex_total > std.math.maxInt(u32)) return error.Unsupported;

        const vertices = try arena.alloc(Vertex, vertex_total);
        const indices = try arena.alloc(u32, index_total);
        // The second layout of the material worn; a primitive without one has
        // a single layout for every map.
        const uvs1: ?[][2]f32 = if (worn != null and worn.?.uvs1 != null) try arena.alloc([2]f32, vertex_total) else null;
        var vertex_at: usize = 0;
        var index_at: usize = 0;
        for (self.primitives) |primitive| {
            if (primitive.skin != null or primitive.morph != null) continue;
            const normal_matrix = normalMatrix(primitive.transform);
            for (primitive.mesh.vertices, vertices[vertex_at..][0..primitive.mesh.vertices.len]) |source, *out| {
                const position = placePoint(primitive.transform, .{ source.px, source.py, source.pz });
                const normal = normal_matrix.apply(.{ source.nx, source.ny, source.nz });
                out.* = .{
                    .px = position[0],
                    .py = position[1],
                    .pz = position[2],
                    .nx = normal[0],
                    .ny = normal[1],
                    .nz = normal[2],
                    .u = source.u,
                    .v = source.v,
                };
            }
            if (uvs1) |laid| for (laid[vertex_at..][0..primitive.mesh.vertices.len], primitive.mesh.vertices, 0..) |*out, source, index| {
                out.* = if (primitive.uvs1) |own| own[index] else .{ source.u, source.v };
            };
            const base: u32 = @intCast(vertex_at);
            const out_indices = indices[index_at..][0..primitive.mesh.indices.len];
            for (primitive.mesh.indices, out_indices) |source, *out| out.* = base + source;
            // A mirroring node turns every triangle inside out; swapping two
            // corners turns it back, so the culled face is still the back.
            if (normal_matrix.mirrors) {
                var corner: usize = 0;
                while (corner + 2 < out_indices.len) : (corner += 3) {
                    std.mem.swap(u32, &out_indices[corner + 1], &out_indices[corner + 2]);
                }
            }
            vertex_at += primitive.mesh.vertices.len;
            index_at += primitive.mesh.indices.len;
        }

        const merged = Primitive{
            .name = merged_name,
            .mesh = .{ .vertices = vertices, .indices = indices, .allocator = arena },
            .transform = math.identity(),
            .material = if (worn) |primitive| primitive.material else null,
            .node = first_node,
            .uvs1 = uvs1,
            .second_uv = if (worn) |primitive| primitive.second_uv else .empty,
            .variants = if (worn) |primitive| primitive.variants else &.{},
        };
        var kept: std.ArrayList(Primitive) = .empty;
        var placed_merged = false;
        for (self.primitives) |primitive| {
            if (primitive.skin != null or primitive.morph != null) {
                try kept.append(arena, primitive);
            } else if (!placed_merged) {
                // Where the first unskinned primitive was, so draw order
                // relative to the skinned ones is kept.
                try kept.append(arena, merged);
                placed_merged = true;
            }
        }
        self.primitives = try kept.toOwnedSlice(arena);
    }
};

/// How a node transform carries NORMALS: the inverse transpose of its upper
/// 3x3 (row vectors, so `n · (A⁻¹)ᵀ`), plus whether it mirrors. Built once per
/// primitive by `Model.mergeStatic`.
const NormalMatrix = struct {
    rows: [3][3]f32,
    /// The determinant is negative: the node turns the surface inside out.
    mirrors: bool,

    /// `normal` carried and renormalised. A degenerate normal stays as it was.
    fn apply(self: NormalMatrix, normal: [3]f32) [3]f32 {
        var out: [3]f32 = .{ 0, 0, 0 };
        for (0..3) |column| {
            for (0..3) |row| out[column] += normal[row] * self.rows[row][column];
        }
        const length = @sqrt(out[0] * out[0] + out[1] * out[1] + out[2] * out[2]);
        if (!(length > 1e-12)) return normal;
        return .{ out[0] / length, out[1] / length, out[2] / length };
    }

    /// A morph target's change to `normal`, carried as `apply` carries it:
    /// over the same length, so the two still add up to the same direction.
    fn applyDelta(self: NormalMatrix, normal: [3]f32, delta: [3]f32) [3]f32 {
        var length: f32 = 0;
        var out: [3]f32 = .{ 0, 0, 0 };
        for (0..3) |column| {
            var lane: f32 = 0;
            for (0..3) |row| {
                lane += normal[row] * self.rows[row][column];
                out[column] += delta[row] * self.rows[row][column];
            }
            length += lane * lane;
        }
        length = @sqrt(length);
        if (!(length > 1e-12)) return delta;
        return .{ out[0] / length, out[1] / length, out[2] / length };
    }
};

/// `matrix` with its upper 3x3 brought to lanes of at most 1, so that a
/// quantized file's scale (1/4096 and less) squared is not lost. Directions
/// carried by it are the same.
fn unitScaled(matrix: Mat) Mat {
    var largest: f32 = 0;
    for (0..3) |row| {
        const lanes: [4]f32 = matrix[row];
        for (lanes[0..3]) |lane| largest = @max(largest, @abs(lane));
    }
    var out = matrix;
    if (largest > 0) {
        for (0..3) |row| out[row] = matrix[row] * @as(math.Vec, @splat(1 / largest));
    }
    return out;
}

/// How far from identity a lane may be for a skin to count as resting where
/// its vertices already are: what exporters' rounding leaves.
const rest_tolerance: f32 = 1e-5;

fn nearIdentity(matrix: Mat) bool {
    const identity = math.identity();
    for (0..4) |row| {
        const lanes: [4]f32 = matrix[row];
        const wanted: [4]f32 = identity[row];
        for (lanes, wanted) |lane, want| {
            if (!(@abs(lane - want) <= rest_tolerance)) return false;
        }
    }
    return true;
}

/// The inverse of a placement (rotation, scale, shear and a move). Null when
/// it has none that f32 can hold, when it mirrors (undoing that would turn the
/// surface inside out), or when a lane is not a number.
fn placementInverse(matrix: Mat) ?Mat {
    var m: [4][4]f64 = undefined;
    for (&m, 0..) |*row, index| {
        const lanes: [4]f32 = matrix[index];
        for (row, lanes) |*out, lane| {
            if (!std.math.isFinite(lane)) return null;
            out.* = lane;
        }
    }
    for (m, [4]f64{ 0, 0, 0, 1 }) |row, want| {
        if (@abs(row[3] - want) > rest_tolerance) return null;
    }
    var cofactor: [3][3]f64 = undefined;
    for (0..3) |row| {
        for (0..3) |column| {
            const a = (row + 1) % 3;
            const b = (row + 2) % 3;
            const c = (column + 1) % 3;
            const d = (column + 2) % 3;
            cofactor[row][column] = m[a][c] * m[b][d] - m[a][d] * m[b][c];
        }
    }
    const determinant = m[0][0] * cofactor[0][0] + m[0][1] * cofactor[0][1] + m[0][2] * cofactor[0][2];
    if (!(determinant > 0)) return null;
    var out: [4][4]f32 = @splat(.{ 0, 0, 0, 0 });
    out[3][3] = 1;
    for (0..3) |row| {
        for (0..3) |column| out[row][column] = @floatCast(cofactor[column][row] / determinant);
    }
    for (0..3) |column| {
        var moved: f64 = 0;
        for (0..3) |row| moved -= m[3][row] * cofactor[column][row] / determinant;
        out[3][column] = @floatCast(moved);
    }
    for (out) |row| {
        for (row) |lane| if (!std.math.isFinite(lane)) return null;
    }
    return .{ out[0], out[1], out[2], out[3] };
}

/// Where node `index` rests in the scene: its matrix through its ancestors'.
/// Null past `max_node_depth`, which is a cycle.
fn restWorld(nodes: []const Node, index: u32) ?Mat {
    var world = nodes[index].matrix;
    var parent = nodes[index].parent;
    var depth: u32 = 0;
    while (parent) |at| : (parent = nodes[at].parent) {
        depth += 1;
        if (depth > max_node_depth) return null;
        world = math.mul(world, nodes[at].matrix);
    }
    return world;
}

/// Most vertices `Loader.posePrimitives` copies for one file: a small file can
/// name one mesh from thousands of skins. From the second skin of a mesh on, the
/// points its shapes move count as well.
const max_posed_vertices: usize = 1 << 22;

/// The normal matrix of `matrix`'s upper 3x3. The cofactor matrix is the
/// inverse transpose times the determinant, so it points the same way up to
/// that sign — which is corrected here, since a mirrored surface's outward
/// normal is still outward. A singular matrix (a zero scale) keeps the
/// cofactors, which is the best direction there is.
fn normalMatrix(matrix: Mat) NormalMatrix {
    var linear: [3][3]f32 = undefined;
    for (0..3) |row| {
        const lanes: [4]f32 = matrix[row];
        linear[row] = .{ lanes[0], lanes[1], lanes[2] };
    }
    var cofactor: [3][3]f32 = undefined;
    for (0..3) |row| {
        for (0..3) |column| {
            const row_a = (row + 1) % 3;
            const row_b = (row + 2) % 3;
            const column_a = (column + 1) % 3;
            const column_b = (column + 2) % 3;
            cofactor[row][column] = linear[row_a][column_a] * linear[row_b][column_b] - linear[row_a][column_b] * linear[row_b][column_a];
        }
    }
    const determinant = linear[0][0] * cofactor[0][0] + linear[0][1] * cofactor[0][1] + linear[0][2] * cofactor[0][2];
    if (determinant < 0) {
        for (&cofactor) |*row| {
            for (row) |*value| value.* = -value.*;
        }
    }
    return .{ .rows = cofactor, .mirrors = determinant < 0 };
}

/// An axis-aligned box in the model's (or the engine's) frame.
pub const Bounds = struct {
    min: [3]f32,
    max: [3]f32,

    /// A box that any point grows: `include` the first point to start it.
    pub const empty: Bounds = .{
        .min = .{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32) },
        .max = .{ -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) },
    };

    /// Grow the box to hold `point`.
    pub fn include(self: *Bounds, point: [3]f32) void {
        for (0..3) |axis| {
            self.min[axis] = @min(self.min[axis], point[axis]);
            self.max[axis] = @max(self.max[axis], point[axis]);
        }
    }

    /// Size along each axis.
    pub fn extent(self: Bounds) [3]f32 {
        return .{ self.max[0] - self.min[0], self.max[1] - self.min[1], self.max[2] - self.min[2] };
    }

    /// The box around this one's eight corners after `matrix` — exact for the
    /// import transform, whose rotation is a quarter turn.
    pub fn transformed(self: Bounds, matrix: Mat) Bounds {
        var out = Bounds.empty;
        for (0..8) |corner| {
            const point = [3]f32{
                if (corner & 1 != 0) self.max[0] else self.min[0],
                if (corner & 2 != 0) self.max[1] else self.min[1],
                if (corner & 4 != 0) self.max[2] else self.min[2],
            };
            out.include(placePoint(matrix, point));
        }
        return out;
    }
};

/// `point` (a position, w = 1) through a row-major `math.Mat` — the renderer's
/// convention, translation in row 3. The ONE place a model's vertex is placed
/// on the CPU: the importer's bounds, the collision geometry and `merge` all
/// come through here, so they cannot disagree with the picture about which
/// way round a matrix is.
pub fn placePoint(matrix: Mat, point: [3]f32) [3]f32 {
    const placed = math.mul(math.vec4(point[0], point[1], point[2], 1), matrix);
    return .{ placed[0], placed[1], placed[2] };
}

/// A direction through `matrix`, its move left out.
fn turnPoint(matrix: Mat, direction: [3]f32) [3]f32 {
    const turned = math.mul(math.vec4(direction[0], direction[1], direction[2], 0), matrix);
    return .{ turned[0], turned[1], turned[2] };
}

/// How a model file is brought into the engine's frame — the model keys of its
/// import sidecar (`scale`, `up_axis`, `merge`; docs/ASSETS.md → "Import
/// settings"), turned into what the loader does by `Model.applyImport`.
///
/// Every consumer of a model's geometry applies the same options through that
/// one function: the renderer's cache (`assets/cache.zig`), `mesh` and
/// `convex` colliders (`physics/mesh_shapes.zig`) and the importer's bounds
/// (`assets/import.zig`). So what is drawn, what collides and where a drop
/// stands the model cannot disagree.
pub const ImportOptions = struct {
    /// Uniform scale about the file's origin. 0.01 turns centimetres into
    /// metres, 0.001 millimetres.
    scale: f32 = 1,
    /// The file calls +Z up (Blender's own axes, most CAD): turn it a quarter
    /// turn about X, -90 degrees, so the file's +Z becomes the engine's +Y and
    /// the file's -Y (Blender's forward) becomes +Z. A point `(x, y, z)` of the
    /// file lands at `(x, z, -y)`.
    z_up: bool = false,
    /// Bake every unskinned primitive's node transform into its vertices and
    /// concatenate them into ONE primitive named `merged_name` — one vertex
    /// buffer, one draw call. See `Model.applyImport` for the whole rule.
    merge: bool = false,

    /// True when these options change nothing at all.
    pub fn isNone(self: ImportOptions) bool {
        return self.scale == 1 and !self.z_up and !self.merge;
    }

    /// The matrix every primitive is placed through AFTER its own node
    /// transform (row-major, row vectors: `vertex · node · root · entity`).
    pub fn rootMatrix(self: ImportOptions) Mat {
        const scale = self.scale;
        if (!self.z_up) return math.scaling(scale, scale, scale);
        return .{
            math.vec4(scale, 0, 0, 0),
            math.vec4(0, 0, -scale, 0),
            math.vec4(0, scale, 0, 0),
            math.vec4(0, 0, 0, 1),
        };
    }
};

/// The name the one primitive `merge` makes answers to. A `#Node` selector
/// names nothing in a merged file: merge is for a file drawn whole.
pub const merged_name = "merged";

/// Parse a `.gltf` or `.glb` from memory. External URIs go through `resolver`
/// (null: they fail with `MissingResource`). Caller owns the `Model`.
pub fn parse(parent: Allocator, bytes: []const u8, resolver: ?Resolver, diag: ?*Diag) Error!Model {
    return parseModel(parent, bytes, resolver, diag, false);
}

/// Keep authored weights so a model check measures them before the renderer
/// repairs them. Never put this copy into a renderer or animator.
pub fn inspect(parent: Allocator, bytes: []const u8, resolver: ?Resolver) Error!Model {
    return parseModel(parent, bytes, resolver, null, true);
}

/// A surface normal through a primitive's placement, including uneven scale.
pub fn placeNormal(matrix: Mat, normal: [3]f32) [3]f32 {
    return normalMatrix(matrix).apply(normal);
}

fn parseModel(parent: Allocator, bytes: []const u8, resolver: ?Resolver, diag: ?*Diag, keep_weights: bool) Error!Model {
    var model = try Model.init(parent);
    errdefer model.deinit();
    var loader = Loader{
        .keep_weights = keep_weights,
        .arena = model.arena.allocator(),
        .model = &model,
        .resolver = resolver,
        .diag = diag,
    };
    try loader.run(bytes);
    return model;
}

pub const LoadFileError = Error || error{ReadFailed};

/// Read and parse the file at `path`; relative URIs resolve against its
/// directory. Caller owns the `Model`.
pub fn loadFile(parent: Allocator, path: []const u8, diag: ?*Diag) LoadFileError!Model {
    const io = blocking_io.io();
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, parent, .limited(max_file_bytes)) catch |err| {
        if (diag) |out| out.set("cannot read {s} ({s})", .{ path, @errorName(err) });
        return error.ReadFailed;
    };
    defer parent.free(bytes);
    var file_resolver = FileResolver{ .dir = std.fs.path.dirname(path) orelse "." };
    return parse(parent, bytes, file_resolver.resolver(), diag);
}

/// Wrap a JSON document and a binary chunk into a `.glb` (the fixtures and any
/// tool that writes models). Caller owns the bytes.
pub fn encodeGlb(allocator: Allocator, json: []const u8, bin: []const u8) error{OutOfMemory}![]u8 {
    const json_padded = (json.len + 3) / 4 * 4;
    const bin_padded = (bin.len + 3) / 4 * 4;
    const total = 12 + 8 + json_padded + (if (bin.len > 0) 8 + bin_padded else 0);
    const out = try allocator.alloc(u8, total);
    std.mem.writeInt(u32, out[0..4], glb_magic, .little);
    std.mem.writeInt(u32, out[4..8], glb_version, .little);
    std.mem.writeInt(u32, out[8..12], @intCast(total), .little);
    std.mem.writeInt(u32, out[12..16], @intCast(json_padded), .little);
    std.mem.writeInt(u32, out[16..20], json_chunk, .little);
    @memcpy(out[20..][0..json.len], json);
    @memset(out[20 + json.len ..][0 .. json_padded - json.len], ' ');
    if (bin.len > 0) {
        const at = 20 + json_padded;
        std.mem.writeInt(u32, out[at..][0..4], @intCast(bin_padded), .little);
        std.mem.writeInt(u32, out[at + 4 ..][0..4], bin_chunk, .little);
        @memcpy(out[at + 8 ..][0..bin.len], bin);
        @memset(out[at + 8 + bin.len ..][0 .. bin_padded - bin.len], 0);
    }
    return out;
}

/// Reads external files from the model's folder on disk. It is handed paths
/// `externalPath` already accepted (see `Resolver`), so it joins and reads —
/// decoding here again would turn `%252e%252e` into a `..` the check never saw.
pub const FileResolver = struct {
    dir: []const u8,

    pub fn resolver(self: *FileResolver) Resolver {
        return .{ .ctx = self, .loadFn = load };
    }

    fn load(ctx: *anyopaque, allocator: Allocator, relative: []const u8) anyerror![]u8 {
        const self: *FileResolver = @ptrCast(@alignCast(ctx));
        const path = try std.fs.path.join(allocator, &.{ self.dir, relative });
        defer allocator.free(path);
        return std.Io.Dir.cwd().readFileAlloc(blocking_io.io(), path, allocator, .limited(max_file_bytes));
    }
};

/// What `externalPath` made of an external URI.
pub const ExternalPath = union(enum) {
    /// The file, relative to the model's folder: percent-decoded, `/` between
    /// segments, no `.` or `..` left, never empty. Owned by the caller's
    /// allocator.
    path: []u8,
    /// Why the URI was refused, completing "uri \"…\" …" (static text).
    refused: []const u8,
};

/// **The rule every external glTF reference is held to** (docs/ASSETS.md →
/// "External files"): a model may name `data:` URIs (handled by the loader
/// before this) and files inside its own folder — nothing else. Applied to the
/// URI once, here, by the loader, before any resolver sees it, so the renderer,
/// `zigame check`, the importer (which COPIES what a model names into the
/// project) and a from-memory parse all read the same set of files.
///
/// In order: `%XX` escapes are decoded (once — `%252e` is the file name
/// `%2e`, not a dot); a control byte (a NUL truncates a C path) is refused; a
/// `:` is refused (a scheme such as `file:` or `https:`, a drive such as `C:`,
/// an NTFS stream); a leading `/` or `\` is refused (absolute, or a `\\server`
/// share); `\` becomes `/`; `.` segments go, and a `..` removes the segment
/// before it — one with nothing left to remove climbs out and is refused; a
/// segment ending in a dot or a space is refused, because Windows drops those
/// (`.. ` and `...` would reach the parent there); and a path left empty names
/// no file.
pub fn externalPath(allocator: Allocator, uri: []const u8) error{OutOfMemory}!ExternalPath {
    const decoded = try percentDecode(allocator, uri);
    defer allocator.free(decoded);
    for (decoded) |byte| {
        if (byte < 0x20 or byte == 0x7f) return .{ .refused = "holds a control character" };
    }
    if (std.mem.indexOfScalar(u8, decoded, ':') != null)
        return .{ .refused = "names a scheme or a drive; a model reads data: URIs and files in its own folder" };
    if (decoded.len > 0 and (decoded[0] == '/' or decoded[0] == '\\'))
        return .{ .refused = "is an absolute path; a model reads files in its own folder" };

    var out = try std.ArrayList(u8).initCapacity(allocator, decoded.len);
    errdefer out.deinit(allocator);
    var segments = std.mem.tokenizeAny(u8, decoded, "/\\");
    while (segments.next()) |segment| {
        if (std.mem.eql(u8, segment, ".")) continue;
        if (std.mem.eql(u8, segment, "..")) {
            if (out.items.len == 0) {
                out.deinit(allocator);
                return .{ .refused = "climbs out of the model's folder" };
            }
            out.shrinkRetainingCapacity(std.mem.lastIndexOfScalar(u8, out.items, '/') orelse 0);
            continue;
        }
        const last = segment[segment.len - 1];
        if (last == '.' or last == ' ') {
            out.deinit(allocator);
            return .{ .refused = "has a segment ending in a dot or a space, which Windows reads as another name" };
        }
        if (out.items.len > 0) out.appendAssumeCapacity('/');
        out.appendSliceAssumeCapacity(segment);
    }
    if (out.items.len == 0) {
        out.deinit(allocator);
        return .{ .refused = "names no file" };
    }
    return .{ .path = try out.toOwnedSlice(allocator) };
}

/// Decode `%XX` escapes of a URI path. Caller frees.
pub fn percentDecode(allocator: Allocator, uri: []const u8) error{OutOfMemory}![]u8 {
    var out = try std.ArrayList(u8).initCapacity(allocator, uri.len);
    errdefer out.deinit(allocator);
    var index: usize = 0;
    while (index < uri.len) : (index += 1) {
        if (uri[index] == '%' and index + 2 < uri.len) {
            if (std.fmt.parseInt(u8, uri[index + 1 .. index + 3], 16)) |byte| {
                try out.append(allocator, byte);
                index += 2;
                continue;
            } else |_| {}
        }
        try out.append(allocator, uri[index]);
    }
    return out.toOwnedSlice(allocator);
}

// ─── The loader ─────────────────────────────────────────────────────────────

const ComponentType = enum(u32) {
    byte = 5120,
    unsigned_byte = 5121,
    short = 5122,
    unsigned_short = 5123,
    unsigned_int = 5125,
    float = 5126,

    fn size(self: ComponentType) usize {
        return switch (self) {
            .byte, .unsigned_byte => 1,
            .short, .unsigned_short => 2,
            .unsigned_int, .float => 4,
        };
    }
};

/// The largest element an accessor holds (a MAT4 of 4-byte components), all
/// zeros: what every element of an accessor without a buffer view reads.
const zero_element: [64]u8 = @splat(0);

/// One unsigned integer of `component` at the start of `at` (an index, a
/// joint); 0 for a signed or float type, which every caller has refused.
fn readUnsigned(component: ComponentType, at: []const u8) u32 {
    return switch (component) {
        .unsigned_byte => at[0],
        .unsigned_short => std.mem.readInt(u16, at[0..2], .little),
        .unsigned_int => std.mem.readInt(u32, at[0..4], .little),
        .byte, .short, .float => 0,
    };
}

/// The elements a sparse accessor replaces (glTF 2.0 § 3.6.2.3): `count`
/// element indices, strictly increasing, and one tightly packed element per
/// index. `Loader.sparse` checked both arrays and every index before this
/// exists, so `find` stays inside them.
const Sparse = struct {
    count: usize,
    indices: []const u8,
    index_component: ComponentType,
    values: []const u8,

    fn index(self: *const Sparse, slot: usize) u32 {
        return readUnsigned(self.index_component, self.indices[slot * self.index_component.size() ..]);
    }

    /// The slot holding `element`'s replacement, if it has one.
    fn find(self: *const Sparse, element: usize) ?usize {
        var low: usize = 0;
        var high = self.count;
        while (low < high) {
            const middle = low + (high - low) / 2;
            const at = self.index(middle);
            if (at == element) return middle;
            if (at < element) low = middle + 1 else high = middle;
        }
        return null;
    }
};

/// A resolved accessor: where its elements are and how to decode them.
/// Nothing is copied: a sparse accessor's listed elements are looked up
/// where the file holds them, and one without a buffer view reads
/// `zero_element` with a stride of 0.
const Accessor = struct {
    data: []const u8,
    stride: usize,
    count: usize,
    component: ComponentType,
    components: usize,
    normalized: bool,
    sparse: ?Sparse = null,

    /// The bytes of one element: its sparse replacement when it has one,
    /// else its place in `data`.
    fn elementBytes(self: *const Accessor, element: usize) []const u8 {
        const size = self.component.size() * self.components;
        if (self.sparse) |*sparse| {
            if (sparse.find(element)) |slot| return sparse.values[slot * size ..][0..size];
        }
        return self.data[element * self.stride ..][0..size];
    }

    fn readFloat(self: *const Accessor, element: usize, component: usize) f32 {
        return self.decodeFloat(self.elementBytes(element), component);
    }

    /// One component of an element's bytes, as `readFloat` reads it.
    fn decodeFloat(self: *const Accessor, bytes: []const u8, component: usize) f32 {
        const at = bytes[component * self.component.size() ..];
        return switch (self.component) {
            .float => @bitCast(std.mem.readInt(u32, at[0..4], .little)),
            .byte => blk: {
                const raw: i8 = @bitCast(at[0]);
                const value: f32 = @floatFromInt(raw);
                break :blk if (self.normalized) @max(value / 127.0, -1.0) else value;
            },
            .unsigned_byte => blk: {
                const value: f32 = @floatFromInt(at[0]);
                break :blk if (self.normalized) value / 255.0 else value;
            },
            .short => blk: {
                const raw = std.mem.readInt(i16, at[0..2], .little);
                const value: f32 = @floatFromInt(raw);
                break :blk if (self.normalized) @max(value / 32767.0, -1.0) else value;
            },
            .unsigned_short => blk: {
                const value: f32 = @floatFromInt(std.mem.readInt(u16, at[0..2], .little));
                break :blk if (self.normalized) value / 65535.0 else value;
            },
            .unsigned_int => @floatFromInt(std.mem.readInt(u32, at[0..4], .little)),
        };
    }

    fn readVec3(self: *const Accessor, element: usize) [3]f32 {
        const bytes = self.elementBytes(element);
        return .{ self.decodeFloat(bytes, 0), self.decodeFloat(bytes, 1), self.decodeFloat(bytes, 2) };
    }

    fn readIndex(self: *const Accessor, element: usize) u32 {
        return self.readUint(element, 0);
    }

    /// One unsigned component of an element (`JOINTS_0` is a VEC4 of them, so
    /// `readIndex`, which only reaches lane 0, is not enough). Signed and
    /// float types are rejected before any index is read.
    fn readUint(self: *const Accessor, element: usize, component: usize) u32 {
        return readUnsigned(self.component, self.elementBytes(element)[component * self.component.size() ..]);
    }
};

/// A few names for one sentence: `"a, b and c"`, or `"a, b, c, d, e and 3
/// more"`. One given twice counts once while it is among those kept.
const NameList = struct {
    const kept_max = 5;
    kept: [kept_max][]const u8 = undefined,
    count: usize = 0,
    buffer: [kept_max * (max_plain_name + 2) + 32]u8 = undefined,

    fn add(self: *NameList, name: []const u8) void {
        for (self.kept[0..@min(self.count, kept_max)]) |earlier| {
            if (std.mem.eql(u8, earlier, name)) return;
        }
        if (self.count < kept_max) self.kept[self.count] = name;
        self.count += 1;
    }

    fn text(self: *NameList) []const u8 {
        var out = std.Io.Writer.fixed(&self.buffer);
        const shown = @min(self.count, kept_max);
        for (self.kept[0..shown], 0..) |name, index| {
            const last = index + 1 == self.count;
            out.print("{s}{s}", .{ if (index == 0) "" else if (last) " and " else ", ", name }) catch break;
        }
        if (self.count > shown) out.print(" and {d} more", .{self.count - shown}) catch {};
        return out.buffered();
    }
};

const max_plain_name = 64;

/// A name from the file that a sentence repeats (an extension, a MIME type),
/// or a stand-in when it is not letters, digits and the marks such names use:
/// what is said reaches a terminal and the chat.
fn plainName(name: []const u8) []const u8 {
    const stand_in = "something with an unreadable name";
    if (name.len == 0 or name.len > max_plain_name) return stand_in;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "_-+./", byte) == null) return stand_in;
    }
    return name;
}

/// `object.extensions[name]`, when it is there.
pub fn extensionOf(object: std.json.ObjectMap, name: []const u8) ?std.json.ObjectMap {
    const extensions = getObject(object.get("extensions")) orelse return null;
    return getObject(extensions.get(name));
}

/// A mesh primitive before placement: the geometry plus its material.
const MeshPrimitive = struct {
    mesh: Mesh,
    material: ?u32,
    skin_vertices: ?[]const SkinVertex = null,
    morph: ?Morph = null,
    colors: ?[]const [4]u8 = null,
    uvs1: ?[]const [2]f32 = null,
    second_uv: MapSet = .empty,
    variants: []const ?Wear = &.{},
};

/// A glTF mesh: its primitives and name.
const MeshEntry = struct { name: []const u8, primitives: []MeshPrimitive };

const BufferViewSlice = struct { data: []const u8, stride: ?usize };

const Loader = struct {
    keep_weights: bool = false,
    arena: Allocator,
    model: *Model,
    resolver: ?Resolver,
    diag: ?*Diag,
    root: std.json.ObjectMap = undefined,
    bin: ?[]const u8 = null,
    buffers: [][]const u8 = &.{},
    meshes: []MeshEntry = &.{},
    /// Each material's `KHR_texture_transform` on its base-colour texture.
    map_layouts: []gltf_material.Layouts = &.{},
    /// Per skin, what `posePrimitives` carries its vertices through.
    rests: []?Mat = &.{},
    posed: std.AutoHashMapUnmanaged(struct { mesh: usize, skin: u32 }, []const MeshPrimitive) = .empty,
    /// The meshes in it.
    posed_before: std.AutoHashMapUnmanaged(usize, void) = .empty,
    posed_vertices: usize = 0,
    /// Points the shapes so far were looked for in, and those they move.
    shape_reads: usize = 0,
    shape_points: usize = 0,
    dependencies: std.ArrayList([]const u8) = .empty,
    /// Every external file loaded so far, by URI: a file that names one
    /// texture three hundred times loads it once, not three hundred times
    /// (found by the fuzz harness: 6 KB of JSON held 12 MB and asked for more).
    loaded: std.StringHashMapUnmanaged([]const u8) = .empty,

    fn fail(self: *Loader, err: Error, comptime fmt: []const u8, args: anytype) Error {
        if (self.diag) |diag| diag.set(fmt, args);
        return err;
    }

    fn run(self: *Loader, bytes: []const u8) Error!void {
        const json_text = try self.splitContainer(bytes);
        const parsed = std.json.parseFromSliceLeaky(Value, self.arena, json_text, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.fail(error.InvalidJson, "invalid glTF JSON ({s})", .{@errorName(err)}),
        };
        self.root = switch (parsed) {
            .object => |object| object,
            else => return self.fail(error.InvalidDocument, "glTF document is not a JSON object", .{}),
        };
        if (getObject(self.root.get("asset"))) |asset| {
            if (getString(asset.get("version"))) |version| {
                if (!std.mem.startsWith(u8, version, "2.")) return self.fail(error.Unsupported, "glTF version {s} (only 2.x is supported)", .{version});
            }
        }
        try self.checkExtensions();
        try self.loadBuffers();
        try self.loadImages();
        try self.loadMaterials();
        try self.loadVariants();
        try self.loadMeshes();
        try self.loadNodes();
        try self.loadSkins();
        try self.loadAnimations();
        try self.flattenNodes();
        try self.nameShapes();
        self.model.dependencies = try self.dependencies.toOwnedSlice(self.arena);
    }

    /// Refuse a file that REQUIRES an extension this loader does not read, in
    /// words that say what to do; note the ones it merely uses.
    fn checkExtensions(self: *Loader) Error!void {
        for (getArray(self.root.get("extensionsRequired")) orelse &.{}) |value| {
            const name = plainName(getString(value) orelse "");
            if (readsExtension(name)) continue;
            if (convertedExtension(name)) |what| {
                return self.fail(error.Unsupported, "it holds {s} ({s}) and needs converting: `zigame asset <dir> add` does it, or export it again uncompressed", .{ what, name });
            }
            return self.fail(error.Unsupported, "it requires {s}, which the engine does not read; export it again without that extension", .{name});
        }
        var ignored: NameList = .{};
        for (getArray(self.root.get("extensionsUsed")) orelse &.{}) |value| {
            const name = plainName(getString(value) orelse "");
            // A converted one that is not required has a plain copy beside it.
            if (readsExtension(name) or convertedExtension(name) != null) continue;
            ignored.add(name);
        }
        if (ignored.count > 0) self.model.notes.add("uses {s}, which the engine does not read: the model draws without {s}", .{ ignored.text(), if (ignored.count == 1) "it" else "them" });
    }

    /// Split a `.glb` into its JSON text and BIN chunk; pass a `.gltf` through.
    fn splitContainer(self: *Loader, bytes: []const u8) Error![]const u8 {
        if (bytes.len < 4 or std.mem.readInt(u32, bytes[0..4], .little) != glb_magic) {
            return bytes;
        }
        if (bytes.len < 20) return self.fail(error.InvalidGlb, "GLB header truncated", .{});
        const version = std.mem.readInt(u32, bytes[4..8], .little);
        if (version != glb_version) return self.fail(error.InvalidGlb, "GLB version {d} (expected 2)", .{version});
        const total = std.mem.readInt(u32, bytes[8..12], .little);
        if (total > bytes.len) return self.fail(error.InvalidGlb, "GLB declares {d} bytes but the file has {d}", .{ total, bytes.len });
        var json_text: ?[]const u8 = null;
        var at: usize = 12;
        // Every bound is asked as "does it fit in what is left", never as
        // `at + length`: on wasm32 that sum wraps for a length near 4 GiB, the
        // check passed, and the padding step wrapped `at` back into the header
        // (`gltf_wasm32_tests.zig`).
        while (bounds.fits(usize, at, 8, total)) {
            const length = std.mem.readInt(u32, bytes[at..][0..4], .little);
            const kind = std.mem.readInt(u32, bytes[at + 4 ..][0..4], .little);
            at += 8;
            if (!bounds.fits(usize, at, length, total)) return self.fail(error.InvalidGlb, "GLB chunk runs past the file", .{});
            const data = bytes[at..][0..length];
            if (kind == json_chunk) {
                if (json_text != null) return self.fail(error.InvalidGlb, "GLB has two JSON chunks", .{});
                json_text = data;
            } else if (kind == bin_chunk) {
                if (json_text == null) return self.fail(error.InvalidGlb, "GLB BIN chunk before the JSON chunk", .{});
                if (self.bin == null) self.bin = data;
            }
            // The chunk ends inside the file (checked above); its padding may
            // not, which ends the loop rather than wrapping.
            at += length;
            at +|= (4 - length % 4) % 4;
        }
        return json_text orelse self.fail(error.InvalidGlb, "GLB has no JSON chunk", .{});
    }

    fn loadBuffers(self: *Loader) Error!void {
        const list = getArray(self.root.get("buffers")) orelse &.{};
        self.buffers = try self.arena.alloc([]const u8, list.len);
        for (list, 0..) |item, index| {
            const object = getObject(item) orelse return self.fail(error.InvalidDocument, "buffers[{d}] is not an object", .{index});
            const declared_raw = getInt(object.get("byteLength")) orelse 0;
            const declared = sizeValue(declared_raw) orelse return self.fail(error.InvalidDocument, "buffers[{d}]: byteLength {d} out of range", .{ index, declared_raw });
            var data: []const u8 = undefined;
            if (getString(object.get("uri"))) |uri| {
                data = try self.loadUri(uri, "buffers", index);
            } else if (index == 0 and self.bin != null) {
                // The caller may free the file bytes after `parse`; the model
                // (its embedded images point into this chunk) must own a copy.
                data = try self.arena.dupe(u8, self.bin.?);
            } else {
                return self.fail(error.MissingResource, "buffers[{d}] has no uri and no GLB BIN chunk", .{index});
            }
            if (data.len < declared) return self.fail(error.InvalidDocument, "buffers[{d}] holds {d} bytes but declares {d}", .{ index, data.len, declared });
            self.buffers[index] = data;
        }
    }

    /// Bytes of a data URI (base64) or an external file through the resolver.
    fn loadUri(self: *Loader, uri: []const u8, comptime what: []const u8, index: usize) Error![]const u8 {
        if (std.mem.startsWith(u8, uri, "data:")) {
            const comma = std.mem.indexOfScalar(u8, uri, ',') orelse return self.fail(error.InvalidDocument, what ++ "[{d}]: malformed data URI", .{index});
            const header = uri[5..comma];
            if (!std.mem.endsWith(u8, header, ";base64")) return self.fail(error.Unsupported, what ++ "[{d}]: only base64 data URIs are supported", .{index});
            return decodeBase64(self.arena, uri[comma + 1 ..]) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return self.fail(error.InvalidDocument, what ++ "[{d}]: bad base64 ({s})", .{ index, @errorName(err) }),
            };
        }
        // Before any resolver: a model reads files inside its own folder and
        // nothing else, whoever resolves them (`externalPath`).
        const relative = switch (try externalPath(self.arena, uri)) {
            .path => |path| path,
            .refused => |why| return self.fail(error.RefusedUri, what ++ "[{d}]: uri \"{s}\" {s}", .{ index, uri, why }),
        };
        const resolver = self.resolver orelse return self.fail(error.MissingResource, what ++ "[{d}]: external file {s} cannot be loaded from memory", .{ index, uri });
        if (self.loaded.get(relative)) |bytes| return bytes;
        try self.dependencies.append(self.arena, relative);
        const bytes = resolver.load(self.arena, relative) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.fail(error.MissingResource, what ++ "[{d}]: cannot load {s} ({s})", .{ index, uri, @errorName(err) }),
        };
        try self.loaded.put(self.arena, relative, bytes);
        return bytes;
    }

    /// A `bufferViews` entry by its file-supplied index (negative, past `u32`
    /// or past the array is a rejected document, never a wrapped `@intCast`).
    fn bufferView(self: *Loader, raw_index: i64) Error!BufferViewSlice {
        const views = getArray(self.root.get("bufferViews")) orelse return self.fail(error.InvalidDocument, "no bufferViews", .{});
        const index = arrayIndex(raw_index, views.len) orelse return self.fail(error.InvalidDocument, "bufferView {d} out of range ({d} bufferViews)", .{ raw_index, views.len });
        const view = getObject(views[index]) orelse return self.fail(error.InvalidDocument, "bufferViews[{d}] is not an object", .{index});
        const buffer_raw = getInt(view.get("buffer")) orelse return self.fail(error.InvalidDocument, "bufferViews[{d}] has no buffer", .{index});
        const buffer_index = arrayIndex(buffer_raw, self.buffers.len) orelse return self.fail(error.InvalidDocument, "bufferViews[{d}] names buffer {d}, which does not exist", .{ index, buffer_raw });
        const buffer = self.buffers[buffer_index];
        const offset = sizeValue(getInt(view.get("byteOffset")) orelse 0) orelse return self.fail(error.InvalidDocument, "bufferViews[{d}]: byteOffset out of range", .{index});
        const length_raw = getInt(view.get("byteLength")) orelse return self.fail(error.InvalidDocument, "bufferViews[{d}] has no byteLength", .{index});
        const length = sizeValue(length_raw) orelse return self.fail(error.InvalidDocument, "bufferViews[{d}]: byteLength {d} out of range", .{ index, length_raw });
        // Checked: both numbers come from the file, so `offset + length` can
        // wrap a `usize` on a hostile document.
        const end = std.math.add(usize, offset, length) catch return self.fail(error.InvalidDocument, "bufferViews[{d}] runs past buffer {d}", .{ index, buffer_index });
        if (end > buffer.len) return self.fail(error.InvalidDocument, "bufferViews[{d}] runs past buffer {d}", .{ index, buffer_index });
        const stride: ?usize = if (getInt(view.get("byteStride"))) |value| (sizeValue(value) orelse return self.fail(error.InvalidDocument, "bufferViews[{d}]: byteStride out of range", .{index})) else null;
        return .{ .data = buffer[offset..][0..length], .stride = stride };
    }

    /// An `accessors` entry by its file-supplied index, fully bounds-checked:
    /// every later read (`readFloat`, `readUint`, `matFromAccessor`) is in
    /// range because `offset + (count - 1) * stride + element_size` was
    /// verified here with checked arithmetic, and a `sparse` block was
    /// checked whole (`sparse`).
    fn accessor(self: *Loader, raw_index: i64) Error!Accessor {
        const list = getArray(self.root.get("accessors")) orelse return self.fail(error.InvalidDocument, "no accessors", .{});
        const index = arrayIndex(raw_index, list.len) orelse return self.fail(error.InvalidDocument, "accessor {d} out of range ({d} accessors)", .{ raw_index, list.len });
        const object = getObject(list[index]) orelse return self.fail(error.InvalidDocument, "accessors[{d}] is not an object", .{index});
        const component_raw = getInt(object.get("componentType")) orelse return self.fail(error.InvalidDocument, "accessors[{d}] has no componentType", .{index});
        const component: ComponentType = switch (component_raw) {
            5120 => .byte,
            5121 => .unsigned_byte,
            5122 => .short,
            5123 => .unsigned_short,
            5125 => .unsigned_int,
            5126 => .float,
            else => return self.fail(error.InvalidDocument, "accessors[{d}]: unknown componentType {d}", .{ index, component_raw }),
        };
        const type_name = getString(object.get("type")) orelse return self.fail(error.InvalidDocument, "accessors[{d}] has no type", .{index});
        const components: usize = if (std.mem.eql(u8, type_name, "SCALAR")) 1 else if (std.mem.eql(u8, type_name, "VEC2")) 2 else if (std.mem.eql(u8, type_name, "VEC3")) 3 else if (std.mem.eql(u8, type_name, "VEC4")) 4 else if (std.mem.eql(u8, type_name, "MAT4")) 16 else return self.fail(error.Unsupported, "accessors[{d}]: type {s}", .{ index, type_name });
        const count_raw = getInt(object.get("count")) orelse return self.fail(error.InvalidDocument, "accessors[{d}] has no count", .{index});
        const count = sizeValue(count_raw) orelse return self.fail(error.InvalidDocument, "accessors[{d}]: count {d} out of range", .{ index, count_raw });
        // At most 4 bytes x 16 components: this product cannot overflow.
        const element_size = component.size() * components;
        var resolved: Accessor = .{
            .data = &zero_element,
            .stride = 0,
            .count = count,
            .component = component,
            .components = components,
            .normalized = getBool(object.get("normalized")) orelse false,
        };
        if (getInt(object.get("bufferView"))) |view_index| {
            const view = try self.bufferView(view_index);
            const offset_raw = getInt(object.get("byteOffset")) orelse 0;
            const offset = sizeValue(offset_raw) orelse return self.fail(error.InvalidDocument, "accessors[{d}]: byteOffset {d} out of range", .{ index, offset_raw });
            const stride = view.stride orelse element_size;
            if (stride < element_size) return self.fail(error.InvalidDocument, "accessors[{d}]: byteStride {d} smaller than the element", .{ index, stride });
            // `offset + (count - 1) * stride + element_size` on file-supplied
            // numbers: computed with checked arithmetic, because a `count` of
            // 2^62 wraps a `usize` into a span that looks small enough to pass.
            const span = accessorSpan(offset, count, stride, element_size) orelse
                return self.fail(error.InvalidDocument, "accessors[{d}]: count {d} at byteOffset {d} is impossibly large", .{ index, count, offset });
            if (span > view.data.len) {
                return self.fail(error.InvalidDocument, "accessors[{d}] runs past its bufferView ({d} bytes needed, {d} available)", .{ index, span, view.data.len });
            }
            resolved.data = view.data[offset..];
            resolved.stride = stride;
        } else {
            // No buffer view: every element is zero (glTF allows it, with or
            // without `sparse`), read from `zero_element` and never
            // allocated. Still no more than a file could hold: what reads it
            // allocates per element.
            const zeros_len = std.math.mul(usize, element_size, count) catch return self.fail(error.InvalidDocument, "accessors[{d}]: count {d} is impossibly large", .{ index, count });
            if (zeros_len > max_file_bytes) return self.fail(error.InvalidDocument, "accessors[{d}]: count {d} needs {d} bytes, more than a whole file may hold", .{ index, count, zeros_len });
        }
        if (object.get("sparse")) |value| resolved.sparse = try self.sparse(index, value, count, element_size);
        return resolved;
    }

    /// An accessor's `sparse` block (glTF 2.0 § 3.6.2.3), checked whole
    /// before any element is read: `count` no more than the accessor's own,
    /// both arrays inside their buffer views, and every index below the
    /// accessor's count and above the one before it — the spec's order,
    /// which `Sparse.find`'s binary search relies on. A stranger's index is
    /// refused by name, never written through.
    fn sparse(self: *Loader, index: usize, value: Value, accessor_count: usize, element_size: usize) Error!Sparse {
        const object = getObject(value) orelse return self.fail(error.InvalidDocument, "accessors[{d}].sparse is not an object", .{index});
        const count_raw = getInt(object.get("count")) orelse return self.fail(error.InvalidDocument, "accessors[{d}].sparse has no count", .{index});
        const count = sizeValue(count_raw) orelse return self.fail(error.InvalidDocument, "accessors[{d}].sparse: count {d} out of range", .{ index, count_raw });
        if (count > accessor_count) return self.fail(error.InvalidDocument, "accessors[{d}].sparse: count {d} is more than the accessor's {d} elements", .{ index, count, accessor_count });
        const indices_object = getObject(object.get("indices")) orelse return self.fail(error.InvalidDocument, "accessors[{d}].sparse has no indices", .{index});
        const values_object = getObject(object.get("values")) orelse return self.fail(error.InvalidDocument, "accessors[{d}].sparse has no values", .{index});
        const component_raw = getInt(indices_object.get("componentType")) orelse return self.fail(error.InvalidDocument, "accessors[{d}].sparse.indices has no componentType", .{index});
        const index_component: ComponentType = switch (component_raw) {
            5121 => .unsigned_byte,
            5123 => .unsigned_short,
            5125 => .unsigned_int,
            else => return self.fail(error.InvalidDocument, "accessors[{d}].sparse.indices: componentType {d} is not UNSIGNED_BYTE, UNSIGNED_SHORT or UNSIGNED_INT", .{ index, component_raw }),
        };
        const indices_len = std.math.mul(usize, count, index_component.size()) catch return self.fail(error.InvalidDocument, "accessors[{d}].sparse: count {d} is impossibly large", .{ index, count });
        const values_len = std.math.mul(usize, count, element_size) catch return self.fail(error.InvalidDocument, "accessors[{d}].sparse: count {d} is impossibly large", .{ index, count });
        const result: Sparse = .{
            .count = count,
            .indices = try self.sparseArray(index, "indices", indices_object, indices_len),
            .index_component = index_component,
            .values = try self.sparseArray(index, "values", values_object, values_len),
        };
        for (0..count) |slot| {
            const element = result.index(slot);
            if (element >= accessor_count) return self.fail(error.InvalidDocument, "accessors[{d}].sparse.indices[{d}] is {d}, past the accessor's {d} elements", .{ index, slot, element, accessor_count });
            if (slot > 0) {
                const before = result.index(slot - 1);
                if (element <= before) return self.fail(error.InvalidDocument, "accessors[{d}].sparse.indices[{d}] is {d}, not above the index before it ({d})", .{ index, slot, element, before });
            }
        }
        return result;
    }

    /// The `length` bytes of a sparse block's `indices` or `values`: tightly
    /// packed in their buffer view from its `byteOffset` (glTF gives these
    /// views no stride).
    fn sparseArray(self: *Loader, index: usize, comptime what: []const u8, object: std.json.ObjectMap, length: usize) Error![]const u8 {
        const view_index = getInt(object.get("bufferView")) orelse return self.fail(error.InvalidDocument, "accessors[{d}].sparse." ++ what ++ " has no bufferView", .{index});
        const view = try self.bufferView(view_index);
        const offset_raw = getInt(object.get("byteOffset")) orelse 0;
        const offset = sizeValue(offset_raw) orelse return self.fail(error.InvalidDocument, "accessors[{d}].sparse." ++ what ++ ": byteOffset {d} out of range", .{ index, offset_raw });
        if (!bounds.fits(usize, offset, length, view.data.len)) {
            return self.fail(error.InvalidDocument, "accessors[{d}].sparse." ++ what ++ " runs past its bufferView ({d} bytes at byteOffset {d}, {d} available)", .{ index, length, offset, view.data.len });
        }
        return view.data[offset..][0..length];
    }

    fn loadImages(self: *Loader) Error!void {
        const list = getArray(self.root.get("images")) orelse &.{};
        self.model.images = try self.arena.alloc(Image, list.len);
        for (list, 0..) |item, index| {
            const object = getObject(item) orelse return self.fail(error.InvalidDocument, "images[{d}] is not an object", .{index});
            var image = Image{
                .name = getString(object.get("name")) orelse "",
                .mime_type = getString(object.get("mimeType")) orelse "",
            };
            var bytes: ?[]const u8 = null;
            if (getString(object.get("uri"))) |uri| {
                if (!std.mem.startsWith(u8, uri, "data:")) image.uri = uri;
                bytes = try self.loadUri(uri, "images", index);
            } else if (getInt(object.get("bufferView"))) |view_index| {
                bytes = (try self.bufferView(view_index)).data;
            } else {
                return self.fail(error.InvalidDocument, "images[{d}] has neither uri nor bufferView", .{index});
            }
            if (bytes) |data| {
                // The bytes say what it is; exporters get `mimeType` wrong.
                if (picture.formatOf(data)) |format| {
                    image.bytes = data;
                    image.mime_type = switch (format) {
                        .png => "image/png",
                        .jpeg => "image/jpeg",
                    };
                }
            }
            self.model.images[index] = image;
        }
    }

    fn loadMaterials(self: *Loader) Error!void {
        const list = getArray(self.root.get("materials")) orelse &.{};
        self.model.materials = try self.arena.alloc(Material, list.len);
        self.map_layouts = try self.arena.alloc(gltf_material.Layouts, list.len);
        @memset(self.map_layouts, .initFill(null));
        for (list, 0..) |item, index| {
            const object = getObject(item) orelse return self.fail(error.InvalidDocument, "materials[{d}] is not an object", .{index});
            var material = Material{ .name = getString(object.get("name")) orelse "" };
            if (getObject(object.get("pbrMetallicRoughness"))) |pbr| {
                if (getArray(pbr.get("baseColorFactor"))) |factor| {
                    for (factor, 0..) |component, lane| {
                        if (lane >= 4) break;
                        material.base_color[lane] = @floatCast(getNumber(component) orelse 1.0);
                    }
                }
                if (getNumber(pbr.get("metallicFactor"))) |value| material.metallic = @floatCast(value);
                if (getNumber(pbr.get("roughnessFactor"))) |value| material.roughness = @floatCast(value);
                material.base_color_image = try self.loadMap(index, .base_color, pbr.get("baseColorTexture"));
                material.images.set(.metallic_roughness, try self.loadMap(index, .metallic_roughness, pbr.get("metallicRoughnessTexture")));
            }
            material.images.set(.normal, try self.loadMap(index, .normal, object.get("normalTexture")));
            material.images.set(.emissive, try self.loadMap(index, .emissive, object.get("emissiveTexture")));
            material.images.set(.occlusion, try self.loadMap(index, .occlusion, object.get("occlusionTexture")));
            if (getObject(object.get("normalTexture"))) |info| material.normal_scale = numberOf(info, "scale", 1, -8, 8);
            if (getObject(object.get("occlusionTexture"))) |info| material.occlusion_strength = numberOf(info, "strength", 1, 0, 1);
            material.emissive = emissiveOf(object);
            material.alpha_cutoff = alphaCutoffOf(object);
            material.double_sided = getBool(object.get("doubleSided")) orelse false;
            material.unlit = extensionOf(object, "KHR_materials_unlit") != null;
            if (!material.unlit) {
                material.layers = .read(object);
                const worn = material.layers.worn();
                for (surface_layers.Layer.named_maps) |named| {
                    if (!worn.contains(surface_layers.Layer.of(named.map).?)) continue;
                    const extension = extensionOf(object, named.extension) orelse continue;
                    material.images.set(named.map, try self.loadMap(index, named.map, extension.get(named.property)));
                }
            }
            self.model.materials[index] = material;
        }
    }

    /// The names of the looks the file offers (`KHR_materials_variants`).
    fn loadVariants(self: *Loader) Error!void {
        const extension = extensionOf(self.root, "KHR_materials_variants") orelse return;
        const list = getArray(extension.get("variants")) orelse return;
        const names = try self.arena.alloc([]const u8, @min(list.len, gltf_material.max_variants));
        for (names, list[0..names.len]) |*name, item| {
            const object = getObject(item);
            name.* = if (object) |variant| getString(variant.get("name")) orelse "" else "";
        }
        self.model.variants = names;
        if (list.len > names.len) self.model.notes.add("{d} of its {d} material variants are left out (at most {d})", .{ list.len - names.len, list.len, gltf_material.max_variants });
    }

    /// The material each variant gives a primitive, in their order; empty when
    /// the primitive names none.
    fn variantMaterials(self: *Loader, primitive: std.json.ObjectMap, mesh_index: usize, primitive_index: usize) Error![]?u32 {
        if (self.model.variants.len == 0) return &.{};
        const extension = extensionOf(primitive, "KHR_materials_variants") orelse return &.{};
        const mappings = getArray(extension.get("mappings")) orelse return &.{};
        const out = try self.arena.alloc(?u32, self.model.variants.len);
        @memset(out, null);
        for (mappings) |item| {
            const mapping = getObject(item) orelse continue;
            const material = getInt(mapping.get("material")) orelse continue;
            if (material < 0 or @as(usize, @intCast(material)) >= self.model.materials.len) return self.fail(error.InvalidDocument, "meshes[{d}].primitives[{d}] names material {d} for a variant, which does not exist", .{ mesh_index, primitive_index, material });
            for (getArray(mapping.get("variants")) orelse &.{}) |value| {
                const variant = getInt(value) orelse continue;
                if (variant < 0 or @as(usize, @intCast(variant)) >= out.len) continue;
                out[@intCast(variant)] = @intCast(material);
            }
        }
        return out;
    }

    /// The image behind a `textureInfo`, its layout noted for `loadMeshes`.
    /// Null when the material names none, or one the loader cannot show.
    fn loadMap(self: *Loader, material: usize, map: Map, value: ?Value) Error!?u32 {
        const info = getObject(value) orelse return null;
        const texture = getInt(info.get("index")) orelse return null;
        if (map == .base_color) {
            // The mesh's UVs are this map's even when its picture is missing.
            self.map_layouts[material].set(map, .of(info));
            return self.imageOfTexture(texture);
        }
        if (!self.namesPicture(texture)) {
            self.model.notes.add("its {s} map names a picture the file does not hold: it is drawn without it", .{map.label()});
            return null;
        }
        const image = try self.imageOfTexture(texture) orelse return null;
        self.map_layouts[material].set(map, .of(info));
        return image;
    }

    /// Whether texture `raw_index` is in the file, and the image it names. A
    /// base colour that is not fails the file; a model is worth drawing
    /// without any other map.
    fn namesPicture(self: *Loader, raw_index: i64) bool {
        const textures = getArray(self.root.get("textures")) orelse return false;
        const index = arrayIndex(raw_index, textures.len) orelse return false;
        const texture = getObject(textures[index]) orelse return false;
        const source = getInt(texture.get("source")) orelse return true;
        return arrayIndex(source, self.model.images.len) != null;
    }

    fn imageOfTexture(self: *Loader, raw_index: i64) Error!?u32 {
        const textures = getArray(self.root.get("textures")) orelse return self.fail(error.InvalidDocument, "material references texture {d} but the file has no textures", .{raw_index});
        const index = arrayIndex(raw_index, textures.len) orelse return self.fail(error.InvalidDocument, "texture {d} out of range ({d} textures)", .{ raw_index, textures.len });
        const texture = getObject(textures[index]) orelse return self.fail(error.InvalidDocument, "textures[{d}] is not an object", .{index});
        const source = getInt(texture.get("source")) orelse {
            for (converted_extensions) |known| {
                if (extensionOf(texture, known.name) == null) continue;
                self.model.notes.add("it holds {s} ({s}) with no plain copy, so what wears them is untextured: `zigame asset <dir> add` converts the file", .{ known.what, known.name });
            }
            return null;
        };
        if (source < 0 or @as(usize, @intCast(source)) >= self.model.images.len) return self.fail(error.InvalidDocument, "textures[{d}] names image {d}, which does not exist", .{ index, source });
        const image = &self.model.images[@intCast(source)];
        if (image.bytes == null) self.model.notes.add("a texture is {s}, not a PNG or JPEG: what wears it is untextured", .{if (image.mime_type.len > 0) plainName(image.mime_type) else "in another format"});
        return @intCast(source);
    }

    fn loadMeshes(self: *Loader) Error!void {
        const list = getArray(self.root.get("meshes")) orelse &.{};
        self.meshes = try self.arena.alloc(MeshEntry, list.len);
        for (list, 0..) |item, mesh_index| {
            const object = getObject(item) orelse return self.fail(error.InvalidDocument, "meshes[{d}] is not an object", .{mesh_index});
            const name = getString(object.get("name")) orelse "";
            const primitives_json = getArray(object.get("primitives")) orelse &.{};
            var primitives: std.ArrayList(MeshPrimitive) = .empty;
            for (primitives_json, 0..) |primitive_value, primitive_index| {
                const primitive = getObject(primitive_value) orelse return self.fail(error.InvalidDocument, "meshes[{d}].primitives[{d}] is not an object", .{ mesh_index, primitive_index });
                const mode = getInt(primitive.get("mode")) orelse 4;
                if (mode != 4) {
                    log.warn("meshes[{d}] \"{s}\" primitive {d}: mode {d} skipped (only TRIANGLES is drawn)", .{ mesh_index, name, primitive_index, mode });
                    continue;
                }
                const material: ?u32 = if (getInt(primitive.get("material"))) |value| blk: {
                    if (value < 0 or @as(usize, @intCast(value)) >= self.model.materials.len) return self.fail(error.InvalidDocument, "meshes[{d}].primitives[{d}] names material {d}, which does not exist", .{ mesh_index, primitive_index, value });
                    break :blk @intCast(value);
                } else null;
                const others = try self.variantMaterials(primitive, mesh_index, primitive_index);
                var worn: std.ArrayList(gltf_material.Layouts) = try .initCapacity(self.arena, 1 + others.len);
                if (material) |index| worn.appendAssumeCapacity(self.map_layouts[index]);
                for (others) |other| if (other) |index| worn.appendAssumeCapacity(self.map_layouts[index]);
                const plan = gltf_material.Plan.of(worn.items);
                var built = try self.buildMesh(primitive, mesh_index, primitive_index, &plan);
                const own = self.wearOf(&plan, material, built.uvs1 != null);
                const variants = try self.arena.alloc(?Wear, others.len);
                for (variants, others) |*wear, other| wear.* = if (other != null) self.wearOf(&plan, other, built.uvs1 != null) else null;
                if (built.morph) |*morph| {
                    // `mesh.weights`: the weights a mesh wears when nothing
                    // animates or sets them.
                    if (getArray(object.get("weights"))) |weights| {
                        const defaults = try self.arena.alloc(f32, morph.targets.len);
                        for (defaults, 0..) |*weight, target| weight.* = if (target < weights.len) @floatCast(getNumber(weights[target]) orelse 0) else 0;
                        if (!std.mem.allEqual(f32, defaults, 0)) morph.default_weights = defaults;
                    }
                    // `extras.targetNames`: what `Morph.named` addresses a
                    // target by. A name that is not a string is "" (never
                    // matched), so the rest keep their indices.
                    if (getObject(object.get("extras"))) |extras| {
                        if (getArray(extras.get("targetNames"))) |names| {
                            const kept = try self.arena.alloc([]const u8, @min(names.len, morph.targets.len));
                            for (kept, names[0..kept.len]) |*out, value| out.* = try self.arena.dupe(u8, getString(value) orelse "");
                            morph.target_names = kept;
                        }
                    }
                }
                try primitives.append(self.arena, .{ .mesh = built.mesh, .material = material, .skin_vertices = built.skin_vertices, .morph = built.morph, .colors = built.colors, .uvs1 = built.uvs1, .second_uv = own.second_uv, .variants = variants });
            }
            self.meshes[mesh_index] = .{ .name = name, .primitives = try primitives.toOwnedSlice(self.arena) };
        }
    }

    /// `buildMesh`'s result: the geometry plus, when the primitive is skinned,
    /// one `SkinVertex` per entry of `mesh.vertices` (same length and order,
    /// including the flat-normal unweld).
    const BuiltMesh = struct { mesh: Mesh, skin_vertices: ?[]const SkinVertex, morph: ?Morph = null, colors: ?[]const [4]u8 = null, uvs1: ?[]const [2]f32 = null };

    /// How a mesh laid out by `plan` wears `material`.
    fn wearOf(self: *Loader, plan: *const gltf_material.Plan, material: ?u32, two_layouts: bool) Wear {
        const index = material orelse return .{};
        const fit = plan.fit(&self.map_layouts[index]);
        self.noteMisplaced(fit.misplaced);
        return .{ .material = index, .second_uv = if (two_layouts) fit.second else .empty };
    }

    /// A mesh carries two layouts: say which maps wanted a third.
    fn noteMisplaced(self: *Loader, maps: MapSet) void {
        if (maps.count() == 0) return;
        var names: NameList = .{};
        var each = maps.iterator();
        while (each.next()) |map| names.add(map.label());
        const one = names.count == 1;
        self.model.notes.add("its {s} map{s} laid out in a third way; the engine keeps two UV layouts for a mesh, so {s} may sit wrong", .{ names.text(), if (one) " is" else "s are", if (one) "it" else "they" });
    }

    /// `TEXCOORD_<set>`, or the first set when the mesh has no such one.
    fn uvSet(self: *Loader, attributes: std.json.ObjectMap, set: u8, vertex_count: usize, mesh_index: usize, primitive_index: usize) Error!?Accessor {
        var buffer: [16]u8 = undefined;
        const name = std.fmt.bufPrint(&buffer, "TEXCOORD_{d}", .{set}) catch unreachable;
        const value = getInt(attributes.get(name)) orelse {
            return if (set == 0) null else self.uvSet(attributes, 0, vertex_count, mesh_index, primitive_index);
        };
        const acc = try self.accessor(value);
        if (acc.components != 2 or acc.count != vertex_count) return self.fail(error.InvalidDocument, "meshes[{d}].primitives[{d}]: {s} must be VEC2 with one entry per vertex", .{ mesh_index, primitive_index, name });
        return acc;
    }

    fn readUv(uvs: *const ?Accessor, layout: *const gltf_material.Layout, element: usize) [2]f32 {
        const acc = if (uvs.*) |*acc| acc else return .{ 0, 0 };
        return layout.transform.apply(.{ acc.readFloat(element, 0), acc.readFloat(element, 1) });
    }

    /// One `COLOR_0` element as RGBA bytes: a VEC3 is opaque; floats are
    /// clamped to 0..1, normalized bytes and shorts decode through the
    /// accessor (glTF allows FLOAT, or normalized UNSIGNED_BYTE/SHORT).
    fn readColor(colors: *const Accessor, element: usize) [4]u8 {
        var out: [4]u8 = .{ 255, 255, 255, 255 };
        for (0..colors.components) |lane| {
            const value = colors.readFloat(element, lane);
            const clamped = if (std.math.isFinite(value)) std.math.clamp(value, 0.0, 1.0) else 0.0;
            out[lane] = @intFromFloat(@round(clamped * 255.0));
        }
        return out;
    }

    /// `plan` is how the primitive's material lays its maps out, each
    /// `KHR_texture_transform` applied here so that every reader of the mesh sees the UVs the file
    /// draws with. A file compressed by quantization depends on it.
    fn buildMesh(self: *Loader, primitive: std.json.ObjectMap, mesh_index: usize, primitive_index: usize, plan: *const gltf_material.Plan) Error!BuiltMesh {
        const attributes = getObject(primitive.get("attributes")) orelse return self.fail(error.InvalidDocument, "meshes[{d}].primitives[{d}] has no attributes", .{ mesh_index, primitive_index });
        const position_index = getInt(attributes.get("POSITION")) orelse return self.fail(error.InvalidDocument, "meshes[{d}].primitives[{d}] has no POSITION", .{ mesh_index, primitive_index });
        const positions = try self.accessor(position_index);
        if (positions.components != 3) return self.fail(error.InvalidDocument, "meshes[{d}].primitives[{d}]: POSITION must be VEC3", .{ mesh_index, primitive_index });
        const vertex_count = positions.count;

        const normals: ?Accessor = if (getInt(attributes.get("NORMAL"))) |value| try self.accessor(value) else null;
        if (normals) |acc| {
            if (acc.components != 3 or acc.count != vertex_count) return self.fail(error.InvalidDocument, "meshes[{d}].primitives[{d}]: NORMAL must be VEC3 with one entry per vertex", .{ mesh_index, primitive_index });
        }
        const uvs = try self.uvSet(attributes, plan.first.set, vertex_count, mesh_index, primitive_index);
        // A file with no UVs at all has no second layout either.
        const second: ?*const gltf_material.Layout = if (uvs == null or plan.second == null) null else &plan.second.?;
        const second_uvs = if (second) |layout| try self.uvSet(attributes, layout.set, vertex_count, mesh_index, primitive_index) else null;

        // Skinning influences: glTF's first (and, per the doc comment on
        // `SkinVertex`, only) JOINTS_0/WEIGHTS_0 set. Both or neither.
        const joints_acc: ?Accessor = if (getInt(attributes.get("JOINTS_0"))) |value| try self.accessor(value) else null;
        const weights_acc: ?Accessor = if (getInt(attributes.get("WEIGHTS_0"))) |value| try self.accessor(value) else null;
        if ((joints_acc == null) != (weights_acc == null)) {
            return self.fail(error.InvalidDocument, "meshes[{d}].primitives[{d}]: JOINTS_0 and WEIGHTS_0 must both be present or both absent", .{ mesh_index, primitive_index });
        }
        if (joints_acc) |acc| {
            if (acc.components != 4) return self.fail(error.InvalidDocument, "meshes[{d}].primitives[{d}]: JOINTS_0 must be VEC4", .{ mesh_index, primitive_index });
            // glTF: JOINTS_0 is UNSIGNED_BYTE or UNSIGNED_SHORT. Anything else
            // would be read as 0 (float) or cut into a `u16` (a 32-bit index).
            if (acc.component != .unsigned_byte and acc.component != .unsigned_short) {
                return self.fail(error.InvalidDocument, "meshes[{d}].primitives[{d}]: JOINTS_0 must be unsigned bytes or shorts", .{ mesh_index, primitive_index });
            }
            if (acc.count != vertex_count) return self.fail(error.InvalidDocument, "meshes[{d}].primitives[{d}]: JOINTS_0 must have one entry per vertex", .{ mesh_index, primitive_index });
        }
        if (weights_acc) |acc| {
            if (acc.components != 4) return self.fail(error.InvalidDocument, "meshes[{d}].primitives[{d}]: WEIGHTS_0 must be VEC4", .{ mesh_index, primitive_index });
            if (acc.count != vertex_count) return self.fail(error.InvalidDocument, "meshes[{d}].primitives[{d}]: WEIGHTS_0 must have one entry per vertex", .{ mesh_index, primitive_index });
        }
        if (attributes.get("JOINTS_1") != null) {
            log.warn("meshes[{d}].primitives[{d}]: JOINTS_1/WEIGHTS_1 present but only the first influence set (JOINTS_0/WEIGHTS_0) is used", .{ mesh_index, primitive_index });
        }
        // Vertex colours (docs/RENDERING.md → "Outlines"): glTF's COLOR_0 is a
        // VEC3 or VEC4 of FLOAT, or of normalized UNSIGNED_BYTE/SHORT.
        const colors_acc: ?Accessor = if (getInt(attributes.get("COLOR_0"))) |value| try self.accessor(value) else null;
        if (colors_acc) |acc| {
            if ((acc.components != 3 and acc.components != 4) or acc.count != vertex_count) {
                return self.fail(error.InvalidDocument, "meshes[{d}].primitives[{d}]: COLOR_0 must be VEC3 or VEC4 with one entry per vertex", .{ mesh_index, primitive_index });
            }
            if (acc.component != .float and !((acc.component == .unsigned_byte or acc.component == .unsigned_short) and acc.normalized)) {
                return self.fail(error.InvalidDocument, "meshes[{d}].primitives[{d}]: COLOR_0 must be FLOAT or normalized UNSIGNED_BYTE/UNSIGNED_SHORT", .{ mesh_index, primitive_index });
            }
        }

        // Indices: from the file or sequential.
        var indices: []u32 = undefined;
        if (getInt(primitive.get("indices"))) |value| {
            const acc = try self.accessor(value);
            if (acc.components != 1 or (acc.component != .unsigned_byte and acc.component != .unsigned_short and acc.component != .unsigned_int)) {
                return self.fail(error.InvalidDocument, "meshes[{d}].primitives[{d}]: indices must be unsigned SCALAR", .{ mesh_index, primitive_index });
            }
            indices = try self.arena.alloc(u32, acc.count);
            for (indices, 0..) |*slot, element| {
                const index = acc.readIndex(element);
                if (index >= vertex_count) return self.fail(error.InvalidDocument, "meshes[{d}].primitives[{d}]: index {d} out of range ({d} vertices)", .{ mesh_index, primitive_index, index, vertex_count });
                slot.* = index;
            }
        } else {
            indices = try self.arena.alloc(u32, vertex_count);
            for (indices, 0..) |*slot, element| slot.* = @intCast(element);
        }
        if (indices.len % 3 != 0) {
            log.warn("meshes[{d}].primitives[{d}]: {d} indices is not a whole number of triangles; the tail is dropped", .{ mesh_index, primitive_index, indices.len });
            indices = indices[0 .. indices.len / 3 * 3];
        }

        const targets = try self.morphTargets(primitive, mesh_index, primitive_index, vertex_count);

        if (normals) |normal_acc| {
            const vertices = try self.arena.alloc(Vertex, vertex_count);
            for (vertices, 0..) |*vertex, element| {
                const uv = readUv(&uvs, &plan.first, element);
                vertex.* = .{
                    .px = positions.readFloat(element, 0),
                    .py = positions.readFloat(element, 1),
                    .pz = positions.readFloat(element, 2),
                    .nx = normal_acc.readFloat(element, 0),
                    .ny = normal_acc.readFloat(element, 1),
                    .nz = normal_acc.readFloat(element, 2),
                    .u = uv[0],
                    .v = uv[1],
                };
            }
            var skin_vertices: ?[]const SkinVertex = null;
            if (joints_acc != null and weights_acc != null) {
                const sv = try self.arena.alloc(SkinVertex, vertex_count);
                for (sv, 0..) |*out, element| out.* = buildSkinVertex(joints_acc.?, weights_acc.?, element, self.keep_weights);
                skin_vertices = sv;
            }
            var colors: ?[]const [4]u8 = null;
            if (colors_acc) |acc| {
                const painted = try self.arena.alloc([4]u8, vertex_count);
                for (painted, 0..) |*out, element| out.* = readColor(&acc, element);
                colors = painted;
            }
            var uvs1: ?[]const [2]f32 = null;
            if (second) |layout| {
                const laid = try self.arena.alloc([2]f32, vertex_count);
                for (laid, 0..) |*out, element| out.* = readUv(&second_uvs, layout, element);
                uvs1 = laid;
            }
            var morph: ?Morph = null;
            if (targets.len > 0) {
                morph = .{ .targets = try self.packTargets(targets, vertex_count, null) };
            }
            return .{ .mesh = .{ .vertices = vertices, .indices = indices, .allocator = self.arena }, .skin_vertices = skin_vertices, .morph = morph, .colors = colors, .uvs1 = uvs1 };
        }

        // No normals: unweld into flat-shaded triangles.
        const vertices = try self.arena.alloc(Vertex, indices.len);
        const flat_indices = try self.arena.alloc(u32, indices.len);
        const flat_skin: ?[]SkinVertex = if (joints_acc != null and weights_acc != null) try self.arena.alloc(SkinVertex, indices.len) else null;
        const flat_colors: ?[][4]u8 = if (colors_acc != null) try self.arena.alloc([4]u8, indices.len) else null;
        const flat_uvs1: ?[][2]f32 = if (second != null) try self.arena.alloc([2]f32, indices.len) else null;
        var triangle: usize = 0;
        while (triangle + 2 < indices.len) : (triangle += 3) {
            var corners: [3]Vec = undefined;
            for (0..3) |corner| {
                const element = indices[triangle + corner];
                corners[corner] = math.vec3(positions.readFloat(element, 0), positions.readFloat(element, 1), positions.readFloat(element, 2));
            }
            const face = math.cross3(corners[1] - corners[0], corners[2] - corners[0]);
            const normal = if (math.length3(face)[0] > 1e-12) math.normalize3(face) else math.vec3_up;
            for (0..3) |corner| {
                const element = indices[triangle + corner];
                const uv = readUv(&uvs, &plan.first, element);
                vertices[triangle + corner] = Vertex.new(corners[corner], normal, math.vec2(uv[0], uv[1]));
                flat_indices[triangle + corner] = @intCast(triangle + corner);
                if (flat_skin) |sv| sv[triangle + corner] = buildSkinVertex(joints_acc.?, weights_acc.?, element, self.keep_weights);
                if (flat_colors) |painted| painted[triangle + corner] = readColor(&colors_acc.?, element);
                if (flat_uvs1) |laid| laid[triangle + corner] = readUv(&second_uvs, second.?, element);
            }
        }
        // Morph deltas follow the unweld (positions only: a face normal is
        // recomputed from the corners, not blended).
        const flat_morph: ?Morph = if (targets.len > 0) .{ .targets = try self.packTargets(targets, indices.len, indices) } else null;
        return .{ .mesh = .{ .vertices = vertices, .indices = flat_indices, .allocator = self.arena }, .skin_vertices = flat_skin, .morph = flat_morph, .colors = flat_colors, .uvs1 = flat_uvs1 };
    }

    /// A primitive's morph-target accessors, validated: each target's
    /// POSITION (and NORMAL, if any) a VEC3 with one entry per vertex. A
    /// target with no POSITION moves nothing, and keeps its place in the list:
    /// names and weights go by it.
    const TargetAccessors = struct {
        position: ?Accessor = null,
        normal: ?Accessor = null,
    };

    fn morphTargets(self: *Loader, primitive: std.json.ObjectMap, mesh_index: usize, primitive_index: usize, vertex_count: usize) Error![]const TargetAccessors {
        const list = getArray(primitive.get("targets")) orelse return &.{};
        if (list.len > max_morph_targets) {
            return self.fail(error.Unsupported, "meshes[{d}].primitives[{d}] has {d} shapes (morph targets), more than the {d} that one part of a model may have", .{ mesh_index, primitive_index, list.len, max_morph_targets });
        }
        const out = try self.arena.alloc(TargetAccessors, list.len);
        for (list, out, 0..) |value, *accessors, target_index| {
            accessors.* = .{};
            const target = getObject(value) orelse return self.fail(error.InvalidDocument, "meshes[{d}].primitives[{d}].targets[{d}] is not an object", .{ mesh_index, primitive_index, target_index });
            const position = try self.accessor(getInt(target.get("POSITION")) orelse continue);
            if (position.components != 3 or position.count != vertex_count) {
                return self.fail(error.InvalidDocument, "meshes[{d}].primitives[{d}].targets[{d}]: POSITION must be VEC3 with one entry per vertex", .{ mesh_index, primitive_index, target_index });
            }
            accessors.position = position;
            const normal = try self.accessor(getInt(target.get("NORMAL")) orelse continue);
            if (normal.components != 3 or normal.count != vertex_count) {
                return self.fail(error.InvalidDocument, "meshes[{d}].primitives[{d}].targets[{d}]: NORMAL must be VEC3 with one entry per vertex", .{ mesh_index, primitive_index, target_index });
            }
            accessors.normal = normal;
        }
        return out;
    }

    /// The shapes `targets` describe, over `count` vertices. With `corners` the
    /// mesh was unwelded into flat triangles, and its vertex `v` is the file's
    /// `corners[v]`: those turn no normals.
    fn packTargets(self: *Loader, targets: []const TargetAccessors, count: usize, corners: ?[]const u32) Error![]const MorphTarget {
        self.shape_reads +|= std.math.mul(usize, targets.len, count) catch std.math.maxInt(usize);
        if (self.shape_reads > morph_targets.max_read) {
            return self.fail(error.Unsupported, "its shapes (morph targets) are listed for more than {d} points in all, each shape counted with every point of its mesh: too many to load", .{morph_targets.max_read});
        }
        var packer = morph_targets.Packer{ .scratch = self.model.arena.child_allocator };
        defer packer.deinit();
        const out = try self.arena.alloc(MorphTarget, targets.len);
        for (targets, out) |*target, *kept| {
            const from = TargetSource{ .place = if (target.position) |*place| place else {
                kept.* = .still;
                continue;
            }, .turn = if (corners != null) null else if (target.normal) |*turn| turn else null, .corners = corners };
            kept.* = try packer.pack(self.arena, count, from);
            self.shape_points += kept.positions.len;
            if (self.shape_points > morph_targets.max_moved) {
                return self.fail(error.Unsupported, "its shapes (morph targets) move more than {d} points in all: too many to load", .{morph_targets.max_moved});
            }
        }
        return out;
    }

    const TargetSource = struct {
        place: *const Accessor,
        turn: ?*const Accessor,
        corners: ?[]const u32,

        pub fn position(self: TargetSource, vertex: usize) [3]f32 {
            return self.place.readVec3(if (self.corners) |listed| listed[vertex] else vertex);
        }

        pub fn normal(self: TargetSource, vertex: usize) ?[3]f32 {
            return (self.turn orelse return null).readVec3(vertex);
        }
    };

    /// `Model.shapes`, once every primitive is there.
    fn nameShapes(self: *Loader) Error!void {
        var morphs: std.ArrayList(*Morph) = .empty;
        const scratch = self.model.arena.child_allocator;
        defer morphs.deinit(scratch);
        for (self.model.primitives) |*primitive| if (primitive.morph) |*morph| try morphs.append(scratch, morph);
        self.model.shapes = try .of(self.arena, scratch, morphs.items);
    }

    fn flattenNodes(self: *Loader) Error!void {
        var out: std.ArrayList(Primitive) = .empty;
        const nodes = getArray(self.root.get("nodes")) orelse &.{};
        if (nodes.len == 0) {
            // No hierarchy: every mesh at the origin.
            for (self.meshes, 0..) |entry, index| {
                try self.appendMesh(&out, entry, index, math.identity(), null, null);
            }
            self.model.primitives = try out.toOwnedSlice(self.arena);
            return;
        }

        const Pending = struct { node: usize, parent: Mat, depth: u32 };
        var stack: std.ArrayList(Pending) = .empty;
        defer stack.deinit(self.arena);
        // The stack pops from the end: push roots in reverse so they come out in file order.
        const roots = try self.rootNodes(nodes);
        var root_index = roots.len;
        while (root_index > 0) {
            root_index -= 1;
            try stack.append(self.arena, .{ .node = roots[root_index], .parent = math.identity(), .depth = 0 });
        }

        while (stack.pop()) |pending| {
            if (pending.node >= nodes.len) return self.fail(error.InvalidDocument, "node {d} out of range", .{pending.node});
            const node = getObject(nodes[pending.node]) orelse return self.fail(error.InvalidDocument, "nodes[{d}] is not an object", .{pending.node});
            const world = math.mul(try self.localTransform(node, pending.node), pending.parent);
            if (getInt(node.get("mesh"))) |mesh_index| {
                const mesh = arrayIndex(mesh_index, self.meshes.len) orelse return self.fail(error.InvalidDocument, "nodes[{d}] names mesh {d}, which does not exist", .{ pending.node, mesh_index });
                const entry = self.meshes[mesh];
                const skin: ?u32 = if (getInt(node.get("skin"))) |value| blk: {
                    const resolved = arrayIndex(value, self.model.skins.len) orelse return self.fail(error.InvalidDocument, "nodes[{d}] names skin {d}, which does not exist", .{ pending.node, value });
                    break :blk @intCast(resolved);
                } else null;
                try self.appendMesh(&out, entry, pending.node, world, getString(node.get("name")), skin);
            }
            if (getArray(node.get("children"))) |children| {
                if (pending.depth + 1 > max_node_depth) return self.fail(error.InvalidDocument, "node hierarchy deeper than {d}", .{max_node_depth});
                // Push in reverse so siblings come out in file order.
                var index = children.len;
                while (index > 0) {
                    index -= 1;
                    const child = getInt(children[index]) orelse return self.fail(error.InvalidDocument, "nodes[{d}].children[{d}] is not an index", .{ pending.node, index });
                    const child_node = arrayIndex(child, nodes.len) orelse return self.fail(error.InvalidDocument, "nodes[{d}].children[{d}] names {d}, which does not exist", .{ pending.node, index, child });
                    try stack.append(self.arena, .{ .node = child_node, .parent = world, .depth = pending.depth + 1 });
                }
            }
        }
        self.model.primitives = try out.toOwnedSlice(self.arena);
    }

    /// The scene's root nodes (`scene`, else `scenes[0]`), or every node nobody
    /// lists as a child when the file has no scenes.
    fn rootNodes(self: *Loader, nodes: []const Value) Error![]const usize {
        var roots: std.ArrayList(usize) = .empty;
        if (getArray(self.root.get("scenes"))) |scenes| {
            if (scenes.len > 0) {
                const chosen_raw = getInt(self.root.get("scene")) orelse 0;
                const chosen = arrayIndex(chosen_raw, scenes.len) orelse return self.fail(error.InvalidDocument, "scene {d} out of range ({d} scenes)", .{ chosen_raw, scenes.len });
                const scene = getObject(scenes[chosen]) orelse return self.fail(error.InvalidDocument, "scenes[{d}] is not an object", .{chosen});
                for (getArray(scene.get("nodes")) orelse &.{}) |value| {
                    const index = getInt(value) orelse return self.fail(error.InvalidDocument, "scenes[{d}].nodes holds a non-index", .{chosen});
                    const root_node = arrayIndex(index, nodes.len) orelse return self.fail(error.InvalidDocument, "scenes[{d}].nodes names {d}, which does not exist", .{ chosen, index });
                    try roots.append(self.arena, root_node);
                }
                return roots.toOwnedSlice(self.arena);
            }
        }
        const is_child = try self.arena.alloc(bool, nodes.len);
        @memset(is_child, false);
        for (nodes) |value| {
            const node = getObject(value) orelse continue;
            for (getArray(node.get("children")) orelse &.{}) |child| {
                const index = getInt(child) orelse continue;
                if (arrayIndex(index, nodes.len)) |child_node| is_child[child_node] = true;
            }
        }
        for (is_child, 0..) |child, index| {
            if (!child) try roots.append(self.arena, index);
        }
        return roots.toOwnedSlice(self.arena);
    }

    fn appendMesh(self: *Loader, out: *std.ArrayList(Primitive), entry: MeshEntry, node_index: usize, transform: Mat, node_name: ?[]const u8, skin: ?u32) Error!void {
        var name: []const u8 = node_name orelse entry.name;
        if (name.len == 0) name = try std.fmt.allocPrint(self.arena, "node{d}", .{node_index});
        // glTF requires a skinned mesh node's own transform (and its ancestors') to
        // be ignored: the joint matrices are computed by walking each joint's real
        // ancestor chain to the true scene root, and already carry the full result.
        const placement = if (skin != null) math.identity() else transform;
        const rest = if (skin) |skin_index| self.rests[skin_index] else null;
        const primitives = if (rest) |matrix| try self.posePrimitives(entry.primitives, skin.?, matrix) else entry.primitives;
        for (primitives) |primitive| {
            // Every joint a vertex names must be one of THIS skin's: the
            // animator and the skinned pipeline index the skin's joint
            // matrices with it (found by the fuzz harness: joint 128 of 2).
            if (skin) |skin_index| {
                const joint_count = self.model.skins[skin_index].joints.len;
                for (primitive.skin_vertices orelse &.{}) |influence| {
                    for (influence.joints) |joint| {
                        if (joint >= joint_count) return self.fail(error.InvalidDocument, "nodes[{d}]: a vertex names joint {d} but skin {d} has {d}", .{ node_index, joint, skin_index, joint_count });
                    }
                }
            }
            try out.append(self.arena, .{
                .name = name,
                .mesh = primitive.mesh,
                .transform = placement,
                .material = primitive.material,
                .skin = skin,
                .skin_vertices = primitive.skin_vertices,
                .node = @intCast(node_index),
                .morph = primitive.morph,
                .colors = primitive.colors,
                .uvs1 = primitive.uvs1,
                .second_uv = primitive.second_uv,
                .variants = primitive.variants,
            });
        }
    }

    /// `Model.nodes`: the file's hierarchy in file order, with `parent` resolved
    /// and `matrix` always holding the composed local transform (the file's
    /// `matrix`, or T·R·S) — mirrors `localTransform` but keeps the decomposed
    /// TRS too, which `animation/animator.zig` needs to override one component
    /// (e.g. only `rotation`) without disturbing the others.
    fn loadNodes(self: *Loader) Error!void {
        const list = getArray(self.root.get("nodes")) orelse &.{};
        const nodes = try self.arena.alloc(Node, list.len);
        for (list, 0..) |item, index| {
            const object = getObject(item) orelse return self.fail(error.InvalidDocument, "nodes[{d}] is not an object", .{index});
            var node = Node{ .name = getString(object.get("name")) orelse "" };
            if (getArray(object.get("matrix"))) |elements| {
                if (elements.len != 16) return self.fail(error.InvalidDocument, "nodes[{d}].matrix must have 16 numbers", .{index});
                node.has_matrix = true;
                var out: Mat = undefined;
                for (0..4) |row| {
                    var lanes: [4]f32 = undefined;
                    for (0..4) |lane| lanes[lane] = @floatCast(getNumber(elements[row * 4 + lane]) orelse return self.fail(error.InvalidDocument, "nodes[{d}].matrix holds a non-number", .{index}));
                    out[row] = lanes;
                }
                node.matrix = out;
            } else {
                if (getArray(object.get("translation"))) |values| {
                    if (values.len != 3) return self.fail(error.InvalidDocument, "nodes[{d}].translation must have 3 numbers", .{index});
                    var t: [4]f32 = .{ 0, 0, 0, 0 };
                    for (values, 0..) |value, lane| t[lane] = @floatCast(getNumber(value) orelse 0);
                    node.translation = t;
                }
                if (getArray(object.get("rotation"))) |values| {
                    if (values.len != 4) return self.fail(error.InvalidDocument, "nodes[{d}].rotation must have 4 numbers", .{index});
                    var r: [4]f32 = .{ 0, 0, 0, 1 };
                    for (values, 0..) |value, lane| r[lane] = @floatCast(getNumber(value) orelse 0);
                    node.rotation = r;
                }
                if (getArray(object.get("scale"))) |values| {
                    if (values.len != 3) return self.fail(error.InvalidDocument, "nodes[{d}].scale must have 3 numbers", .{index});
                    var s: [4]f32 = .{ 1, 1, 1, 0 };
                    for (values, 0..) |value, lane| s[lane] = @floatCast(getNumber(value) orelse 1);
                    node.scale = s;
                }
                node.matrix = math.mul(math.scalingV(node.scale), math.mul(math.quatToMat(node.rotation), math.translationV(node.translation)));
            }
            if (getInt(object.get("mesh"))) |value| {
                const mesh = arrayIndex(value, self.meshes.len) orelse return self.fail(error.InvalidDocument, "nodes[{d}] names mesh {d}, which does not exist", .{ index, value });
                node.mesh = @intCast(mesh);
            }
            // `skin` is checked against `Model.skins` in `loadSkins`, which
            // runs after this: the skins are not parsed yet.
            if (getInt(object.get("skin"))) |value| {
                if (value < 0 or value > std.math.maxInt(u32)) return self.fail(error.InvalidDocument, "nodes[{d}] names skin {d}, which is not an index", .{ index, value });
                node.skin = @intCast(value);
            }
            const children_json = getArray(object.get("children")) orelse &.{};
            const children = try self.arena.alloc(u32, children_json.len);
            for (children_json, 0..) |child_value, ci| {
                const child_index = getInt(child_value) orelse return self.fail(error.InvalidDocument, "nodes[{d}].children[{d}] is not an index", .{ index, ci });
                const child = arrayIndex(child_index, list.len) orelse return self.fail(error.InvalidDocument, "nodes[{d}].children[{d}] names {d}, which does not exist", .{ index, ci, child_index });
                children[ci] = @intCast(child);
            }
            node.children = children;
            nodes[index] = node;
        }
        for (nodes, 0..) |node, index| {
            for (node.children) |child| {
                if (child >= nodes.len) return self.fail(error.InvalidDocument, "nodes[{d}].children names {d}, which does not exist", .{ index, child });
                nodes[child].parent = @intCast(index);
            }
        }
        self.model.nodes = nodes;
    }

    /// `Model.skins`: joints, their inverse bind matrices (identity-filled when
    /// the file omits them), and the `skeleton` hint (unused by the math — see
    /// `Skin.skeleton`'s doc comment).
    fn loadSkins(self: *Loader) Error!void {
        const list = getArray(self.root.get("skins")) orelse &.{};
        const skins = try self.arena.alloc(Skin, list.len);
        for (list, 0..) |item, index| {
            const object = getObject(item) orelse return self.fail(error.InvalidDocument, "skins[{d}] is not an object", .{index});
            var skin = Skin{ .name = getString(object.get("name")) orelse "" };
            const joints_json = getArray(object.get("joints")) orelse return self.fail(error.InvalidDocument, "skins[{d}] has no joints", .{index});
            const joints = try self.arena.alloc(u32, joints_json.len);
            for (joints_json, 0..) |joint_value, ji| {
                const joint_index = getInt(joint_value) orelse return self.fail(error.InvalidDocument, "skins[{d}].joints[{d}] is not an index", .{ index, ji });
                // The one check `animation/animator.zig` relies on: a joint is
                // a node index, and `jointMatrices` indexes `world[joint]`
                // straight with it.
                const joint = arrayIndex(joint_index, self.model.nodes.len) orelse
                    return self.fail(error.InvalidDocument, "skins[{d}].joints[{d}] names node {d}, which does not exist ({d} nodes)", .{ index, ji, joint_index, self.model.nodes.len });
                joints[ji] = @intCast(joint);
            }
            skin.joints = joints;
            if (getInt(object.get("skeleton"))) |value| {
                const skeleton = arrayIndex(value, self.model.nodes.len) orelse return self.fail(error.InvalidDocument, "skins[{d}].skeleton names node {d}, which does not exist", .{ index, value });
                skin.skeleton = @intCast(skeleton);
            }
            if (getInt(object.get("inverseBindMatrices"))) |acc_index| {
                const acc = try self.accessor(acc_index);
                if (acc.components != 16) return self.fail(error.InvalidDocument, "skins[{d}].inverseBindMatrices must be MAT4", .{index});
                if (acc.count != joints.len) return self.fail(error.InvalidDocument, "skins[{d}].inverseBindMatrices must have one entry per joint", .{index});
                const mats = try self.arena.alloc(Mat, acc.count);
                for (mats, 0..) |*m, element| m.* = matFromAccessor(&acc, element);
                skin.inverse_bind = mats;
            } else {
                const mats = try self.arena.alloc(Mat, joints.len);
                for (mats) |*m| m.* = math.identity();
                skin.inverse_bind = mats;
            }
            skins[index] = skin;
        }
        self.model.skins = skins;
        // `loadNodes` could not check `Node.skin` — the skins did not exist
        // yet. Close that loop here, so every reference in `Model` is resolved
        // by the time `parse` returns.
        for (self.model.nodes, 0..) |node, node_index| {
            const skin_index = node.skin orelse continue;
            if (skin_index >= skins.len) return self.fail(error.InvalidDocument, "nodes[{d}] names skin {d}, which does not exist ({d} skins)", .{ node_index, skin_index, skins.len });
        }
        try self.restSkins();
    }

    /// `rests`: for each skin, the matrix its heaviest joint puts the file's
    /// vertices through at rest, taken out of the skin's inverse bind matrices
    /// so that `posePrimitives` can put it in the vertices instead. What an
    /// `Animator` draws is the same; what draws, measures or collides with the
    /// vertices alone is then where the file rests, at its real size
    /// (docs/ASSETS.md → "A skinned model at rest"). Null leaves a skin as the
    /// file has it: one already there, or a matrix nothing can undo.
    fn restSkins(self: *Loader) Error!void {
        const skins = self.model.skins;
        self.rests = try self.arena.alloc(?Mat, skins.len);
        @memset(self.rests, null);
        const seen = try self.arena.alloc(bool, skins.len);
        @memset(seen, false);
        for (self.model.nodes) |node| {
            const index = node.skin orelse continue;
            const mesh = node.mesh orelse continue;
            if (seen[index]) continue;
            seen[index] = true;
            const skin = &skins[index];
            const joint = try self.heaviestJoint(self.meshes[mesh].primitives, skin.joints.len) orelse continue;
            const world = restWorld(self.model.nodes, skin.joints[joint]) orelse continue;
            const rest = math.mul(skin.inverse_bind[joint], world);
            if (nearIdentity(rest)) continue;
            const undo = placementInverse(rest) orelse continue;
            const bind = try self.arena.alloc(Mat, skin.inverse_bind.len);
            for (bind, skin.inverse_bind) |*out, source| out.* = math.mul(undo, source);
            skin.inverse_bind = bind;
            self.rests[index] = rest;
        }
    }

    /// The joint that carries the most weight over `primitives`; null when no
    /// vertex names one the skin has.
    fn heaviestJoint(self: *Loader, primitives: []const MeshPrimitive, joint_count: usize) Error!?usize {
        const weights = try self.arena.alloc(f64, joint_count);
        @memset(weights, 0);
        for (primitives) |primitive| {
            for (primitive.skin_vertices orelse &.{}) |influence| {
                for (influence.joints, influence.weights) |joint, weight| {
                    if (joint < joint_count and std.math.isFinite(weight)) weights[joint] += weight;
                }
            }
        }
        var heaviest: ?usize = null;
        for (weights, 0..) |weight, joint| {
            if (weight > if (heaviest) |best| weights[best] else 0) heaviest = joint;
        }
        return heaviest;
    }

    /// `primitives` with their vertices and morph targets carried through
    /// `rest`. Copies, since an unskinned node or another skin may wear the
    /// same mesh; made once per mesh and skin however many nodes ask.
    fn posePrimitives(self: *Loader, primitives: []const MeshPrimitive, skin: u32, rest: Mat) Error![]const MeshPrimitive {
        const slot = try self.posed.getOrPut(self.arena, .{ .mesh = @intFromPtr(primitives.ptr), .skin = skin });
        if (slot.found_existing) return slot.value_ptr.*;
        const out = try self.arena.dupe(MeshPrimitive, primitives);
        slot.value_ptr.* = out;
        // A mesh with as many shapes as it likes is no more than its file holds;
        // that it is worn again and again is what a small file can do.
        const again = (try self.posed_before.getOrPut(self.arena, @intFromPtr(primitives.ptr))).found_existing;
        const normals = normalMatrix(unitScaled(rest));
        for (out) |*primitive| {
            const source = primitive.mesh.vertices;
            self.posed_vertices += source.len;
            if (again) if (primitive.morph) |*morph| {
                for (morph.targets) |*target| self.posed_vertices += target.positions.len;
            };
            if (self.posed_vertices > max_posed_vertices) return self.fail(error.Unsupported, "its skinned meshes hold more than {d} vertices in all, each skin counted", .{max_posed_vertices});
            const vertices = try self.arena.dupe(Vertex, source);
            for (vertices) |*vertex| {
                const position = placePoint(rest, .{ vertex.px, vertex.py, vertex.pz });
                const normal = normals.apply(.{ vertex.nx, vertex.ny, vertex.nz });
                vertex.px, vertex.py, vertex.pz = position;
                vertex.nx, vertex.ny, vertex.nz = normal;
            }
            primitive.mesh.vertices = vertices;
            if (primitive.morph) |*morph| {
                const targets = try self.arena.dupe(MorphTarget, morph.targets);
                for (targets) |*target| {
                    const positions = try self.arena.dupe([3]f32, target.positions);
                    for (positions) |*delta| delta.* = turnPoint(rest, delta.*);
                    target.positions = positions;
                    const deltas = try self.arena.dupe([3]f32, target.normals orelse continue);
                    for (deltas, 0..) |*delta, entry| {
                        const vertex = &source[target.vertexOf(entry)];
                        delta.* = normals.applyDelta(.{ vertex.nx, vertex.ny, vertex.nz }, delta.*);
                    }
                    target.normals = deltas;
                }
                morph.targets = targets;
            }
        }
        return out;
    }

    /// `Model.animations`: channels + samplers, keyframe times/values flattened
    /// to plain `f32` slices `animation/animator.zig` samples directly.
    fn loadAnimations(self: *Loader) Error!void {
        const list = getArray(self.root.get("animations")) orelse &.{};
        if (list.len > max_animations) return self.fail(error.InvalidDocument, "{d} animations exceeds limit ({d})", .{ list.len, max_animations });
        var total_floats: usize = 0;
        const anims = try self.arena.alloc(Animation, list.len);
        for (list, 0..) |item, index| {
            const object = getObject(item) orelse return self.fail(error.InvalidDocument, "animations[{d}] is not an object", .{index});
            var anim = Animation{ .name = getString(object.get("name")) orelse "" };

            const samplers_json = getArray(object.get("samplers")) orelse &.{};
            const samplers = try self.arena.alloc(Sampler, samplers_json.len);
            for (samplers_json, 0..) |sampler_value, si| {
                const sobj = getObject(sampler_value) orelse return self.fail(error.InvalidDocument, "animations[{d}].samplers[{d}] is not an object", .{ index, si });
                const input_index = getInt(sobj.get("input")) orelse return self.fail(error.InvalidDocument, "animations[{d}].samplers[{d}] has no input", .{ index, si });
                const output_index = getInt(sobj.get("output")) orelse return self.fail(error.InvalidDocument, "animations[{d}].samplers[{d}] has no output", .{ index, si });
                const input_acc = try self.accessor(input_index);
                if (input_acc.components != 1) return self.fail(error.InvalidDocument, "animations[{d}].samplers[{d}]: input must be SCALAR", .{ index, si });
                const output_acc = try self.accessor(output_index);

                if (input_acc.count > max_animation_floats - total_floats) {
                    return self.fail(error.InvalidDocument, "animations[{d}].samplers[{d}]: animation keyframes exceed total limit", .{ index, si });
                }
                total_floats += input_acc.count;
                const times = try self.arena.alloc(f32, input_acc.count);
                for (times, 0..) |*t, element| t.* = input_acc.readFloat(element, 0);

                const interp_name = getString(sobj.get("interpolation")) orelse "LINEAR";
                const interpolation: Interpolation = if (std.mem.eql(u8, interp_name, "STEP"))
                    .step
                else if (std.mem.eql(u8, interp_name, "CUBICSPLINE"))
                    .cubicspline
                else
                    .linear;

                // The keyframe-count rule, enforced here so `animator.zig` can
                // index `values` by key without a bound: LINEAR/STEP need one
                // output element per input time, CUBICSPLINE exactly three
                // (in-tangent, value, out-tangent per key).
                const per_key: usize = if (interpolation == .cubicspline) 3 else 1;
                const wanted = std.math.mul(usize, input_acc.count, per_key) catch
                    return self.fail(error.InvalidDocument, "animations[{d}].samplers[{d}]: {d} keyframes is impossibly many", .{ index, si, input_acc.count });
                // A morph-weights sampler's output is SCALAR with one float
                // per target per key (glTF 2.0, "Animations"): a whole
                // multiple of the keyframe count, read as that many
                // components a key. (It used to fail the count rule above,
                // so no file with animated morph weights loaded at all.)
                var components = output_acc.components;
                if (output_acc.count != wanted) {
                    const per_target = output_acc.components == 1 and wanted > 0 and output_acc.count % wanted == 0;
                    if (!per_target) {
                        return self.fail(error.InvalidDocument, "animations[{d}].samplers[{d}]: {d} output elements for {d} {s} keyframes ({d} expected)", .{ index, si, output_acc.count, input_acc.count, interp_name, wanted });
                    }
                    components = output_acc.count / wanted;
                }

                const value_count = std.math.mul(usize, output_acc.count, output_acc.components) catch
                    return self.fail(error.InvalidDocument, "animations[{d}].samplers[{d}]: output is impossibly large", .{ index, si });
                if (value_count > max_animation_floats - total_floats) {
                    return self.fail(error.InvalidDocument, "animations[{d}].samplers[{d}]: animation values exceed total limit", .{ index, si });
                }
                total_floats += value_count;
                const values = try self.arena.alloc(f32, value_count);
                for (0..output_acc.count) |element| {
                    for (0..output_acc.components) |component| values[element * output_acc.components + component] = output_acc.readFloat(element, component);
                }
                samplers[si] = .{ .times = times, .values = values, .components = components, .interpolation = interpolation };
            }
            anim.samplers = samplers;

            const channels_json = getArray(object.get("channels")) orelse &.{};
            const channels = try self.arena.alloc(Channel, channels_json.len);
            var duration: f32 = 0;
            for (channels_json, 0..) |channel_value, ci| {
                const cobj = getObject(channel_value) orelse return self.fail(error.InvalidDocument, "animations[{d}].channels[{d}] is not an object", .{ index, ci });
                const target = getObject(cobj.get("target")) orelse return self.fail(error.InvalidDocument, "animations[{d}].channels[{d}] has no target", .{ index, ci });
                const node_index = getInt(target.get("node")) orelse return self.fail(error.Unsupported, "animations[{d}].channels[{d}]: target has no node (pointer-extension targets are not supported)", .{ index, ci });
                const path_name = getString(target.get("path")) orelse return self.fail(error.InvalidDocument, "animations[{d}].channels[{d}].target has no path", .{ index, ci });
                const path: Path = if (std.mem.eql(u8, path_name, "translation"))
                    .translation
                else if (std.mem.eql(u8, path_name, "rotation"))
                    .rotation
                else if (std.mem.eql(u8, path_name, "scale"))
                    .scale
                else if (std.mem.eql(u8, path_name, "weights"))
                    .weights
                else
                    return self.fail(error.Unsupported, "animations[{d}].channels[{d}]: path \"{s}\"", .{ index, ci, path_name });
                const sampler_index = getInt(cobj.get("sampler")) orelse return self.fail(error.InvalidDocument, "animations[{d}].channels[{d}] has no sampler", .{ index, ci });
                const sampler_slot = arrayIndex(sampler_index, samplers.len) orelse return self.fail(error.InvalidDocument, "animations[{d}].channels[{d}] names sampler {d}, which does not exist", .{ index, ci, sampler_index });
                const sampler: u32 = @intCast(sampler_slot);
                // The channel's target node is what `animator.zig` writes into
                // its per-node arrays, and the sampler's component count is
                // what it reads a key with: a `rotation` channel on a VEC3
                // sampler would read four floats out of a three-float row.
                const target_node = arrayIndex(node_index, self.model.nodes.len) orelse
                    return self.fail(error.InvalidDocument, "animations[{d}].channels[{d}] targets node {d}, which does not exist ({d} nodes)", .{ index, ci, node_index, self.model.nodes.len });
                const components = samplers[sampler].components;
                const wanted_components: ?usize = switch (path) {
                    .translation, .scale => 3,
                    .rotation => 4,
                    // Morph weights: one float per target, any count.
                    .weights => null,
                };
                if (wanted_components) |expected| {
                    if (components != expected) return self.fail(error.InvalidDocument, "animations[{d}].channels[{d}]: a \"{s}\" channel needs a {d}-component sampler, sampler {d} has {d}", .{ index, ci, path_name, expected, sampler, components });
                }
                channels[ci] = .{ .node = @intCast(target_node), .path = path, .sampler = sampler };
                const times = samplers[sampler].times;
                if (times.len > 0) duration = @max(duration, times[times.len - 1]);
            }
            anim.channels = channels;
            anim.duration = duration;
            anims[index] = anim;
        }
        self.model.animations = anims;
    }

    /// A node's local matrix: `matrix` (column-major 16 floats) or T·R·S.
    fn localTransform(self: *Loader, node: std.json.ObjectMap, index: usize) Error!Mat {
        if (getArray(node.get("matrix"))) |elements| {
            if (elements.len != 16) return self.fail(error.InvalidDocument, "nodes[{d}].matrix must have 16 numbers", .{index});
            // Column i of the column-vector matrix is row i in math.Mat's convention,
            // and glTF stores columns contiguously, so the numbers copy straight in.
            var out: Mat = undefined;
            for (0..4) |row| {
                var lanes: [4]f32 = undefined;
                for (0..4) |lane| {
                    lanes[lane] = @floatCast(getNumber(elements[row * 4 + lane]) orelse return self.fail(error.InvalidDocument, "nodes[{d}].matrix holds a non-number", .{index}));
                }
                out[row] = lanes;
            }
            return out;
        }
        var translation: [4]f32 = .{ 0, 0, 0, 0 };
        var rotation: [4]f32 = .{ 0, 0, 0, 1 };
        var scale: [4]f32 = .{ 1, 1, 1, 0 };
        if (getArray(node.get("translation"))) |values| {
            if (values.len != 3) return self.fail(error.InvalidDocument, "nodes[{d}].translation must have 3 numbers", .{index});
            for (values, 0..) |value, lane| translation[lane] = @floatCast(getNumber(value) orelse 0);
        }
        if (getArray(node.get("rotation"))) |values| {
            if (values.len != 4) return self.fail(error.InvalidDocument, "nodes[{d}].rotation must have 4 numbers", .{index});
            for (values, 0..) |value, lane| rotation[lane] = @floatCast(getNumber(value) orelse 0);
        }
        if (getArray(node.get("scale"))) |values| {
            if (values.len != 3) return self.fail(error.InvalidDocument, "nodes[{d}].scale must have 3 numbers", .{index});
            for (values, 0..) |value, lane| scale[lane] = @floatCast(getNumber(value) orelse 1);
        }
        const scale_vec: Vec = scale;
        const rotation_quat: Vec = rotation;
        const translation_vec: Vec = translation;
        return math.mul(math.scalingV(scale_vec), math.mul(math.quatToMat(rotation_quat), math.translationV(translation_vec)));
    }
};

// ─── File-supplied numbers ──────────────────────────────────────────────────
//
// Every index, count and offset in a glTF document is a number an attacker
// chooses. `@intCast(@max(0, value))` alone turns `4294967296` into a
// safety-checked panic (and, in a release build, a wrapped index that reads
// somebody else's memory), so all three go through the two helpers below and
// a document that breaks them is rejected with a `Diag` message.

/// A file-supplied array index as a `usize`, or null when it is negative, past
/// what glTF's `u32` indices can hold, or not below `limit`.
fn arrayIndex(value: i64, limit: usize) ?usize {
    if (value < 0 or value > std.math.maxInt(u32)) return null;
    const index: usize = @intCast(value);
    if (index >= limit) return null;
    return index;
}

/// A file-supplied size (a byte count, offset or element count) as a `usize`:
/// null when negative or over `max_file_bytes`. Nothing this loader reads can
/// be bigger than the file it came from — one element is at least one byte —
/// and the cap keeps every later multiplication far from overflowing.
fn sizeValue(value: i64) ?usize {
    if (value < 0 or value > max_file_bytes) return null;
    return @intCast(value);
}

/// Bytes an accessor spans: `offset + (count - 1) * stride + element_size`,
/// or null when that overflows a `usize`.
fn accessorSpan(offset: usize, count: usize, stride: usize, element_size: usize) ?usize {
    if (count == 0) return offset;
    const last = std.math.mul(usize, count - 1, stride) catch return null;
    const start = std.math.add(usize, offset, last) catch return null;
    return std.math.add(usize, start, element_size) catch return null;
}

/// One MAT4 element of an accessor (`element` selects which matrix; the 16
/// components are read in file order — column-major, same convention as
/// `Loader.localTransform`'s `matrix` array).
fn matFromAccessor(acc: *const Accessor, element: usize) Mat {
    var out: Mat = undefined;
    for (0..4) |row| {
        var lanes: [4]f32 = undefined;
        for (0..4) |lane| lanes[lane] = acc.readFloat(element, row * 4 + lane);
        out[row] = lanes;
    }
    return out;
}

/// One `SkinVertex` from a JOINTS_0/WEIGHTS_0 accessor pair at `element`.
/// Weights are renormalised to sum to 1 (glTF encourages but does not
/// guarantee this — quantised u8/u16 weights in particular can be a shade
/// off); an all-zero weight row (never seen in practice, but not forbidden)
/// falls back to fully bound to joint 0 rather than collapsing the vertex to
/// the origin.
fn buildSkinVertex(joints: Accessor, weights: Accessor, element: usize, keep_weights: bool) SkinVertex {
    var out = SkinVertex{};
    var sum: f32 = 0;
    for (0..4) |lane| {
        out.joints[lane] = @intCast(joints.readUint(element, lane));
        out.weights[lane] = weights.readFloat(element, lane);
        sum += out.weights[lane];
    }
    if (keep_weights) return out;
    if (sum > 1e-6) {
        for (&out.weights) |*w| w.* /= sum;
    } else {
        out.weights = .{ 1, 0, 0, 0 };
    }
    return out;
}

/// A material's radiance: `emissiveFactor` (each lane held to glTF's [0, 1],
/// a missing or non-numeric lane black) times
/// `KHR_materials_emissive_strength.emissiveStrength` (1 without it; a
/// negative or non-finite one 0; at most `max_emissive_strength`).
fn emissiveOf(material: std.json.ObjectMap) [3]f32 {
    const factor = getArray(material.get("emissiveFactor")) orelse return .{ 0, 0, 0 };
    var strength: f64 = 1;
    if (extensionOf(material, "KHR_materials_emissive_strength")) |extension| {
        if (getNumber(extension.get("emissiveStrength"))) |value| strength = value;
    }
    if (!std.math.isFinite(strength) or strength < 0) strength = 0;
    strength = @min(strength, max_emissive_strength);
    var radiance: [3]f32 = .{ 0, 0, 0 };
    for (&radiance, 0..) |*lane, index| {
        if (index >= factor.len) break;
        const value = getNumber(factor[index]) orelse 0;
        const held = if (std.math.isFinite(value)) std.math.clamp(value, 0, 1) else 0;
        lane.* = @floatCast(held * strength);
    }
    return radiance;
}

// ─── JSON helpers ───────────────────────────────────────────────────────────

pub fn getObject(value: ?Value) ?std.json.ObjectMap {
    return switch (value orelse return null) {
        .object => |object| object,
        else => null,
    };
}

pub fn getArray(value: ?Value) ?[]const Value {
    return switch (value orelse return null) {
        .array => |array| array.items,
        else => null,
    };
}

pub fn getString(value: ?Value) ?[]const u8 {
    return switch (value orelse return null) {
        .string => |text| text,
        else => null,
    };
}

pub fn getInt(value: ?Value) ?i64 {
    return switch (value orelse return null) {
        .integer => |int| int,
        .float => |float| if (float == @trunc(float) and @abs(float) < 9.0e15) @as(i64, @intFromFloat(float)) else null,
        else => null,
    };
}

pub fn getNumber(value: ?Value) ?f64 {
    return switch (value orelse return null) {
        .integer => |int| @floatFromInt(int),
        .float => |float| float,
        else => null,
    };
}

/// `object`'s number `key` held to `low`..`high`, `default` when it has none.
pub fn numberOf(object: std.json.ObjectMap, key: []const u8, default: f32, low: f32, high: f32) f32 {
    const given = getNumber(object.get(key)) orelse return default;
    if (!std.math.isFinite(given)) return default;
    return @floatCast(std.math.clamp(given, low, high));
}

/// A material's alpha test: `alphaCutoff` (default 0.5) when `alphaMode` is
/// `"MASK"`, held to [0, 1]; 0 (no test) for any other mode.
fn alphaCutoffOf(material: std.json.ObjectMap) f32 {
    const mode = getString(material.get("alphaMode")) orelse return 0;
    if (!std.mem.eql(u8, mode, "MASK")) return 0;
    const cutoff = getNumber(material.get("alphaCutoff")) orelse 0.5;
    if (!std.math.isFinite(cutoff)) return 0.5;
    return @floatCast(std.math.clamp(cutoff, 0.0, 1.0));
}

fn getBool(value: ?Value) ?bool {
    return switch (value orelse return null) {
        .bool => |flag| flag,
        else => null,
    };
}

fn decodeBase64(allocator: Allocator, text: []const u8) ![]u8 {
    const padded = std.base64.standard.Decoder;
    if (padded.calcSizeForSlice(text)) |size| {
        const out = try allocator.alloc(u8, size);
        errdefer allocator.free(out);
        try padded.decode(out, text);
        return out;
    } else |_| {}
    const unpadded = std.base64.standard_no_pad.Decoder;
    const size = try unpadded.calcSizeForSlice(text);
    const out = try allocator.alloc(u8, size);
    errdefer allocator.free(out);
    try unpadded.decode(out, text);
    return out;
}

test {
    _ = @import("gltf_tests.zig");
    _ = @import("gltf_skin_tests.zig");
    // Sparse accessors, over a buffer view or over zeros (glTF 2.0 3.6.2.3).
    _ = @import("gltf_sparse_tests.zig");
    // COLOR_0 vertex colours (docs/RENDERING.md → "Outlines").
    _ = @import("gltf_color_tests.zig");
    // A material's glow: emissiveFactor x KHR_materials_emissive_strength.
    _ = @import("gltf_emissive_tests.zig");
    // A material's alpha test (alphaMode MASK) and doubleSided.
    _ = @import("gltf_alpha_tests.zig");
    _ = gltf_material;
    // The layers over metal and roughness, and their maps.
    _ = @import("surface_layers.zig");
    _ = @import("layer_maps.zig");
    _ = @import("gltf_extensions_tests.zig");
    _ = @import("gltf_rest_pose_tests.zig");
    _ = @import("gltf_shapes_tests.zig");
    _ = @import("morph_targets_tests.zig");
    _ = @import("morph_lists_tests.zig");
    _ = @import("face_fixture_tests.zig");
    // Where a mesh that bends can be, whatever pose it is in.
    _ = @import("pose_bounds.zig");
    _ = @import("gltf_import_tests.zig");
    _ = @import("gltf_uri_tests.zig");
    _ = @import("gltf_wasm32_tests.zig");
}
