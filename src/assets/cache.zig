//! The renderer's asset cache: meshes (`.glb`/`.gltf` → one GPU buffer per
//! primitive plus the file's own textures), textures (`.png`, `.jpg` → a
//! `Texture`) and the material bind groups built from them, keyed by the
//! canonical project-relative path
//! (`assets/x.glb`) and loaded on first use. A file that fails to load is
//! remembered as failed (logged once) so a broken asset costs nothing per
//! frame; `invalidate(path)` forgets an entry — and every mesh that loaded
//! that path as an external buffer or image — so the next frame re-imports
//! it (hot reload). Owned by `gpu/world_renderer.zig`: GPU resources live and
//! die with the device that made them, and the session's `onAssetChanged`
//! reaches it through the `Renderer` vtable.
//!
//! **Two ways to load** (docs/ASSETS.md → "Loading in the background"):
//!
//! - `synchronous` — the default, and what every test, `zigame screenshot`,
//!   `bench`, a replay and the web build use: a lookup reads, decodes and
//!   uploads before it returns, so every asset is resolved before the frame
//!   and a picture never depends on how fast the disk answered. A readback
//!   (`gpu/headless.zig`) switches to it for its one render even on a host
//!   that loads in the background.
//! - `background` — the editor's preview and `zigame run`'s window: a lookup
//!   of something not loaded yet queues a job for the loader's threads
//!   (`assets/loader.zig`) and answers "not yet" (`isPending`), the frame
//!   draws a placeholder, and `pump` — first thing every `render` — uploads
//!   whatever finished since the last frame. Decoding (the picture and its mip
//!   chain, the glTF parse and its images, a tile map) happens on the loader's
//!   thread; the GPU upload happens here, on the render thread. A hot reload
//!   keeps drawing the old asset until the new one lands, so a saved file
//!   never flashes a placeholder.
//!
//! Both run the same decode functions (`assets/decode.zig`), which is why they
//! end in the same picture, byte for byte (`sync_identity_tests.zig`).
//!
//! **A picture is cached once per colour space.** The same file used as a base
//! colour (sRGB) and as a normal map (linear) is two GPU textures, because the
//! decode happens in hardware and cannot be chosen per sample
//! (`assets/texture.zig`). `texture` returns the sRGB one, `linearTexture` the
//! other.
//!
//! **Material bind groups are memoized on the four view handles** they bind, so
//! a hundred entities sharing one material share one bind group. Any
//! invalidation drops the whole memo table rather than tracking which entry
//! referenced a released view — it is a handful of objects and it is rebuilt on
//! the next frame.
//!
//! **Every lookup returns a pointer that stays valid until that entry is
//! invalidated** (in the background, until its reload lands in `pump`,
//! between frames) — not until the next insert. Each cached value is boxed
//! (allocated on its own) and the hash maps only hold the box pointer, because
//! a `StringHashMapUnmanaged` keeps its values in ONE array and rehashes move
//! them: with the value stored inline, `texture("a.png")` followed by
//! `texture("b.png")` in the same frame could silently dangle the first
//! result. `gpu/world_renderer.zig` does exactly that in `resolveMaterial`
//! (a base-colour map held across the emissive map's load), so this is the
//! invariant that makes those call sites correct rather than lucky.
//! `ensureUnusedCapacity` is NOT an alternative: it would only postpone the
//! rehash to the next unbounded insert.
const std = @import("std");
const wgpu = @import("wgpu");
const picture = @import("../image/picture.zig");
const gltf = @import("gltf.zig");
const asset_path = @import("asset_path.zig");
const album = @import("../runtime/photo_album.zig");
const tripo_preview = @import("tripo_preview.zig");
const texture_mod = @import("texture.zig");
const culling = @import("../gpu/culling.zig");
const forward = @import("../gpu/forward_pipeline.zig");
const LayerTextures = @import("../gpu/layered_pipeline.zig").LayerTextures;
const blocking_io = @import("../util/blocking_io.zig");
const job_pool = @import("../util/jobs.zig");
const PlaceGrid = @import("places.zig").Grid;
const tilemap_mod = @import("tilemap.zig");
const import_settings = @import("import_settings.zig");
const kept_clips = @import("../animation/kept_clips.zig");
const material_file = @import("material_file.zig");
const model_bounds = @import("model_bounds.zig");
const decode = @import("decode.zig");
const cooked = @import("cooked.zig");
const cooker_mod = @import("cooker.zig");
const level_file = @import("level_file.zig");
const texture_cook = @import("texture_cook.zig");
const texture_stream = @import("../gpu/texture_stream.zig");
const perf = @import("../harness/perf.zig");
const loader_mod = @import("loader.zig");
const mip_chain = @import("mip_chain.zig");
const frame_history = @import("../harness/frame_history.zig");

pub const Texture = texture_mod.Texture;
pub const TileGrid = tilemap_mod.TileGrid;
/// A parsed `assets/materials/*.json`: the `Material` component itself.
pub const MaterialValue = material_file.Material;
/// How a file's bytes are fetched (the test seam: a slow disk, a counting one).
pub const Reader = decode.Reader;
const Allocator = std.mem.Allocator;
const Stream = texture_stream.Stream;
const log = @import("../util/log.zig").scoped(.assets);

/// How the cache loads what it has not seen yet (see the file comment).
pub const Loading = enum {
    /// Read, decode and upload before the lookup returns.
    synchronous,
    /// Decode on the loader thread; upload in `pump`; draw a placeholder meanwhile.
    background,
};

/// What a frame is drawn without, for now (`AssetCache.coming`): the greater,
/// the more.
pub const Coming = enum(u2) {
    nothing,
    /// Levels of textures. There is room for all of them.
    levels,
    /// A model or a texture that is not there at all.
    files,
};

/// A loaded mesh file: the CPU model (names, transforms, materials), one GPU
/// buffer per primitive (same order), and a texture per image of the file.
pub const MeshAsset = struct {
    /// Unique within this cache, even when a reload reuses the same address.
    version: u64 = 0,
    model: gltf.Model,
    buffers: []forward.MeshBuffer,
    /// Every image worn as a colour, indexed like `model.images`; then, at
    /// `model.images.len` on, every one worn as numbers. Null when nothing
    /// wears it so, or it is missing or cannot be decoded.
    textures: []?Texture,
    /// The maps of each material's layers (docs/RENDERING.md → "Surface
    /// layers"), by material; empty when no material of the file has any.
    layers: []?LayerTextures = &.{},
    /// Which of the cache's loads made it: another one once the file was read again.
    load: u32 = 0,
    /// Somebody was told of its shapes (`AssetCache.tellHeldBack`).
    told: bool = false,

    fn deinit(self: *MeshAsset, allocator: Allocator) void {
        for (self.buffers) |*buffer| buffer.deinit();
        allocator.free(self.buffers);
        for (self.textures) |*slot| {
            if (slot.*) |*texture| texture.deinit();
        }
        allocator.free(self.textures);
        for (self.layers) |*slot| if (slot.*) |*layers| layers.deinit();
        allocator.free(self.layers);
        self.model.deinit();
        self.* = undefined;
    }

    /// The glTF material a primitive wears (`Primitive.wear`), if any.
    pub fn materialOf(self: *const MeshAsset, wear: gltf.Wear) ?*const gltf.Material {
        const index = wear.material orelse return null;
        return &self.model.materials[index];
    }

    /// The texture behind one of a material's maps, if any.
    pub fn textureOf(self: *const MeshAsset, material: *const gltf.Material, map: gltf.Map) ?*const Texture {
        const image = material.imageOf(map) orelse return null;
        const index = if (map.isColor()) image else self.model.images.len + image;
        if (self.textures[index]) |*texture| return texture;
        return null;
    }

    /// The maps of the layers that material has, if any.
    pub fn layerTexturesOf(self: *const MeshAsset, wear: gltf.Wear) ?*LayerTextures {
        const index = wear.material orelse return null;
        if (index >= self.layers.len) return null;
        return if (self.layers[index]) |*layers| layers else null;
    }

    /// Every map that material names, as a draw binds them.
    pub fn mapsOf(self: *const MeshAsset, wear: gltf.Wear) texture_mod.MaterialMaps {
        const material = self.materialOf(wear) orelse return .{};
        var maps = texture_mod.MaterialMaps{
            .base_color = self.textureOf(material, .base_color),
            .metallic_roughness = self.textureOf(material, .metallic_roughness),
            .normal = self.textureOf(material, .normal),
            .emissive = self.textureOf(material, .emissive),
            .occlusion = self.textureOf(material, .occlusion),
            .second_uv = wear.second_uv,
        };
        if (material.occlusion_strength <= 0) maps.occlusion = null;
        return maps;
    }
};

/// A cache entry: the boxed asset, or null when the last load failed (logged).
/// The box is what makes a returned pointer survive later inserts — see the
/// file comment.
fn Entry(comptime T: type) type {
    return std.StringHashMapUnmanaged(?*T);
}

/// `AssetCache.materialGroup`'s memoization key: the four texture views (as
/// integers) plus which sampler they are bound through — two draws sharing a
/// texture but asking for a different `Filter` need two distinct bind groups.
const MaterialGroupKey = struct {
    views: [texture_mod.MaterialMaps.slot_count]usize,
    filter: texture_mod.Filter,
};

/// What one load job produces: one per map of the cache.
const Kind = enum {
    texture,
    linear_texture,
    /// Worn by a material, one per `texture_cook.Role`.
    color_map,
    number_map,
    single_map,
    relief_map,
    detail_map,
    normal_map,
    mesh,
    tilemap,
    places,
    material,

    const count = @typeInfo(Kind).@"enum".field_names.len;

    /// Whether a load of this kind reads the asset's import sidecar.
    fn readsSettings(self: Kind) bool {
        return switch (self) {
            .texture, .linear_texture, .color_map, .number_map, .single_map, .relief_map, .detail_map, .normal_map, .mesh => true,
            .tilemap, .places, .material => false,
        };
    }

    fn role(self: Kind) ?texture_cook.Role {
        return switch (self) {
            .color_map => .color,
            .number_map => .numbers,
            .single_map => .single,
            .relief_map => .relief,
            .detail_map => .detail,
            .normal_map => .normal,
            else => null,
        };
    }

    /// The picture `key` is, the way this kind reads it.
    fn decodeAs(self: Kind, source: decode.Source, key: []const u8, absolute: []const u8, settings: import_settings.Settings) ?decode.DecodedTexture {
        if (self.role()) |worn| return decode.decodeMap(source, key, absolute, settings, worn);
        return decode.decodeTexture(source, key, absolute, settings, if (self == .texture) .srgb else .linear);
    }
};

/// One background load: the loader's node, what to read, and — once the
/// worker has run it — the decoded result. Created and destroyed on the
/// cache's thread; `run` is the only part that happens on the worker.
const LoadJob = struct {
    node: loader_mod.Job = .{ .run = run },
    allocator: Allocator,
    kind: Kind,
    /// The canonical project-relative path (owned); also the pending map's key.
    key: []u8,
    /// Where the file is (owned).
    absolute: []u8,
    /// The asset's sidecar, relative and absolute (owned), when this job
    /// reads it; empty when the settings were already known.
    sidecar_key: []u8 = &.{},
    sidecar_absolute: []u8 = &.{},
    reader: Reader,
    prepare: decode.Prepare,
    /// Set on the cache's thread when a newer load replaced this one, or the
    /// cache was cleared: its result is thrown away when it comes back.
    superseded: bool = false,
    /// The import settings the decode used (read by the job, or handed in).
    settings: import_settings.Settings,
    result: Result = .none,

    const Result = union(enum) {
        none,
        texture: ?decode.DecodedTexture,
        mesh: ?decode.DecodedModel,
        tilemap: ?TileGrid,
        places: ?PlaceGrid,
        material: ?MaterialValue,
    };

    /// On the loader's thread (or, claimed, the caller's): the whole CPU side.
    fn run(node: *loader_mod.Job, io: std.Io) void {
        const self: *LoadJob = @alignCast(@fieldParentPtr("node", node));
        const source = decode.Source{ .io = io, .reader = self.reader, .allocator = self.allocator, .prepare = self.prepare };
        if (self.sidecar_absolute.len > 0) self.settings = decode.readSettings(source, self.sidecar_absolute, self.sidecar_key);
        self.result = switch (self.kind) {
            .texture, .linear_texture, .color_map, .number_map, .single_map, .relief_map, .detail_map, .normal_map => .{ .texture = self.kind.decodeAs(source, self.key, self.absolute, self.settings) },
            .mesh => .{ .mesh = decode.decodeModel(source, self.key, self.absolute, self.settings) },
            .places => .{ .places = decode.decodePlaces(source, self.key, self.absolute) },
            .tilemap => .{ .tilemap = decode.decodeTilemap(source, self.key, self.absolute) },
            .material => .{ .material = decode.decodeMaterial(source, self.key, self.absolute) },
        };
    }

    /// Free the job and whatever result it still holds.
    fn destroy(self: *LoadJob) void {
        const allocator = self.allocator;
        switch (self.result) {
            .none => {},
            .texture => |*decoded| if (decoded.*) |*value| value.deinit(allocator),
            .mesh => |*decoded| if (decoded.*) |*value| value.deinit(allocator),
            .places => |*decoded| if (decoded.*) |*value| value.deinit(allocator),
            .tilemap => |*decoded| if (decoded.*) |*value| value.deinit(allocator),
            .material => {},
        }
        allocator.free(self.key);
        allocator.free(self.absolute);
        allocator.free(self.sidecar_key);
        allocator.free(self.sidecar_absolute);
        allocator.destroy(self);
    }
};

/// **The key a reference is cached and read under**: `asset_path.normalize`'s
/// `assets/…` form — except a Tripo job's own model, `art/tripo/<job>/….glb`,
/// which is read where it is so `render_asset` can show the person the model
/// before `tripo_import` brings it in (D44 → 3; `assets/tripo_preview.zig`
/// holds the rule and its refusals). `absolutePath` still refuses a key that
/// leaves the project, and the project checks still use `normalize`, so a
/// scene naming such a file is reported missing.
pub fn keyOf(buffer: []u8, name: []const u8) ?[]const u8 {
    return tripo_preview.key(buffer, name) orelse asset_path.normalize(buffer, name);
}

test "keyOf: a Tripo job's model is read where it is; a climbing, absolute or sibling path keeps the assets/ rule" {
    const expectEqualStrings = std.testing.expectEqualStrings;
    var buffer: [asset_path.max_path_len]u8 = undefined;
    try expectEqualStrings("art/tripo/hero/clean/hero.glb", keyOf(&buffer, "art/tripo/hero/clean/hero.glb").?);
    try expectEqualStrings("art/tripo/hero/hero.glb", keyOf(&buffer, "art\\tripo\\hero\\hero.glb").?);
    // Everything else as before.
    try expectEqualStrings("assets/crate.glb", keyOf(&buffer, "assets/crate.glb").?);
    try expectEqualStrings("assets/crate.glb", keyOf(&buffer, "crate.glb").?);
    try expectEqualStrings("assets/art/tripox/hero/x.glb", keyOf(&buffer, "art/tripox/hero/x.glb").?);
    try expectEqualStrings("assets/art/tripo/hero/front.png", keyOf(&buffer, "art/tripo/hero/front.png").?);
    // Climbing out falls back to the assets/ form, which still climbs, so
    // `absolutePath` refuses it as it refuses any `..`.
    const climbing = keyOf(&buffer, "art/tripo/../../x.glb").?;
    try expectEqualStrings("assets/art/tripo/../../x.glb", climbing);
    try std.testing.expect(asset_path.escapesProject(climbing));
    // An absolute path is not kept: it lands under assets/ as before.
    try expectEqualStrings("assets//home/me/art/tripo/hero/x.glb", keyOf(&buffer, "/home/me/art/tripo/hero/x.glb").?);
}

pub const AssetCache = struct {
    photo_ids: [album.names.len]usize = @splat(0),
    photos: [album.names.len]?texture_mod.Photo = @splat(null),

    allocator: Allocator,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    /// The forward pipeline's group-1 layout, sampler and fallback views.
    material: texture_mod.MaterialContext,
    /// Absolute project root; empty until `setRoot`, when every load fails.
    root: []u8 = &.{},
    meshes: Entry(MeshAsset) = .empty,
    /// Pictures read as colour (base colour, emissive).
    textures: Entry(Texture) = .empty,
    /// The same pictures read as numbers (metallic-roughness, normals).
    linear_textures: Entry(Texture) = .empty,
    /// The ones a material wears, while those may come in blocks
    /// (`Prepare.textures`): by what it wears them as.
    color_maps: Entry(Texture) = .empty,
    number_maps: Entry(Texture) = .empty,
    single_maps: Entry(Texture) = .empty,
    relief_maps: Entry(Texture) = .empty,
    detail_maps: Entry(Texture) = .empty,
    normal_maps: Entry(Texture) = .empty,
    /// Parsed tile-index text files (`Tilemap.map`).
    place_grids: Entry(PlaceGrid) = .empty,
    tilemaps: Entry(TileGrid) = .empty,
    /// Parsed `assets/materials/*.json` (docs/ASSETS.md -> "Materials as
    /// files"). Boxed like everything else, so a pointer held across another
    /// load stays valid.
    materials: Entry(MaterialValue) = .empty,
    /// Parsed `<file>.import.json` sidecars, keyed by the ASSET's path (not the
    /// sidecar's). A file with no sidecar caches the defaults, so a missing
    /// sidecar costs one lookup rather than one `stat` per load.
    settings: std.StringHashMapUnmanaged(import_settings.Settings) = .empty,
    /// Material bind groups, keyed by the four texture views they bind plus
    /// the sampler (`Filter`) requested.
    material_groups: std.AutoHashMapUnmanaged(MaterialGroupKey, wgpu.WGPUBindGroup) = .empty,
    /// Successful loads so far (tests read it to prove caching and reloads).
    loads: u32 = 0,
    next_model_version: u64 = 0,
    /// The end of the last one's path, for a frame that took long over it
    /// (docs/TESTING.md → "The last ten minutes").
    newest: frame_history.Name = .{},
    /// Bumped by every `invalidate`, `clear` and `setRoot`, and by every
    /// background load that lands. Consumers that memoize work *derived*
    /// from a cached asset (`gpu/world_renderer.zig` caches a tilemap's built
    /// instance list, the editor measures a model's box) fold this into their
    /// own signature, so a hot reload — or a model that finished loading after
    /// its placeholder was drawn — rebuilds them and nothing else does.
    generation: u32 = 0,
    /// Counts the models let go: what was made of one, and is found by its buffers, is void then and not before (`gpu/fur_maps.zig`).
    models_gone: u32 = 0,
    /// Synchronous unless a host asked for the background (`setLoading`).
    loading: Loading = .synchronous,
    /// While somebody only wants to know what a scene is drawn through
    /// (`gpu/world_warmup.zig`): what counts as every picture that is not here
    /// yet. No picture and no model is loaded meanwhile.
    stand_in: ?*const Texture = null,
    /// How files are read — the disk, unless a test hands in a slow one.
    reader: Reader = .disk,
    /// What a load does to a model beyond reading it.
    prepare: decode.Prepare = .{ .shapes = true },
    /// A model is here whose shapes the graphics card moves: what moves them is
    /// made while nobody waits for it.
    moves_shapes: bool = false,
    /// The generation `tellHeldBack` looked through last, and how many models it had.
    told_at: [2]u32 = .{ 0, 0 },
    /// The background loader, created by the first `setLoading(.background)`
    /// on a build that has threads.
    loader: ?*loader_mod.Loader = null,
    /// Makes the blocks nobody made yet, from the first load that wants some.
    cooker: ?*cooker_mod.Cooker = null,
    /// Whether to (a packaged game never does: it has them, or goes without).
    cooks: bool = false,
    /// The files whose kept pictures are spoiled, and nobody could remove those:
    /// a packaged game's. They are read themselves (`Prepare.original`).
    originals: std.StringHashMapUnmanaged(void) = .empty,
    /// Jobs submitted and not yet landed, per kind, keyed by the job's own key.
    pending: [Kind.count]std.StringHashMapUnmanaged(*LoadJob) = @splat(.empty),
    /// The textures whose larger levels come and go (docs/ASSETS.md →
    /// "Streamed textures"), from the first one that has any.
    stream: ?*Stream = null,
    /// How much memory the textures may take; `setTextureRules`.
    texture_rules: texture_stream.Rules = .of(null),
    /// What the textures take that are not streamed, as of `fixed_at`.
    fixed_bytes: u64 = 0,
    fixed_at: ?[2]u32 = null,
    /// Whether a still picture's textures are being loaded as their files have
    /// them, whether there turned out to be no room for that, and whether this
    /// project's are compressed since then (`watchRoom`, `ranOut`).
    watching: bool = false,
    out_of_room: bool = false,
    compressed_still: bool = false,
    /// Bind groups nothing looks up any more. A draw of this frame may still
    /// hold one, so they are released at the start of the next.
    retired: std.ArrayList(wgpu.WGPUBindGroup) = .empty,
    /// Bumped whenever a bind group may name a texture that is gone: one kept
    /// from an earlier frame is looked up again.
    views_changed: u32 = 0,
    /// The last box `modelBounds` measured per mesh reference, kept across
    /// invalidation so a model that is loading again has a size for its
    /// placeholder and for the editor's hit tests.
    known_bounds: std.StringHashMapUnmanaged(gltf.Bounds) = .empty,
    /// Model files something is making right now, not on disk yet, each with
    /// the box it will about fill (`expect`).
    expected: std.StringHashMapUnmanaged(gltf.Bounds) = .empty,
    /// Background loads that have landed, ever (tests and the perf numbers).
    landed: u32 = 0,

    pub fn init(allocator: Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, material: texture_mod.MaterialContext) AssetCache {
        return .{ .allocator = allocator, .device = device, .queue = queue, .material = material };
    }

    /// Upload a player's newest picture once. A different session using
    /// this renderer sees only its own album, even on the same project.
    pub fn showPhotos(self: *AssetCache, pictures: *const album.Album) void {
        for (pictures.images, 0..) |image, slot| {
            const id = if (image) |frame| frame.id else 0;
            if (self.photo_ids[slot] == id) continue;
            self.generation +%= 1;
            self.dropMaterialGroups();
            if (self.photos[slot]) |*texture_held| texture_held.deinit();
            self.photos[slot] = if (image) |frame| texture_mod.Photo.init(self.device, self.queue, frame) else null;
            self.photo_ids[slot] = id;
        }
    }

    pub fn deinit(self: *AssetCache) void {
        self.stopLoader();
        self.clear();
        if (self.stream) |stream| stream.destroy();
        self.releaseRetired();
        self.retired.deinit(self.allocator);
        self.meshes.deinit(self.allocator);
        for (self.textureMaps()) |map| map.deinit(self.allocator);
        self.place_grids.deinit(self.allocator);
        self.tilemaps.deinit(self.allocator);
        self.materials.deinit(self.allocator);
        self.clearSettings();
        self.settings.deinit(self.allocator);
        self.originals.deinit(self.allocator);
        self.material_groups.deinit(self.allocator);
        for (&self.pending) |*map| map.deinit(self.allocator);
        self.forgetBounds();
        self.known_bounds.deinit(self.allocator);
        self.forgetExpected();
        self.expected.deinit(self.allocator);
        self.allocator.free(self.root);
        self.* = undefined;
    }

    /// Every map of pictures.
    pub fn textureMaps(self: *AssetCache) [8]*Entry(Texture) {
        return .{ &self.textures, &self.linear_textures, &self.color_maps, &self.number_maps, &self.single_maps, &self.relief_maps, &self.detail_maps, &self.normal_maps };
    }

    fn stopCooker(self: *AssetCache) void {
        if (self.cooker) |cooker| cooker.destroy();
        self.cooker = null;
    }

    /// Have the blocks made that this load found missing; before all others
    /// with `soon`, for a picture that is shown with too few levels.
    fn cook(self: *AssetCache, kind: Kind, key: []const u8, soon: bool) void {
        if (comptime !cooker_mod.available) return;
        if (!self.cooks or self.loader == null) return;
        if (self.cooker == null) self.cooker = .create(self.allocator);
        const cooker = self.cooker orelse return;
        const absolute = self.absolutePathQuiet(key) orelse return;
        defer self.allocator.free(absolute);
        cooker.want(kind.role(), key, absolute, self.reader, self.settingsFor(key), soon);
    }

    /// Stop the loader's threads and free every job it still holds.
    fn stopLoader(self: *AssetCache) void {
        const loader = self.loader orelse return;
        loader.stop();
        for (&self.pending) |*map| map.clearRetainingCapacity();
        while (loader.takeQueued()) |node| jobOf(node).destroy();
        while (loader.takeDone()) |node| jobOf(node).destroy();
        loader.destroy();
        self.loader = null;
        self.loading = .synchronous;
    }

    /// The job a loader node belongs to. The node is the job's first field,
    /// so the job's own (vector-sized) alignment holds for it.
    fn jobOf(node: *loader_mod.Job) *LoadJob {
        return @alignCast(@fieldParentPtr("node", node));
    }

    /// Point the cache at a project (absolute root). Drops everything loaded.
    pub fn setRoot(self: *AssetCache, root: []const u8) error{OutOfMemory}!void {
        const copy = try self.allocator.dupe(u8, root);
        self.clear();
        // The next project's textures start a stream of their own.
        if (self.stream) |stream| stream.destroy();
        self.stream = null;
        if (self.compressed_still) self.setTextures(.exact);
        self.compressed_still = false;
        self.forgetBounds();
        self.forgetExpected();
        self.allocator.free(self.root);
        self.root = copy;
    }

    /// Load in the background from now on, or synchronously again. A build
    /// without threads (the web game) stays synchronous whatever it is asked.
    pub fn setLoading(self: *AssetCache, loading: Loading) void {
        if (loading == .background and self.loader == null) {
            if (comptime !loader_mod.available) return;
            const cores = std.Thread.getCpuCount() catch 1;
            self.loader = loader_mod.Loader.createWith(self.allocator, loader_mod.workersFor(cores)) catch |err| {
                log.warn("no background loader ({s}); assets load synchronously", .{@errorName(err)});
                return;
            };
        }
        self.loading = if (self.loader != null) loading else .synchronous;
    }

    /// Resolve everything before the next frame — a readback's promise — and
    /// answer how the cache was loading, for `restoreLoading`.
    pub fn resolveEverything(self: *AssetCache) Loading {
        const previous = self.loading;
        self.loading = .synchronous;
        return previous;
    }

    /// Finish every load in flight, before a frame that waits for its files
    /// collects anything: what one of them replaces is let go of then, and no
    /// draw may name it. A file that is broken or gone leaves the list as well.
    pub fn finishPending(self: *AssetCache) void {
        for (&self.pending) |*map| while (true) {
            var jobs = map.valueIterator();
            const job = jobs.next() orelse break;
            self.finish(job.*);
        };
    }

    /// Undo `resolveEverything`.
    pub fn restoreLoading(self: *AssetCache, previous: Loading) void {
        self.loading = if (self.loader != null) previous else .synchronous;
    }

    /// Upload every background load that finished since the last call — on
    /// the render thread, before the frame looks anything up. Called at the
    /// top of every `WorldRenderer.render`; a no-op without a loader.
    pub fn pump(self: *AssetCache) void {
        self.releaseRetired();
        self.landFinished();
        const stream = self.stream orelse return;
        stream.pump(self.fixedBytes());
        _ = self.takeStreamed();
    }

    /// What the frames are drawn without for now.
    pub fn coming(self: *const AssetCache) Coming {
        if (self.pendingCount() != 0) return .files;
        const stream = self.stream orelse return .nothing;
        return if (stream.isFilling()) .levels else .nothing;
    }

    /// Whether anything is on its way that `pump` may have to take, or room for
    /// it to find.
    pub fn isBringing(self: *const AssetCache) bool {
        for (&self.pending) |*map| if (map.count() != 0) return true;
        return if (self.stream) |stream| stream.isBusy() else false;
    }

    fn landFinished(self: *AssetCache) void {
        const loader = self.loader orelse return;
        while (loader.takeDone()) |node| {
            const job = jobOf(node);
            if (job.superseded) {
                job.destroy();
                continue;
            }
            _ = self.pending[@backingInt(job.kind)].remove(job.key);
            self.land(job);
        }
        const cooker = self.cooker orelse return;
        while (cooker.takeMade()) |job| {
            defer job.destroy();
            log.info("{s}: compressed for the graphics card", .{job.key});
            _ = self.revalidate(job.key);
        }
    }

    // ─── Streamed textures ────────────────────────────────────────────────

    /// How much graphics memory the textures may take from now on.
    pub fn setTextureRules(self: *AssetCache, rules: texture_stream.Rules) void {
        self.texture_rules = rules;
        if (self.stream) |stream| stream.setRules(rules);
        self.setTextures(self.prepare.textures);
    }

    /// The draws of a frame are about to be collected. A still picture has
    /// every texel as its files have it; while it loads them it is watched
    /// whether there is room for that.
    pub fn watchRoom(self: *AssetCache) void {
        self.out_of_room = false;
        self.watching = texture_stream.available and self.loading == .synchronous and self.prepare.textures == .exact and self.texture_rules.on and
            wgpu.wgpuDeviceHasFeature(self.device, wgpu.WGPUFeatureName_TextureCompressionBC) != 0;
    }

    /// They are collected. True when there was no room: everything is let go,
    /// and from now on this project's pictures are compressed and streamed.
    pub fn ranOut(self: *AssetCache) bool {
        self.watching = false;
        if (!self.out_of_room) return false;
        self.out_of_room = false;
        log.info("the textures take more than {d} MB as their files have them: they are compressed", .{self.texture_rules.budget >> 20});
        self.clear();
        self.setTextures(.cook);
        self.compressed_still = true;
        return true;
    }

    fn checkRoom(self: *AssetCache) void {
        if (self.watching and self.textureBytes() > self.texture_rules.budget) self.out_of_room = true;
    }

    /// How a material's pictures are loaded from now on, and whether they
    /// start with their small levels.
    pub fn setTextures(self: *AssetCache, mode: texture_cook.Mode) void {
        const streams = texture_stream.available and mode != .exact;
        self.prepare.textures = mode;
        self.prepare.at_once = if (streams and self.texture_rules.on) 0 else texture_cook.everything;
        self.prepare.uv_density = streams;
    }

    /// Have the levels the frame just collected asked for, before it is drawn:
    /// a picture that is read back, or a host that loads as it goes (`all`:
    /// then every level there is room for). True when a draw collected before
    /// holds something out of date and the frame has to be collected again.
    pub fn settleStreamed(self: *AssetCache, all: bool) bool {
        const stream = self.stream orelse return false;
        const changed = stream.settle(self.fixedBytes(), all);
        return self.takeStreamed() or changed;
    }

    /// How the textures stand, when all of them take `held` bytes.
    pub fn textureUse(self: *const AssetCache, held: u64) perf.TextureUse {
        var use = perf.TextureUse{
            .blocks = if (self.prepare.textures == .exact) .none else .bc,
            .streaming = self.prepare.at_once != texture_cook.everything,
            .budget_bytes = self.texture_rules.budget,
            .held_bytes = held,
        };
        const stream = self.stream orelse return use;
        const numbers = stream.numbers();
        use.streamed = @intCast(numbers.textures);
        use.wanted_bytes = numbers.wanted;
        use.fixed_bytes = numbers.budget -| numbers.room;
        use.short_bytes = numbers.short;
        use.blurred = @intCast(numbers.blurred);
        use.loading = @intCast(numbers.loading);
        use.loading_bytes = numbers.loading_bytes;
        use.raised = numbers.raised;
        use.lowered = numbers.lowered;
        return use;
    }

    /// What every texture takes.
    pub fn textureBytes(self: *AssetCache) u64 {
        const fixed = self.fixedBytes();
        return if (self.stream) |stream| fixed + stream.numbers().held else fixed;
    }

    fn fixedBytes(self: *AssetCache) u64 {
        const at = [2]u32{ self.loads, self.generation };
        if (self.fixed_at) |known| if (std.mem.eql(u32, &known, &at)) return self.fixed_bytes;
        var total: u64 = 0;
        for (self.textureMaps()) |map| {
            var boxes = map.valueIterator();
            while (boxes.next()) |slot| if (slot.*) |held| {
                if (held.stream == null) total += held.byteCount();
            };
        }
        var models = self.meshes.valueIterator();
        while (models.next()) |slot| if (slot.*) |model| {
            for (model.textures) |*held| if (held.*) |*there| {
                if (there.stream == null) total += there.byteCount();
            };
            for (model.layers) |*layers| if (layers.*) |*there| {
                for ([_]*const ?Texture{ &there.colors, &there.numbers }) |array| {
                    if (array.*) |*held| total += held.byteCount();
                }
            };
        };
        self.fixed_bytes = total;
        self.fixed_at = at;
        return total;
    }

    /// Have the stream keep `held`, which was uploaded from `arrival` and can
    /// get its larger levels again.
    fn adopt(self: *AssetCache, arrival: texture_stream.Arrival, held: *Texture) void {
        if (comptime !texture_stream.available) return;
        held.stream = self.streamed(arrival) catch |err| blk: {
            if (arrival.chain.skipped > 0) log.warn("{s}: stays at {d} pixels ({t})", .{ arrival.key, held.side(), err });
            break :blk null;
        };
    }

    fn streamed(self: *AssetCache, arrival: texture_stream.Arrival) error{OutOfMemory}!?*texture_stream.Streamed {
        const stream = self.stream orelse blk: {
            const made = try Stream.create(self.allocator, self.device, self.queue);
            made.setRules(self.texture_rules);
            self.stream = made;
            break :blk made;
        };
        stream.reader = self.reader;
        try stream.setRoot(self.root);
        return stream.adopt(arrival);
    }

    /// Whether a picture whose levels are in no file (nobody compressed it yet,
    /// or that could not be kept) is streamed all the same, by loading it again
    /// for those it is to have. Only where that is done beside the frame, or
    /// where each load compresses what it needs and the frame waits for it.
    fn streamsLoose(self: *const AssetCache) bool {
        return texture_stream.available and (self.loader != null or self.prepare.textures == .cook) and self.prepare.at_once != texture_cook.everything;
    }

    /// Such a picture comes whole, and there may be no room for all of it: it
    /// goes up from the level the one it replaces is to have, or else from the
    /// largest that fits.
    fn fit(self: *AssetCache, chain: *mip_chain.Chain, before: ?*const texture_stream.Streamed) void {
        if (chain.built != chain.wanted) return;
        const table = level_file.Table.sizesOf(chain);
        const last = table.lastFirst();
        var first: u8 = 0;
        if (before) |record| {
            const old = &record.rest.table;
            if (old.width == table.width and old.height == table.height) first = @min(record.planned(), last);
        } else {
            const room = self.texture_rules.budget -| self.textureBytes();
            while (first < last and table.bytesFrom(first) > room) first += 1;
        }
        chain.drop(self.allocator, first);
    }

    /// The pictures of a model that are in no file come all at once, and are not
    /// loaded again one by one: they take half of what room there is, until they
    /// are compressed and kept.
    fn fitModel(self: *AssetCache, decoded: *decode.DecodedModel) void {
        const room = (self.texture_rules.budget -| self.textureBytes()) / 2;
        var side: u32 = level_file.most_side;
        while (side > level_file.tail_side) : (side /= 2) {
            var total: u64 = 0;
            for ([_][]?mip_chain.Chain{ decoded.images, decoded.linear_images }) |chains| for (chains) |*slot| if (slot.*) |*chain| {
                if (chain.rest != null) continue;
                const table = level_file.Table.sizesOf(chain);
                total += table.bytesFrom(table.firstWithin(side));
            };
            if (total <= room) break;
        }
        for ([_][]?mip_chain.Chain{ decoded.images, decoded.linear_images }) |chains| for (chains) |*slot| if (slot.*) |*chain| {
            if (chain.rest != null or chain.built != chain.wanted) continue;
            chain.drop(self.allocator, level_file.Table.sizesOf(chain).firstWithin(side));
        };
    }

    /// Follow what the stream changed: let go of the bind groups that name a
    /// texture it replaced, and load again what turned out spoiled. True when
    /// there was any of that.
    fn takeStreamed(self: *AssetCache) bool {
        const stream = self.stream orelse return false;
        const changed = stream.gone.count() > 0 or stream.gone_unknown;
        if (changed) {
            var groups = self.material_groups.iterator();
            while (groups.next()) |entry| {
                const stale = stream.gone_unknown or for (entry.key_ptr.views) |view| {
                    if (stream.gone.contains(view)) break true;
                } else false;
                if (!stale) continue;
                self.retire(entry.value_ptr.*);
                self.material_groups.removeByPtr(entry.key_ptr);
            }
            self.views_changed +%= 1;
            // Whoever holds one of them is not told which.
            if (stream.gone_unknown) self.generation +%= 1;
            stream.gone.clearRetainingCapacity();
            stream.gone_unknown = false;
        }
        var again = false;
        while (stream.again.pop()) |entry| {
            defer self.allocator.free(entry.key);
            if (entry.spoiled) |file| {
                const removed = !self.prepare.read_only and cooked.remove(self.allocator, blocking_io.io(), self.root, file);
                log.warn("{s}: what was kept of it is spoiled; {s}", .{ entry.key, if (removed) "it is made again" else "the file itself is read" });
                if (!removed) self.takeOriginal(entry.key) catch continue;
            }
            again = true;
            if (self.loading == .background) _ = self.revalidate(entry.key) else self.reloadInline(entry.key);
        }
        return changed or again;
    }

    fn takeOriginal(self: *AssetCache, key: []const u8) error{OutOfMemory}!void {
        const slot = try self.originals.getOrPut(self.allocator, key);
        if (slot.found_existing) return;
        errdefer self.originals.removeByPtr(slot.key_ptr);
        slot.key_ptr.* = try self.allocator.dupe(u8, key);
    }

    fn reloadInline(self: *AssetCache, key: []const u8) void {
        inline for (comptime std.enums.values(Kind)) |kind| {
            if (self.mapFor(kind).contains(key)) self.replaceBoxed(TypeOf(kind), self.mapFor(kind), key, self.loadInline(kind, key));
        }
        self.generation +%= 1;
    }

    /// The longest side of what `key` holds now as `kind`: a load that takes
    /// its place brings as much, so nothing is blurred by it.
    fn sideHeld(self: *AssetCache, kind: Kind, key: []const u8) u32 {
        var side: u32 = 0;
        switch (kind) {
            inline .texture, .linear_texture, .color_map, .number_map, .single_map, .relief_map, .detail_map, .normal_map => |which| {
                const slot = self.mapFor(which).get(key) orelse return 0;
                if (slot) |held| side = held.side();
            },
            .mesh => {
                const slot = self.meshes.get(key) orelse return 0;
                const model = slot orelse return 0;
                for (model.textures) |*held| if (held.*) |*there| {
                    side = @max(side, there.side());
                };
            },
            .tilemap, .places, .material => {},
        }
        return side;
    }

    fn retire(self: *AssetCache, group: wgpu.WGPUBindGroup) void {
        self.retired.append(self.allocator, group) catch wgpu.wgpuBindGroupRelease(group);
    }

    fn releaseRetired(self: *AssetCache) void {
        for (self.retired.items) |group| wgpu.wgpuBindGroupRelease(group);
        self.retired.clearRetainingCapacity();
    }

    /// Loads queued, running or finished and not yet uploaded.
    pub fn pendingCount(self: *const AssetCache) usize {
        var total: usize = 0;
        for (self.pending) |map| total += map.count();
        return total;
    }

    /// True while `name` (any form) is being loaded in the background, or made
    /// (`expect`): the frame draws a placeholder for it (a model) or its
    /// fallback (a texture), and says nothing about it having failed.
    pub fn isPending(self: *const AssetCache, name: []const u8) bool {
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const key = keyOf(&buffer, name) orelse return false;
        return self.anyPending(key) or self.expected.contains(key);
    }

    /// **The model file `name` is being made** (a Blender job writes it): until
    /// `invalidate` says it changed, an entity that draws it draws the
    /// placeholder, the size `about`, and a file that is not there is no error.
    pub fn expect(self: *AssetCache, name: []const u8, about: gltf.Bounds) void {
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const key = keyOf(&buffer, name) orelse return;
        if (self.expected.getPtr(key)) |known| {
            known.* = about;
            return;
        }
        const owned = self.allocator.dupe(u8, key) catch return;
        self.expected.put(self.allocator, owned, about) catch return self.allocator.free(owned);
        // Measured again: it has a box now.
        self.generation +%= 1;
    }

    fn forgetExpected(self: *AssetCache) void {
        var keys = self.expected.keyIterator();
        while (keys.next()) |key| self.allocator.free(key.*);
        self.expected.clearRetainingCapacity();
    }

    fn anyPending(self: *const AssetCache, key: []const u8) bool {
        for (self.pending) |map| {
            if (map.contains(key)) return true;
        }
        return false;
    }

    /// Forget every entry, releasing its GPU resources. Bind groups go first:
    /// they hold the views the textures own. Background loads in flight are
    /// abandoned: their results are thrown away when they come back.
    pub fn clear(self: *AssetCache) void {
        self.showPhotos(&.{});
        self.generation +%= 1;
        self.stopCooker();
        for (std.enums.values(Kind)) |kind| self.abandonAll(kind);
        self.dropMaterialGroups();
        self.clearMap(MeshAsset, &self.meshes);
        for (self.textureMaps()) |map| self.clearMap(Texture, map);
        self.clearMap(PlaceGrid, &self.place_grids);
        self.clearMap(TileGrid, &self.tilemaps);
        self.clearMap(MaterialValue, &self.materials);
        self.clearSettings();
        var originals = self.originals.keyIterator();
        while (originals.next()) |key| self.allocator.free(key.*);
        self.originals.clearRetainingCapacity();
    }

    fn clearSettings(self: *AssetCache) void {
        var keys = self.settings.keyIterator();
        while (keys.next()) |key| self.allocator.free(key.*);
        self.settings.clearRetainingCapacity();
    }

    fn forgetBounds(self: *AssetCache) void {
        var keys = self.known_bounds.keyIterator();
        while (keys.next()) |key| self.allocator.free(key.*);
        self.known_bounds.clearRetainingCapacity();
    }

    /// The import settings of the asset at `name` (docs/ASSETS.md -> "Import
    /// settings"), read from its sidecar on first use and remembered. A file
    /// with no sidecar, or one that does not parse, answers the defaults.
    /// While the asset is loading in the background its job reads the sidecar,
    /// so this answers the defaults for now rather than reading it on the frame.
    pub fn settingsFor(self: *AssetCache, name: []const u8) import_settings.Settings {
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const key = keyOf(&buffer, name) orelse return import_settings.default;
        if (self.settings.get(key)) |cached| return cached;
        if (self.stand_in != null or (self.loading == .background and self.anyPending(key))) return import_settings.default;
        const parsed = self.loadSettings(key);
        self.putSettings(key, parsed);
        return parsed;
    }

    /// Remember `value` as `key`'s settings, replacing what was there.
    fn putSettings(self: *AssetCache, key: []const u8, value: import_settings.Settings) void {
        if (self.settings.getPtr(key)) |existing| {
            existing.* = value;
            return;
        }
        const owned_key = self.allocator.dupe(u8, key) catch return;
        self.settings.put(self.allocator, owned_key, value) catch {
            self.allocator.free(owned_key);
        };
    }

    fn loadSettings(self: *AssetCache, key: []const u8) import_settings.Settings {
        const sidecar = std.fmt.allocPrint(self.allocator, "{s}{s}", .{ key, import_settings.suffix }) catch return import_settings.default;
        defer self.allocator.free(sidecar);
        const absolute = self.absolutePathQuiet(sidecar) orelse return import_settings.default;
        defer self.allocator.free(absolute);
        return decode.readSettings(self.inlineSource(), absolute, sidecar);
    }

    /// Where a synchronous load reads from: this thread's blocking `Io`.
    fn inlineSource(self: *AssetCache) decode.Source {
        var prepare = self.prepare;
        // Nothing else is done until it is there.
        prepare.threads = std.math.lossyCast(u8, job_pool.defaultThreadCount());
        return .{ .io = blocking_io.io(), .reader = self.reader, .allocator = self.allocator, .prepare = prepare };
    }

    /// The sampler a *material* use of this texture asks for. `Sprite.filter` /
    /// `Tilemap.filter` are per-use and override it unless they say `auto`.
    pub fn filterFor(self: *AssetCache, name: []const u8) texture_mod.Filter {
        return switch (self.settingsFor(name).filter) {
            .linear => .linear,
            .nearest => .nearest,
        };
    }

    fn clearMap(self: *AssetCache, comptime T: type, map: *Entry(T)) void {
        var iter = map.iterator();
        while (iter.next()) |entry| {
            self.destroyBoxed(T, entry.value_ptr.*);
            self.allocator.free(entry.key_ptr.*);
        }
        map.clearRetainingCapacity();
    }

    /// Free one boxed cache value and its GPU resources. `Texture.deinit`
    /// takes no allocator (it owns only wgpu handles), a `MaterialValue` owns
    /// nothing at all, and the rest take one.
    fn destroyBoxed(self: *AssetCache, comptime T: type, boxed: ?*T) void {
        const value = boxed orelse return;
        if (T == MeshAsset) self.models_gone +%= 1;
        if (T == Texture) value.deinit() else if (T != MaterialValue) value.deinit(self.allocator);
        self.allocator.destroy(value);
    }

    /// `loaded` in a box of its own, or null (the load failed, or there is no
    /// memory for the box — then the value is released here).
    fn box(self: *AssetCache, comptime T: type, loaded: ?T) ?*T {
        const value = loaded orelse return null;
        if (self.allocator.create(T)) |slot| {
            slot.* = value;
            if (T == MeshAsset or T == PlaceGrid) {
                self.next_model_version +%= 1;
                slot.version = self.next_model_version;
            }
            if (T == Texture) if (slot.stream) |held| held.standAt(slot);
            return slot;
        } else |_| {
            var owned = value;
            // A `MaterialValue` is a plain component and owns nothing.
            if (T == Texture) owned.deinit() else if (T != MaterialValue) owned.deinit(self.allocator);
            return null;
        }
    }

    /// Box `loaded` (null = the load failed) and record it under `owned_key`,
    /// which this takes ownership of. Returns the stable pointer callers hold
    /// — see the file comment on why the map cannot store the value inline.
    fn storeBoxed(self: *AssetCache, comptime T: type, map: *Entry(T), owned_key: []u8, loaded: ?T) ?*T {
        const boxed = self.box(T, loaded);
        map.put(self.allocator, owned_key, boxed) catch {
            self.allocator.free(owned_key);
            self.destroyBoxed(T, boxed);
            return null;
        };
        return boxed;
    }

    /// Record `loaded` under `key`, replacing (and releasing) whatever was
    /// there — a background reload landing over the asset it kept drawing.
    fn replaceBoxed(self: *AssetCache, comptime T: type, map: *Entry(T), key: []const u8, loaded: ?T) void {
        if (map.getPtr(key)) |slot| {
            // The old value may be bound by a memoized group, and by whoever
            // holds what was made of it: also where nothing had to land for it.
            self.dropMaterialGroups();
            self.generation +%= 1;
            self.destroyBoxed(T, slot.*);
            slot.* = self.box(T, loaded);
            return;
        }
        const owned_key = self.allocator.dupe(u8, key) catch {
            self.destroyBoxed(T, self.box(T, loaded));
            return;
        };
        _ = self.storeBoxed(T, map, owned_key, loaded);
    }

    /// Forget every memoized material bind group (they reference views that may
    /// be about to disappear).
    fn dropMaterialGroups(self: *AssetCache) void {
        var iter = self.material_groups.iterator();
        while (iter.next()) |entry| self.retire(entry.value_ptr.*);
        self.material_groups.clearRetainingCapacity();
        self.views_changed +%= 1;
    }

    /// The group-1 bind group for `maps` sampled through `filter`, built on
    /// first use and shared by every draw with the same maps and filter.
    /// Null slots bind the pipeline's fallbacks. Whoever asks here does not say
    /// how near the pictures are, so every level of them is needed.
    pub fn materialGroup(self: *AssetCache, maps: texture_mod.MaterialMaps, filter: texture_mod.Filter) wgpu.WGPUBindGroup {
        if (self.stream) |stream| if (stream.asking) {
            for (maps.slots()) |slot| if (slot) |held| {
                if (held.stream) |there| there.ask(0, texture_stream.unknown_cover);
            };
        };
        return self.nearGroup(maps, filter);
    }

    /// `materialGroup` for a draw that says itself which levels it needs
    /// (`gpu/world_textures.zig`).
    pub fn nearGroup(self: *AssetCache, maps: texture_mod.MaterialMaps, filter: texture_mod.Filter) wgpu.WGPUBindGroup {
        const views = maps.views(self.material);
        var key: MaterialGroupKey = .{ .views = undefined, .filter = filter };
        for (views, 0..) |view, index| key.views[index] = @intFromPtr(view);
        if (self.material_groups.get(key)) |group| return group;
        const group = texture_mod.createMaterialBindGroup(self.device, self.material, views, filter);
        self.material_groups.put(self.allocator, key, group) catch {
            // Out of memory for the memo only: the group is still valid this
            // frame, but releasing it now would leave the draw with a dead
            // handle, so hand it over and let the next frame rebuild.
            return group;
        };
        return group;
    }

    /// The mesh file `name` refers to (`assets/x.glb`, `x.glb`, back slashes
    /// accepted), loading it on first use. Null when it cannot load (the
    /// reason is logged once until the entry is invalidated) — or, loading in
    /// the background, while it is on its way (`isPending`).
    pub fn mesh(self: *AssetCache, name: []const u8) ?*const MeshAsset {
        if (self.expectedBox(name) != null) return null;
        return self.lookup(MeshAsset, .mesh, name);
    }

    fn expectedBox(self: *const AssetCache, name: []const u8) ?gltf.Bounds {
        if (self.expected.count() == 0) return null;
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const key = keyOf(&buffer, name) orelse return null;
        return self.expected.get(key);
    }

    /// The box a mesh reference (`assets/x.glb`, `assets/x.glb#Node`) draws, in
    /// its entity's own frame: the model this cache loaded for the picture,
    /// node transforms and import sidecar (`scale`, `up_axis`) applied. Null
    /// when the file cannot load or the selector names nothing. While the
    /// model is loading again in the background, the box it had last time
    /// (`knownBounds`). What `model_bounds.sync` measures with, so a hit test
    /// sees exactly what is drawn.
    pub fn modelBounds(self: *AssetCache, reference: []const u8) ?gltf.Bounds {
        const ref = asset_path.parseRef(reference);
        const asset = self.mesh(ref.path) orelse {
            if (self.isPending(ref.path)) return self.knownBounds(reference);
            return null;
        };
        const measured = asset.model.boundsNamed(ref.fragment) orelse return null;
        self.rememberBounds(reference, measured);
        return measured;
    }

    /// The last box `modelBounds` measured for `reference`, if it ever did; for
    /// a model being made, the box it will about fill.
    pub fn knownBounds(self: *const AssetCache, reference: []const u8) ?gltf.Bounds {
        return self.expectedBox(asset_path.parseRef(reference).path) orelse self.known_bounds.get(reference);
    }

    fn rememberBounds(self: *AssetCache, reference: []const u8, measured: gltf.Bounds) void {
        if (self.known_bounds.getPtr(reference)) |slot| {
            slot.* = measured;
            return;
        }
        const owned = self.allocator.dupe(u8, reference) catch return;
        self.known_bounds.put(self.allocator, owned, measured) catch self.allocator.free(owned);
    }

    /// `modelBounds` as the measurer `model_bounds.sync` takes. Pair it with
    /// `generation`, which moves on every invalidation and every landed
    /// background load, so a changed file or sidecar is measured again.
    pub fn boundsLookup(self: *AssetCache) model_bounds.Lookup {
        return .{ .ctx = self, .boundsFn = lookupBounds };
    }

    fn lookupBounds(ctx: *anyopaque, reference: []const u8) ?gltf.Bounds {
        const self: *AssetCache = @ptrCast(@alignCast(ctx));
        return self.modelBounds(reference);
    }

    /// The picture `name` refers to, read as colour (sRGB), loading it on first
    /// use. Null while it loads in the background: the slot then binds the
    /// pipeline's 1x1 white, the same neutral fallback an unset slot uses.
    pub fn texture(self: *AssetCache, name: []const u8) ?*const Texture {
        return self.lookup(Texture, .texture, name);
    }

    /// The picture `name` refers to, read as raw numbers — metallic-roughness and
    /// normal maps, which a gamma decode would corrupt.
    pub fn linearTexture(self: *AssetCache, name: []const u8) ?*const Texture {
        return self.lookup(Texture, .linear_texture, name);
    }

    /// The picture `name` refers to, worn by a material as `role`: in the
    /// GPU's own blocks where they are made (docs/ASSETS.md → "Compressed
    /// textures"), else the same as `texture` and `linearTexture`.
    pub fn materialTexture(self: *AssetCache, name: []const u8, role: texture_cook.Role) ?*const Texture {
        // Not what their files hold, whoever loads them.
        if (role == .relief) return self.lookup(Texture, .relief_map, name);
        if (role == .detail) return self.lookup(Texture, .detail_map, name);
        if (self.prepare.textures == .exact) return if (role == .color) self.texture(name) else self.linearTexture(name);
        return switch (role) {
            .color => self.lookup(Texture, .color_map, name),
            .numbers => self.lookup(Texture, .number_map, name),
            .single => self.lookup(Texture, .single_map, name),
            // A file of its own has no array to fit into.
            .normal, .whole_normal => self.lookup(Texture, .normal_map, name),
            .relief, .detail => unreachable,
        };
    }

    /// The material file `name` refers to (`assets/materials/x.json`), parsed
    /// on first use. Null when it cannot load or parse; the reason is logged
    /// once until the entry is invalidated, and the entity then draws with
    /// whatever it would have had without the file (also while it loads in
    /// the background).
    pub fn materialFile(self: *AssetCache, name: []const u8) ?*const MaterialValue {
        return self.lookup(MaterialValue, .material, name);
    }

    /// The tile-index text file `name` refers to (`Tilemap.map`), parsed on
    /// first use through `assets/tilemap.zig`. Null when it cannot load or
    /// parse (the reason is logged once until the entry is invalidated), or
    /// while it loads in the background.
    pub fn tilemap(self: *AssetCache, name: []const u8) ?*const TileGrid {
        return self.lookup(TileGrid, .tilemap, name);
    }

    /// Local transforms indexed by cell. Queued exactly like models in live views.
    pub fn places(self: *AssetCache, name: []const u8) ?*const PlaceGrid {
        return self.lookup(PlaceGrid, .places, name);
    }

    fn mapFor(self: *AssetCache, comptime kind: Kind) switch (kind) {
        .texture, .linear_texture, .color_map, .number_map, .single_map, .relief_map, .detail_map, .normal_map => *Entry(Texture),
        .mesh => *Entry(MeshAsset),
        .places => *Entry(PlaceGrid),
        .tilemap => *Entry(TileGrid),
        .material => *Entry(MaterialValue),
    } {
        return switch (kind) {
            .texture => &self.textures,
            .linear_texture => &self.linear_textures,
            .color_map => &self.color_maps,
            .number_map => &self.number_maps,
            .single_map => &self.single_maps,
            .relief_map => &self.relief_maps,
            .detail_map => &self.detail_maps,
            .normal_map => &self.normal_maps,
            .mesh => &self.meshes,
            .places => &self.place_grids,
            .tilemap => &self.tilemaps,
            .material => &self.materials,
        };
    }

    /// Every lookup: the cached entry; or, with a load of it in flight, the
    /// load finished now (synchronous) or the entry it replaces (background,
    /// null for a first load); or a new load — inline, or queued.
    fn lookup(self: *AssetCache, comptime T: type, comptime kind: Kind, name: []const u8) ?*const T {
        if (T == Texture) if (album.index(name)) |slot| {
            return if (self.photos[slot]) |*photo| &photo.material else null;
        };
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const key = keyOf(&buffer, name) orelse return null;
        const map = self.mapFor(kind);
        if (T != MaterialValue) if (self.stand_in) |instead| {
            if (map.get(key)) |known| return known;
            return if (T == Texture) instead else null;
        };
        if (self.pending[@backingInt(kind)].get(key)) |job| {
            if (self.loading == .synchronous) {
                self.finish(job);
                return map.get(key) orelse null;
            }
            return map.get(key) orelse null;
        }
        if (map.get(key)) |cached| return cached;
        // What is collected now is not drawn (`ranOut`).
        if (self.out_of_room) return null;
        const owned_key = self.allocator.dupe(u8, key) catch return null;
        if (self.loading == .background) {
            // A name that could never load fails now, logged once, exactly
            // as it would inline — it never costs a job.
            if (!precheck(kind, key)) return self.storeBoxed(T, map, owned_key, null);
            if (self.submit(kind, key, null)) {
                self.allocator.free(owned_key);
                return null;
            }
        }
        const stored = self.storeBoxed(T, map, owned_key, self.loadInline(kind, key));
        self.checkRoom();
        return stored;
    }

    /// Load `key` right here (synchronous loading, or a background load that
    /// could not be queued).
    fn loadInline(self: *AssetCache, comptime kind: Kind, key: []const u8) ?switch (kind) {
        .texture, .linear_texture, .color_map, .number_map, .single_map, .relief_map, .detail_map, .normal_map => Texture,
        .mesh => MeshAsset,
        .places => PlaceGrid,
        .tilemap => TileGrid,
        .material => MaterialValue,
    } {
        if (!precheck(kind, key)) return null;
        const absolute = self.absolutePath(key) orelse return null;
        defer self.allocator.free(absolute);
        var source = self.inlineSource();
        source.prepare.original = self.originals.contains(key);
        switch (kind) {
            .texture, .linear_texture, .color_map, .number_map, .single_map, .relief_map, .detail_map, .normal_map => {
                const settings = self.settingsFor(key);
                var decoded = kind.decodeAs(source, key, absolute, settings) orelse return null;
                defer decoded.deinit(self.allocator);
                return self.uploadTexture(kind, key, &decoded);
            },
            .mesh => {
                const settings = self.settingsFor(key);
                const decoded = decode.decodeModel(source, key, absolute, settings) orelse return null;
                return self.uploadModel(key, decoded) catch |err| {
                    log.err("{s}: not loaded ({s})", .{ key, @errorName(err) });
                    return null;
                };
            },
            .places => return decode.decodePlaces(source, key, absolute),
            .tilemap => {
                const grid = decode.decodeTilemap(source, key, absolute) orelse return null;
                self.noteTilemap(key, &grid);
                return grid;
            },
            .material => {
                const parsed = decode.decodeMaterial(source, key, absolute) orelse return null;
                self.noteMaterial(key);
                return parsed;
            },
        }
    }

    /// The checks a load makes before it touches the disk, logged the way
    /// they always were. A tile map has no extension to check: its content is
    /// a valid grid or it is not.
    fn precheck(kind: Kind, key: []const u8) bool {
        switch (kind) {
            .texture, .linear_texture, .color_map, .number_map, .single_map, .relief_map, .detail_map, .normal_map => if (asset_path.kindOf(key) != .picture) {
                log.err("{s}: not a texture file (expected " ++ picture.extensions_text ++ ")", .{key});
                return false;
            },
            .mesh => if (asset_path.kindOf(key) != .gltf) {
                log.err("{s}: not a mesh file (expected .glb or .gltf)", .{key});
                return false;
            },
            .material => if (asset_path.kindOf(key) != .material) {
                log.err("{s}: not a material file (expected .json)", .{key});
                return false;
            },
            .tilemap, .places => {},
        }
        return true;
    }

    fn uploadTexture(self: *AssetCache, kind: Kind, key: []const u8, decoded: *decode.DecodedTexture) Texture {
        const space = texture_mod.ColorSpace.fromEncoding(decoded.encoding);
        const chain = &decoded.chain;
        const old: ?*const Texture = switch (kind) {
            inline .texture, .linear_texture, .color_map, .number_map, .single_map, .relief_map, .detail_map, .normal_map => |which| self.mapFor(which).get(key) orelse null,
            .mesh, .tilemap, .places, .material => unreachable,
        };
        const before = if (old) |there| there.stream else null;
        const loose = decoded.uncooked and self.streamsLoose();
        if (loose) self.fit(chain, before);
        var uploaded = Texture.fromChain(self.device, self.queue, chain, space);
        // Where nothing is made smaller for a material, its colours are any picture's.
        const worn = kind == .color_map or (kind == .texture and self.prepare.textures == .exact);
        if (worn) uploaded.small = .of(self.allocator, chain, decoded.encoding);
        if (loose or chain.rest != null) self.adopt(.{ .key = key, .chain = chain, .before = before }, &uploaded);
        self.noteLoad(key);
        log.info("{s}: texture {d}x{d} ({s}, {d} mip level(s), {s})", .{ key, uploaded.width, uploaded.height, @tagName(space), uploaded.mip_levels, @tagName(uploaded.coding) });
        return uploaded;
    }

    /// Whether something in `model` glows by its image `index`.
    fn glowsBy(model: *const gltf.Model, index: usize) bool {
        for (model.materials) |*material| {
            if (material.imageOf(.emissive)) |worn| if (worn == index) return true;
        }
        return false;
    }

    fn noteLoad(self: *AssetCache, key: []const u8) void {
        self.loads += 1;
        self.newest = .ofFile(key);
    }

    fn noteTilemap(self: *AssetCache, key: []const u8, grid: *const TileGrid) void {
        self.noteLoad(key);
        log.info("{s}: tilemap {d}x{d}", .{ key, grid.width, grid.height });
    }

    /// Say once of each model with more shapes in a part than `reach` that a game
    /// made with zigame 1.0 wears no more of them by its clips, its file or a
    /// `Morph`: on the screen it is a face that does not move. Asked every frame of
    /// such a game, and looked for when something came.
    pub fn tellHeldBack(self: *AssetCache, reach: usize) void {
        const now = [2]u32{ self.generation, @intCast(self.meshes.count()) };
        if (std.mem.eql(u32, &self.told_at, &now)) return;
        self.told_at = now;
        var entries = self.meshes.iterator();
        while (entries.next()) |entry| {
            const asset = entry.value_ptr.* orelse continue;
            if (asset.told) continue;
            asset.told = true;
            for (asset.model.primitives) |*primitive| {
                const morph = if (primitive.morph) |*has| has else continue;
                if (morph.targets.len <= reach) continue;
                log.warn("{s} has {d} shapes (morph targets) in one part, and this project keeps to zigame 1.0's first {d}: its clips, its own weights and a Morph move none of the others. `zigame behaviour <dir> on wear_every_shape` has them move all", .{ entry.key_ptr.*, morph.targets.len, reach });
                break;
            }
        }
    }

    fn noteMaterial(self: *AssetCache, key: []const u8) void {
        self.noteLoad(key);
        log.info("{s}: material", .{key});
    }

    /// The GPU half of a model: one buffer per primitive, a texture per
    /// decoded image. **Takes ownership of `parsed`**: it ends up in the
    /// returned asset, or it is released here.
    ///
    /// ⚠ Returns an error union (not an optional) so its `errdefer`s run: the
    /// `errdefer model.deinit()` that used to sit in an optional-returning
    /// loader never ran, and every allocation failure after the parse leaked
    /// the whole model (found by the cache's failing-allocator sweep in
    /// `cache_tests.zig`).
    fn uploadModel(self: *AssetCache, key: []const u8, parsed: decode.DecodedModel) error{OutOfMemory}!MeshAsset {
        var decoded = parsed;
        errdefer decoded.deinit(self.allocator);
        const model = &decoded.model;
        if (decoded.uncooked and (self.cooks or self.prepare.textures == .cook) and self.streamsLoose()) self.fitModel(&decoded);
        const old: []const ?Texture = if (self.meshes.get(key) orelse null) |there| there.textures else &.{};
        const buffers = try self.allocator.alloc(forward.MeshBuffer, model.primitives.len);
        errdefer self.allocator.free(buffers);
        const layers = try self.allocator.alloc(?LayerTextures, decoded.layers.len);
        errdefer self.allocator.free(layers);
        const textures = try self.allocator.alloc(?Texture, model.images.len * 2);
        for (buffers, model.primitives, 0..) |*buffer, *primitive, index| {
            const shapes = if (index < decoded.shapes.len) if (decoded.shapes[index]) |*lists| lists else null else null;
            buffer.* = forward.uploadMeshFor(self.device, &primitive.mesh, if (shapes != null) wgpu.WGPUBufferUsage_Storage else 0);
            if (shapes) |lists| {
                buffer.shapes = .upload(self.device, lists);
                self.moves_shapes = true;
            }
            buffer.uv_density = primitive.uv_density;
            if (primitive.skin_vertices != null) buffer.rest_box = culling.boxOfVertices(primitive.mesh.vertices);
            // Skinned animation (docs/RENDERING.md → "Animation"): the second
            // vertex buffer `gpu/world_renderer.zig` binds alongside the mesh's
            // own when this primitive's entity carries an `Animator`.
            if (primitive.skin_vertices) |skin_vertices| {
                buffer.skin_vertex_buffer = forward.uploadSkinVerticesTo(self.device, skin_vertices);
            }
            // COLOR_0 (docs/RENDERING.md → "Outlines"): the outline and custom
            // material pipelines' colour slot, when the file painted one.
            if (primitive.colors) |colors| {
                buffer.color_buffer = forward.uploadVertexColorsTo(self.device, colors);
            }
            // The hull normals an `Outline` pushes along: smoothed over the
            // positions, so a flat-shaded (unwelded) model still inks.
            if (primitive.uvs1) |uvs1| buffer.uv_pair_buffer = forward.uploadUvPairsTo(self.device, self.allocator, primitive.mesh.vertices, uvs1);
            buffer.outline_normal_buffer = forward.uploadOutlineNormalsTo(self.device, self.allocator, primitive.mesh.vertices);
            const ordinary = primitive.levels[0..@min(primitive.levels.len, forward.most_levels)];
            buffer.level_count = @intCast(ordinary.len);
            buffer.extra_count = @intCast(primitive.scatter_levels.len);
            var next: usize = 0;
            for ([_]@TypeOf(primitive.levels){ ordinary, primitive.scatter_levels }) |levels| {
                for (levels) |level| {
                    buffer.levels[next] = .{
                        .index_buffer = forward.uploadIndicesTo(self.device, level.indices),
                        .index_count = @intCast(level.indices.len),
                        .err = level.err,
                    };
                    next += 1;
                }
            }
        }
        var texture_count: usize = 0;
        for ([2][]?mip_chain.Chain{ decoded.images, decoded.linear_images }, [2]texture_mod.ColorSpace{ .srgb, .linear }, 0..) |chains, space, half| {
            for (textures[half * chains.len ..][0..chains.len], chains, half * chains.len..) |*slot, chain, at| {
                slot.* = null;
                const pixels = chain orelse continue;
                slot.* = Texture.fromChain(self.device, self.queue, &pixels, space);
                const held = &slot.*.?;
                if (half == 0 and glowsBy(model, at)) held.small = .of(self.allocator, &pixels, .srgb);
                const before = if (at < old.len) if (old[at]) |*there| there.stream else null else null;
                if (pixels.rest != null) self.adopt(.{ .key = key, .chain = &pixels, .before = before }, held);
                if (held.stream) |there| there.standAt(held);
                texture_count += 1;
            }
        }
        for (layers, decoded.layers) |*slot, *maps| {
            slot.* = if (maps.*) |*there| LayerTextures.upload(self.device, self.queue, there) else null;
            if (slot.* != null) texture_count += 1;
        }
        // The chains are on the GPU now; the model itself lives on.
        decoded.freeImages(self.allocator);
        self.noteLoad(key);
        log.info("{s}: {d} primitives, {d} triangles, {d} textures", .{ key, model.primitives.len, model.triangleCount(), texture_count });
        return .{ .model = decoded.model, .buffers = buffers, .textures = textures, .layers = layers, .load = self.loads };
    }

    // ─── Background loading ───────────────────────────────────────────────

    /// Queue a background load of `key` (known to be neither cached nor
    /// pending), reading the sidecar in the job unless `known` settings are
    /// handed in. False when it could not be queued — the caller then loads
    /// inline, so running out of memory here costs a stall, never an asset.
    /// A key that fails the pre-checks is recorded as failed right here.
    fn submit(self: *AssetCache, kind: Kind, key: []const u8, known: ?import_settings.Settings) bool {
        const loader = self.loader orelse return false;
        const map_index = @backingInt(kind);
        const job = self.allocator.create(LoadJob) catch return false;
        job.* = .{
            .allocator = self.allocator,
            .kind = kind,
            .key = &.{},
            .absolute = &.{},
            .reader = self.reader,
            .prepare = self.prepare,
            .settings = known orelse self.settings.get(key) orelse import_settings.default,
        };
        var ready = false;
        defer if (!ready) job.destroy();
        job.prepare.at_once = @max(job.prepare.at_once, self.sideHeld(kind, key));
        job.prepare.original = self.originals.contains(key);
        job.key = self.allocator.dupe(u8, key) catch return false;
        job.absolute = self.absolutePathQuiet(key) orelse return false;
        if (kind.readsSettings() and (known == null and !self.settings.contains(key))) {
            job.sidecar_key = std.fmt.allocPrint(self.allocator, "{s}{s}", .{ key, import_settings.suffix }) catch return false;
            job.sidecar_absolute = self.absolutePathQuiet(job.sidecar_key) orelse return false;
        }
        self.pending[map_index].put(self.allocator, job.key, job) catch return false;
        ready = true;
        loader.submit(&job.node);
        return true;
    }

    /// Queue a fresh load of `key` for every map that holds it or is loading
    /// it (a background hot reload): the entry already there keeps drawing
    /// until the new one lands. The job re-reads the sidecar. True when
    /// anything was queued.
    fn revalidate(self: *AssetCache, key: []const u8) bool {
        var queued = false;
        inline for (comptime std.enums.values(Kind)) |kind| {
            const holds = self.mapFor(kind).contains(key) or self.pending[@backingInt(kind)].contains(key);
            if (holds) {
                self.abandon(kind, key);
                // A name that fails the pre-checks stays failed (and says so
                // again); one that cannot be queued reloads inline.
                if (!precheck(kind, key)) {
                    self.replaceBoxed(TypeOf(kind), self.mapFor(kind), key, null);
                } else if (self.submitFresh(kind, key)) {
                    queued = true;
                } else {
                    self.replaceBoxed(TypeOf(kind), self.mapFor(kind), key, self.loadInline(kind, key));
                }
            }
        }
        return queued;
    }

    /// `submit` with the sidecar always re-read by the job.
    fn submitFresh(self: *AssetCache, kind: Kind, key: []const u8) bool {
        // Hide the cached settings from `submit` so the job reads the file.
        const saved = self.settings.fetchRemove(key);
        defer if (saved) |entry| self.settings.put(self.allocator, entry.key, entry.value) catch self.allocator.free(entry.key);
        return self.submit(kind, key, null);
    }

    fn TypeOf(comptime kind: Kind) type {
        return switch (kind) {
            .texture, .linear_texture, .color_map, .number_map, .single_map, .relief_map, .detail_map, .normal_map => Texture,
            .mesh => MeshAsset,
            .places => PlaceGrid,
            .tilemap => TileGrid,
            .material => MaterialValue,
        };
    }

    /// Stop waiting for the background load of `key` of this kind, if any: a
    /// job not started yet is freed now, one the worker has is marked and
    /// thrown away when it comes back.
    fn abandon(self: *AssetCache, kind: Kind, key: []const u8) void {
        const removed = self.pending[@backingInt(kind)].fetchRemove(key) orelse return;
        self.discard(removed.value);
    }

    fn abandonAll(self: *AssetCache, kind: Kind) void {
        const map = &self.pending[@backingInt(kind)];
        var jobs = map.valueIterator();
        while (jobs.next()) |job| self.discard(job.*);
        map.clearRetainingCapacity();
    }

    fn discard(self: *AssetCache, job: *LoadJob) void {
        if (self.loader) |loader| {
            if (loader.cancel(&job.node)) {
                job.destroy();
                return;
            }
        }
        job.superseded = true;
    }

    /// A background load this frame cannot draw without: finish it now (run
    /// it here if the worker has not started it, else wait) and land it.
    fn finish(self: *AssetCache, job: *LoadJob) void {
        const loader = self.loader.?;
        loader.claim(&job.node, blocking_io.io());
        _ = self.pending[@backingInt(job.kind)].remove(job.key);
        self.land(job);
    }

    /// Upload a finished background load and record it (replacing what the
    /// frame kept drawing meanwhile), then free the job. Moves `generation`,
    /// so everything derived from the old entry — or from "not loaded yet" —
    /// is rebuilt.
    fn land(self: *AssetCache, job: *LoadJob) void {
        defer job.destroy();
        if (job.sidecar_absolute.len > 0) self.putSettings(job.key, job.settings);
        const key = job.key;
        // What nobody can keep is not made either.
        const kept = !job.prepare.original;
        switch (job.kind) {
            inline .texture, .linear_texture, .color_map, .number_map, .single_map, .relief_map, .detail_map, .normal_map => |kind| {
                var uploaded: ?Texture = null;
                if (job.result.texture) |*decoded| {
                    uploaded = self.uploadTexture(kind, key, decoded);
                    if (decoded.uncooked and kept) self.cook(kind, key, decoded.chain.skipped > 0);
                }
                self.replaceBoxed(Texture, self.mapFor(kind), key, uploaded);
            },
            .mesh => {
                var uploaded: ?MeshAsset = null;
                if (job.result.mesh) |decoded| {
                    job.result = .none;
                    if (decoded.uncooked and kept) self.cook(.mesh, key, false);
                    uploaded = self.uploadModel(key, decoded) catch |err| blk: {
                        log.err("{s}: not loaded ({s})", .{ key, @errorName(err) });
                        break :blk null;
                    };
                }
                self.replaceBoxed(MeshAsset, &self.meshes, key, uploaded);
            },
            .places => {
                const grid = job.result.places;
                job.result = .none;
                self.replaceBoxed(PlaceGrid, &self.place_grids, key, grid);
            },
            .tilemap => {
                const grid = job.result.tilemap;
                job.result = .none;
                if (grid) |*loaded| self.noteTilemap(key, loaded);
                self.replaceBoxed(TileGrid, &self.tilemaps, key, grid);
            },
            .material => {
                const parsed = job.result.material;
                if (parsed != null) self.noteMaterial(key);
                self.replaceBoxed(MaterialValue, &self.materials, key, parsed);
            },
        }
        self.landed +%= 1;
        self.generation +%= 1;
    }

    // ─── Invalidation ─────────────────────────────────────────────────────

    /// Forget `name` (any form) and every mesh whose external buffers or
    /// images resolved to it, or that borrows clips from it, so the next use
    /// reloads from disk. Loading in the background, the reload is queued now
    /// and the old entry keeps drawing until it lands.
    pub fn invalidate(self: *AssetCache, name: []const u8) void {
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const key = keyOf(&buffer, name) orelse return;
        // Editing `crate.png.import.json` changes how `crate.png` is READ, so
        // the asset itself has to be dropped, not the sidecar entry alone; a
        // file of poses or of borrowed clips gives its model more of them.
        if (import_settings.assetOfSidecar(key) orelse kept_clips.modelOf(key)) |asset| {
            var asset_buffer: [asset_path.max_path_len]u8 = undefined;
            const owned = std.fmt.bufPrint(&asset_buffer, "{s}", .{asset}) catch return;
            if (self.loading == .synchronous) self.dropSettings(owned);
            self.invalidate(owned);
            return;
        }
        self.generation +%= 1;
        // It is there now, or will not come: read as any other file.
        if (self.expected.fetchRemove(key)) |removed| self.allocator.free(removed.key);
        if (self.cooker) |cooker| cooker.forget(key);
        // It may be another picture now, of which nothing is spoiled.
        if (self.originals.fetchRemove(key)) |gone| self.allocator.free(gone.key);
        if (self.loading == .background) {
            self.invalidateInBackground(key);
            return;
        }
        for (std.enums.values(Kind)) |kind| self.abandon(kind, key);
        self.dropSettings(key);
        // Anything about to be released may be bound by a memoized group.
        self.dropMaterialGroups();
        if (self.meshes.fetchRemove(key)) |removed| {
            self.destroyBoxed(MeshAsset, removed.value);
            self.allocator.free(removed.key);
            log.info("{s}: dropped from the mesh cache", .{key});
        }
        for (self.textureMaps()) |map| {
            if (map.fetchRemove(key)) |removed| {
                self.destroyBoxed(Texture, removed.value);
                self.allocator.free(removed.key);
                log.info("{s}: dropped from the texture cache", .{key});
            }
        }
        if (self.place_grids.fetchRemove(key)) |removed| {
            self.destroyBoxed(PlaceGrid, removed.value);
            self.allocator.free(removed.key);
        }
        if (self.tilemaps.fetchRemove(key)) |removed| {
            self.destroyBoxed(TileGrid, removed.value);
            self.allocator.free(removed.key);
            log.info("{s}: dropped from the tilemap cache", .{key});
        }
        if (self.materials.fetchRemove(key)) |removed| {
            self.destroyBoxed(MaterialValue, removed.value);
            self.allocator.free(removed.key);
            log.info("{s}: dropped from the material cache", .{key});
        }
        // Meshes that pulled this file in as an external buffer or image.
        var dependents: std.ArrayList([]const u8) = .empty;
        defer dependents.deinit(self.allocator);
        self.collectDependents(key, &dependents) catch return;
        for (dependents.items) |dependent| {
            self.abandon(.mesh, dependent);
            const removed = self.meshes.fetchRemove(dependent) orelse continue;
            self.destroyBoxed(MeshAsset, removed.value);
            log.info("{s}: dropped from the mesh cache ({s} changed)", .{ removed.key, key });
            self.allocator.free(removed.key);
        }
    }

    /// The background half of `invalidate`: queue the reloads, keep drawing.
    fn invalidateInBackground(self: *AssetCache, key: []const u8) void {
        var dependents: std.ArrayList([]const u8) = .empty;
        defer dependents.deinit(self.allocator);
        // Collected before anything is queued, while every key is stable.
        self.collectDependents(key, &dependents) catch {};
        const queued = self.revalidate(key);
        // Nothing of it was loaded: the settings are all there is to forget.
        if (!queued) self.dropSettings(key);
        if (queued) log.info("{s}: reloading in the background", .{key});
        for (dependents.items) |dependent| {
            var dependent_buffer: [asset_path.max_path_len]u8 = undefined;
            const copy = std.fmt.bufPrint(&dependent_buffer, "{s}", .{dependent}) catch continue;
            _ = self.revalidate(copy);
            log.info("{s}: reloading in the background ({s} changed)", .{ copy, key });
        }
    }

    /// The keys of every loaded mesh that pulled `key` in as an external
    /// buffer or image, or borrows its clips. The slices are the map's own keys.
    fn collectDependents(self: *AssetCache, key: []const u8, out: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
        var iter = self.meshes.iterator();
        while (iter.next()) |entry| {
            const asset = entry.value_ptr.* orelse continue;
            if (dependsOn(entry.key_ptr.*, asset.model.dependencies, key) or kept_clips.borrowsFrom(&asset.model, key)) try out.append(self.allocator, entry.key_ptr.*);
        }
    }

    fn dropSettings(self: *AssetCache, key: []const u8) void {
        if (self.settings.fetchRemove(key)) |removed| self.allocator.free(removed.key);
    }

    /// Whether one of `dependencies` (paths relative to the mesh at `mesh_key`,
    /// already decoded and `/`-separated by `gltf.externalPath`) names `target`
    /// (a canonical project-relative path).
    fn dependsOn(mesh_key: []const u8, dependencies: []const []const u8, target: []const u8) bool {
        const dir = std.fs.path.dirnamePosix(mesh_key) orelse "";
        for (dependencies) |dependency| {
            var buffer: [asset_path.max_path_len]u8 = undefined;
            const joined = std.fmt.bufPrint(&buffer, "{s}/{s}", .{ dir, dependency }) catch continue;
            std.mem.replaceScalar(u8, joined, '\\', '/');
            const trimmed = if (std.mem.startsWith(u8, joined, "./")) joined[2..] else joined;
            if (std.mem.eql(u8, trimmed, target)) return true;
        }
        return false;
    }

    /// The whole text of a small project file the renderer reads itself — a
    /// custom material's WGSL, a `.cube` LUT (docs/RENDERING.md → "Custom
    /// materials", "Stylized post") — through this cache's reader and root,
    /// at most `limit` bytes, or null (logged) when it cannot be read. Read
    /// synchronously: these are a few kilobytes, and what they build (a
    /// pipeline, a 3D texture) is cached by the caller until `invalidate`.
    /// Caller frees with `allocator`.
    pub fn readText(self: *AssetCache, allocator: Allocator, name: []const u8, limit: usize) ?[]u8 {
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const key = keyOf(&buffer, name) orelse {
            log.warn("{s}: not a valid asset path", .{name});
            return null;
        };
        const absolute = self.absolutePath(key) orelse return null;
        defer self.allocator.free(absolute);
        return self.reader.read(blocking_io.io(), allocator, absolute, limit) catch |err| {
            log.warn("{s}: cannot read ({s})", .{ key, @errorName(err) });
            return null;
        };
    }

    /// Read a text asset whose caller reports the error once with a source line.
    pub fn readTextQuiet(self: *AssetCache, allocator: Allocator, name: []const u8, limit: usize) ?[]u8 {
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const key = keyOf(&buffer, name) orelse return null;
        const absolute = self.absolutePathQuiet(key) orelse return null;
        defer self.allocator.free(absolute);
        return self.reader.read(blocking_io.io(), allocator, absolute, limit) catch null;
    }

    /// `absolutePath` without the log lines — for a file that is *expected* to
    /// be missing most of the time (a sidecar).
    fn absolutePathQuiet(self: *AssetCache, key: []const u8) ?[]u8 {
        if (self.root.len == 0) return null;
        if (asset_path.escapesProject(key)) return null;
        return std.fs.path.join(self.allocator, &.{ self.root, key }) catch null;
    }

    fn absolutePath(self: *AssetCache, key: []const u8) ?[]u8 {
        if (self.root.len == 0) {
            log.warn("{s}: the renderer has no project root; assets cannot load", .{key});
            return null;
        }
        if (asset_path.escapesProject(key)) {
            log.err("{s}: asset paths cannot leave the project (..)", .{key});
            return null;
        }
        return std.fs.path.join(self.allocator, &.{ self.root, key }) catch null;
    }
};

test {
    _ = @import("cache_tests.zig");
    // Synchronous loading draws byte for byte what it drew before the
    // background loader existed (hashes captured on the commit before it).
    _ = @import("sync_identity_tests.zig");
    // Background loading: the placeholder, the slow disk, the readback, the
    // hot reload and the digest that must not notice any of it.
    _ = @import("async_render_tests.zig");
    // Streaming a big tile map: bounded memory and frame time, pixel-exact.
    _ = @import("tilemap_stream_render_tests.zig");
    // `texture.zig` is reached only from here, so its tests need naming.
    _ = texture_mod;
}
