//! **Every CPU step of loading an asset, and none of the GPU ones** — reading
//! the file, decoding the picture and building its mip chain, parsing the glTF
//! with its import sidecar applied (and decoding the images inside it),
//! parsing a tile map or a material file (docs/ASSETS.md → "Loading in the
//! background").
//!
//! These are the functions the renderer's cache (`assets/cache.zig`) runs
//! either inline — synchronous loading, what tests, `zigame screenshot`,
//! `bench`, replays and the web build use — or on the background loader's
//! thread (`assets/loader.zig`). One implementation for both is what makes
//! them end in the same picture, byte for byte (`sync_identity_tests.zig`): the
//! only thing that differs is which thread
//! calls them, and then the cache uploads the result on the render thread.
//!
//! Core tier: no GPU, no global state. Every file is read through a `Reader`
//! with the calling thread's `std.Io`, which is the seam a test uses to hand
//! the loader a slow disk (`async_render_tests.zig`). Failures are logged here
//! in the words the cache always used and answered with null — nothing in
//! loading an asset may fail a frame.
const std = @import("std");
const picture = @import("../image/picture.zig");
const relief = @import("../image/relief.zig");
const detail_map = @import("detail_map.zig");
const gltf = @import("gltf.zig");
const tilemap = @import("tilemap.zig");
const import_settings = @import("import_settings.zig");
const kept_clips = @import("../animation/kept_clips.zig");
const cooked = @import("cooked.zig");
const texture_cook = @import("texture_cook.zig");
const material_file = @import("material_file.zig");
const layer_maps = @import("layer_maps.zig");
const LayerMaps = layer_maps.LayerMaps;
const mesh_levels = @import("mesh_levels.zig");
const pose_bounds = @import("pose_bounds.zig");
const mesh_prepare = @import("mesh_prepare.zig");
const morph_lists = @import("morph_lists.zig");
const mip_chain = @import("mip_chain.zig");
const surface_layers = @import("surface_layers.zig");
const uv_density = @import("uv_density.zig");
const log = @import("../util/log.zig").scoped(.assets);

const Allocator = std.mem.Allocator;

/// Longest tile-index text file the cache reads in one go: a 4096 x 4096 map
/// (`tilemap.max_dimension`) of five-digit indices and their commas.
pub const max_tilemap_bytes: usize = 128 * 1024 * 1024;

/// How a file's bytes are fetched. The default reads the disk; a test swaps
/// in one that blocks, fails or counts.
pub const Reader = struct {
    ctx: ?*anyopaque = null,
    readFn: *const fn (ctx: ?*anyopaque, io: std.Io, allocator: Allocator, path: []const u8, limit: usize) anyerror![]u8 = readDisk,
    /// Fills `buffer` from `offset` on and says how much of it there was. A
    /// reader without one reads the whole file each time.
    rangeFn: ?*const fn (ctx: ?*anyopaque, io: std.Io, path: []const u8, buffer: []u8, offset: u64) anyerror!usize = null,

    /// The disk, through `std.Io.Dir.cwd()`.
    pub const disk: Reader = .{ .rangeFn = readDiskRange };

    /// The whole file at `path` (absolute), at most `limit` bytes, allocated
    /// with `allocator`.
    pub fn read(self: Reader, io: std.Io, allocator: Allocator, path: []const u8, limit: usize) anyerror![]u8 {
        return self.readFn(self.ctx, io, allocator, path, limit);
    }

    /// The part of the file at `path` that starts at `offset`, as much of it
    /// as `buffer` holds and the file has: how many bytes that was.
    pub fn range(self: Reader, io: std.Io, allocator: Allocator, path: []const u8, buffer: []u8, offset: u64, limit: usize) anyerror!usize {
        if (self.rangeFn) |read_range| return read_range(self.ctx, io, path, buffer, offset);
        const bytes = try self.read(io, allocator, path, limit);
        defer allocator.free(bytes);
        if (offset >= bytes.len) return 0;
        const found = bytes[@intCast(offset)..];
        const length = @min(found.len, buffer.len);
        @memcpy(buffer[0..length], found[0..length]);
        return length;
    }

    fn readDisk(ctx: ?*anyopaque, io: std.Io, allocator: Allocator, path: []const u8, limit: usize) anyerror![]u8 {
        _ = ctx;
        return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(limit));
    }

    fn readDiskRange(ctx: ?*anyopaque, io: std.Io, path: []const u8, buffer: []u8, offset: u64) anyerror!usize {
        _ = ctx;
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        return file.readPositionalAll(io, buffer, offset);
    }
};

/// What a load does beyond reading, so the GPU has less to do (docs/ASSETS.md →
/// "Made ready for the GPU").
pub const Prepare = struct {
    /// Put each mesh in the order the GPU draws fastest (`mesh_prepare.zig`).
    /// The picture is the same one; a test turns it off to show that.
    arrange: bool = true,
    /// Make each mesh's detail levels (`mesh_levels.zig`) — for a host that
    /// draws frame after frame; a still picture is the full mesh.
    levels: bool = false,
    /// Add small silhouettes to the levels of models in a scene with scatter.
    scatter: bool = false,
    /// Whether a material's pictures come as blocks (`texture_cook.zig`).
    textures: texture_cook.Mode = .exact,
    /// A picture whose levels are kept brings none larger than this many
    /// pixels a side at first (`gpu/texture_stream.zig` fetches the rest).
    at_once: u32 = texture_cook.everything,
    /// Measure how closely each mesh packs its pictures, for their levels.
    uv_density: bool = false,
    /// List the shapes of a part point by point, for a card that moves them.
    shapes: bool = false,
    /// Keep nothing new in the project's folder: a shipped game never writes
    /// into its own.
    read_only: bool = false,
    /// Take nothing that was kept of this file: it is spoiled.
    original: bool = false,
    /// How many threads make one picture's blocks, for a caller that waits.
    threads: u8 = 1,
};

/// Where one load reads from and how: the thread's `Io`, the reader and the
/// allocator every result is made with.
pub const Source = struct {
    io: std.Io,
    reader: Reader = .disk,
    allocator: Allocator,
    prepare: Prepare = .{},
    /// Set on another thread, it ends the making of compressed textures early.
    stop: ?*const std.atomic.Value(bool) = null,
    /// A game being packaged (its root, with a separator at the end): what this
    /// load takes from the project's cooked files or adds to them goes there too.
    carry: ?[]const u8 = null,
};

// ─── Import settings ───────────────────────────────────────────────────────

/// The sidecar at `sidecar_absolute` (the asset's `<file>.import.json`), or
/// the defaults when there is none. One that does not parse is logged — as
/// `display`, the project-relative name — and answers the defaults too: a
/// typo in a settings file must never stop an asset from appearing.
pub fn readSettings(source: Source, sidecar_absolute: []const u8, display: []const u8) import_settings.Settings {
    const bytes = source.reader.read(source.io, source.allocator, sidecar_absolute, import_settings.max_bytes) catch return import_settings.default;
    defer source.allocator.free(bytes);
    var diag = import_settings.Diag{};
    return import_settings.parse(source.allocator, bytes, &diag) catch {
        log.warn("{s}: {s}; using the default import settings", .{ display, diag.message() });
        return import_settings.default;
    };
}

/// The colour space a slot's request resolves to: the sidecar overrides it
/// when it names one, because "this file is data, not colour" is a property
/// of the file that only the person who made it knows.
pub fn encodingFor(settings: import_settings.Settings, requested: mip_chain.Encoding) mip_chain.Encoding {
    return switch (settings.color_space) {
        .auto => requested,
        .srgb => .srgb,
        .linear => .linear,
    };
}

// ─── Textures ──────────────────────────────────────────────────────────────

/// A picture decoded and its mip chain built, ready for `Texture.fromChain`.
pub const DecodedTexture = struct {
    chain: mip_chain.Chain,
    /// The colour space it is uploaded in (the slot's, or the sidecar's).
    encoding: mip_chain.Encoding,
    /// Blocks could be made of it and were not (`Mode.kept`).
    uncooked: bool = false,

    pub fn deinit(self: *DecodedTexture, allocator: Allocator) void {
        self.chain.deinit(allocator);
        self.* = undefined;
    }
};

/// Read and decode the picture at `absolute` (`key` is its project-relative name,
/// for the log) for a slot asking for `requested`, with `settings` deciding
/// the colour space and whether the chain is built. Null when it cannot be
/// read or decoded (logged).
pub fn decodeTexture(
    source: Source,
    key: []const u8,
    absolute: []const u8,
    settings: import_settings.Settings,
    requested: mip_chain.Encoding,
) ?DecodedTexture {
    return decodePicture(source, key, absolute, settings, encodingFor(settings, requested), null);
}

/// `decodeTexture` for a picture a material wears as `role`: in blocks where
/// `source.prepare` asks for them.
pub fn decodeMap(
    source: Source,
    key: []const u8,
    absolute: []const u8,
    settings: import_settings.Settings,
    role: texture_cook.Role,
) ?DecodedTexture {
    return decodePicture(source, key, absolute, settings, encodingFor(settings, role.encoding()), role);
}

fn decodePicture(
    source: Source,
    key: []const u8,
    absolute: []const u8,
    settings: import_settings.Settings,
    encoding: mip_chain.Encoding,
    role: ?texture_cook.Role,
) ?DecodedTexture {
    const allocator = source.allocator;
    const store = cooked.Store.of(source, key, absolute);
    var link: ?texture_cook.Link = null;
    if (makingOf(source, store, role, encoding, settings)) |making| {
        link = .of(store.?, key, absolute, role.?, making);
        // Known already: the picture itself is not read.
        if (link) |*known| if (!source.prepare.original) if (known.follow(allocator)) |target| {
            const work = texture_cook.Work{ .store = store.?, .role = role.?, .key = target };
            if (work.fetch(allocator, source.prepare.at_once)) |chain| return .{ .chain = chain, .encoding = encoding };
        };
    }
    const bytes = source.reader.read(source.io, allocator, absolute, gltf.max_file_bytes) catch |err| {
        log.err("{s}: cannot read ({s})", .{ key, @errorName(err) });
        return null;
    };
    defer allocator.free(bytes);
    var out = DecodedTexture{ .chain = undefined, .encoding = encoding };
    out.chain = chainOf(source, store, bytes, role, encoding, settings, &out.uncooked) catch |err| {
        if (err != error.Stopped) log.err("{s}: {s}", .{ key, picture.explain(bytes, @errorCast(err)) });
        return null;
    };
    if (tooBig(&out.chain)) |big| log.warn("{s}: {f}", .{ key, big });
    if (link) |*new| if (out.chain.rest) |*rest| new.make(allocator, bytes, rest.key);
    return out;
}

/// How the levels of a picture worn as `role` are made and kept, or null when
/// this load takes it as its file has it.
fn makingOf(source: Source, store: ?cooked.Store, role: ?texture_cook.Role, encoding: mip_chain.Encoding, settings: import_settings.Settings) ?texture_cook.Making {
    const worn = role orelse return null;
    if (store == null or source.prepare.textures == .exact or settings.filter == .nearest) return null;
    if (encoding != worn.encoding() and worn == .normal) return null;
    return .{ .encoding = encoding, .mips = settings.mipmaps, .compress = settings.compress };
}

/// The picture `chain` was halved from, when that was longer than a texture may be.
fn tooBig(chain: *const mip_chain.Chain) ?mip_chain.TooBig {
    const whole = chain.whole orelse return null;
    return .of(whole[0], whole[1]);
}

/// The chain of one picture, `encoded` as its file has it. With a `role` and a
/// load that wants blocks they come from `store`, or are made here.
fn chainOf(
    source: Source,
    store: ?cooked.Store,
    encoded: []const u8,
    role: ?texture_cook.Role,
    encoding: mip_chain.Encoding,
    settings: import_settings.Settings,
    uncooked: *bool,
) (picture.DecodeError || error{Stopped})!mip_chain.Chain {
    const allocator = source.allocator;
    const making = makingOf(source, store, role, encoding, settings);
    const work: ?texture_cook.Work = if (making) |how| .of(store.?, encoded, role.?, how) else null;
    if (work) |*job| if (!source.prepare.original) if (job.fetch(allocator, source.prepare.at_once)) |chain| return chain;
    const image = if (role == .relief) try heightsOf(allocator, encoded) else try picture.decode(allocator, encoded);
    var chain = try mip_chain.build(allocator, image.rgba, image.width, image.height, encoding, settings.mipmaps);
    errdefer chain.deinit(allocator);
    if (role == .detail) try detail_map.spread(allocator, &chain);
    if (work == null or !texture_cook.worthKeeping(chain.width(), chain.height())) return chain;
    if (source.prepare.textures == .kept) {
        uncooked.* = true;
        return chain;
    }
    const made = try work.?.make(allocator, &chain, true, source.stop);
    if (made.blocks) |blocks| {
        const whole = chain.whole;
        chain.deinit(allocator);
        chain = blocks;
        chain.whole = whole;
    }
    if (made.rest) |rest| {
        chain.rest = rest;
        chain.drop(allocator, rest.table.firstWithin(source.prepare.at_once));
    } else {
        // A folder nobody may write to, a full disk: there is no file to read
        // its levels from.
        uncooked.* = true;
    }
    return chain;
}

/// The heights of a normal map's file (docs/RENDERING.md → "Depth in a
/// surface").
fn heightsOf(allocator: Allocator, encoded: []const u8) picture.DecodeError!picture.Image {
    const normals = try picture.decode(allocator, encoded);
    defer allocator.free(normals.rgba);
    return relief.fromNormals(allocator, &normals);
}

// ─── Models ────────────────────────────────────────────────────────────────

/// A glTF parsed with its sidecar's model keys applied, and a mip chain per
/// image its materials wear, in the colour space of the map it is (null where
/// nothing wears it so, or it is missing or cannot be decoded).
pub const DecodedModel = struct {
    model: gltf.Model,
    /// The images worn as colours (base colour, emissive), as sRGB; indexed
    /// like `model.images`.
    images: []?mip_chain.Chain,
    /// Blocks could be made of one and were not (`Mode.kept`).
    uncooked: bool = false,
    /// The images worn as numbers (metallic-roughness, normal, occlusion), as
    /// linear; indexed the same way. One worn as both is in both.
    linear_images: []?mip_chain.Chain,
    /// The pictures of each material's layers (a clear coat, glass), by
    /// material; null for one whose layers read none.
    layers: []?LayerMaps = &.{},
    /// The shapes of each primitive that the graphics card moves
    /// (`morph_lists.zig`), by primitive; empty when there is none.
    shapes: []?morph_lists.Lists = &.{},

    pub fn deinit(self: *DecodedModel, allocator: Allocator) void {
        self.freeImages(allocator);
        self.model.deinit();
        self.* = undefined;
    }

    /// Release what only the GPU reads, once it is there: the pictures and the
    /// shapes' lists.
    pub fn freeImages(self: *DecodedModel, allocator: Allocator) void {
        freeChains(allocator, self.images);
        freeChains(allocator, self.linear_images);
        freeLayers(allocator, self.layers);
        freeShapes(allocator, self.shapes);
        self.shapes = &.{};
        self.images = &.{};
        self.linear_images = &.{};
        self.layers = &.{};
    }

    /// How many textures it makes.
    pub fn textureCount(self: *const DecodedModel) usize {
        var count: usize = 0;
        for (self.images, self.linear_images) |color, linear| count += @as(usize, @intFromBool(color != null)) + @intFromBool(linear != null);
        for (self.layers) |*slot| if (slot.*) |*maps| {
            count += @as(usize, @intFromBool(maps.colors.len > 0)) + @intFromBool(maps.numbers.len > 0);
        };
        return count;
    }
};

fn freeChains(allocator: Allocator, chains: []?mip_chain.Chain) void {
    for (chains) |*slot| if (slot.*) |*chain| chain.deinit(allocator);
    allocator.free(chains);
}

/// Whether `material` would look different without its `map`.
fn wearsMap(material: *const gltf.Material, map: gltf.Map) bool {
    return switch (map) {
        .emissive => material.emissive[0] + material.emissive[1] + material.emissive[2] > 0,
        .normal => material.normal_scale != 0 and !material.unlit,
        .occlusion => material.occlusion_strength > 0 and !material.unlit,
        .metallic_roughness => !material.unlit,
        .base_color => true,
        // The layers' go into arrays of their own (`decodeLayers`).
        else => false,
    };
}

/// What the materials wear image `index` as.
fn wornAs(model: *const gltf.Model, index: u32) struct { color: bool, numbers: ?texture_cook.Role } {
    var color = false;
    var numbers: ?texture_cook.Role = null;
    for (model.materials) |*material| {
        for (std.enums.values(gltf.Map)) |map| {
            const worn = material.imageOf(map) orelse continue;
            if (worn != index or !wearsMap(material, map)) continue;
            if (map.isColor()) {
                color = true;
                continue;
            }
            const role: texture_cook.Role = switch (map) {
                .normal => .normal,
                .occlusion => .single,
                else => .numbers,
            };
            // Worn as two things, it keeps all of its numbers.
            numbers = if (numbers == null or numbers == role) role else .numbers;
        }
    }
    return .{ .color = color, .numbers = numbers };
}

/// Read and parse the model at `absolute` (external buffers and images
/// resolve against its directory, through the same reader), apply the
/// sidecar's `scale` / `up_axis` / `merge`, and decode every image worn. Null
/// when it cannot load (logged, as `key`).
pub fn decodeModel(
    source: Source,
    key: []const u8,
    absolute: []const u8,
    settings: import_settings.Settings,
) ?DecodedModel {
    const allocator = source.allocator;
    var diag = gltf.Diag{};
    const bytes = source.reader.read(source.io, allocator, absolute, gltf.max_file_bytes) catch |err| {
        diag.set("cannot read {s} ({s})", .{ absolute, @errorName(err) });
        log.err("{s}: {s}", .{ key, diag.message() });
        return null;
    };
    defer allocator.free(bytes);
    var resolver = ReaderResolver{ .dir = std.fs.path.dirname(absolute) orelse ".", .source = source };
    const model = gltf.parse(allocator, bytes, resolver.resolver(), &diag) catch |err| {
        const detail = if (diag.message().len > 0) diag.message() else @errorName(err);
        log.err("{s}: {s}", .{ key, detail });
        return null;
    };
    return finishModel(source, key, absolute, settings, model) catch |err| {
        log.err("{s}: not loaded ({s})", .{ key, @errorName(err) });
        return null;
    };
}

/// `kept_clips.Files` over this load's reader.
fn readBeside(ctx: ?*const anyopaque, allocator: Allocator, path: []const u8, limit: usize) ?[]u8 {
    const source: *const Source = @ptrCast(@alignCast(ctx.?));
    return source.reader.read(source.io, allocator, path, limit) catch null;
}

/// The half of `decodeModel` after the parse. **Takes ownership of
/// `parsed`**: it ends up in the result, or it is released here.
///
/// ⚠ A separate function because `decodeModel` returns an OPTIONAL, and an
/// `errdefer` only runs when its function returns an ERROR: an `errdefer
/// model.deinit()` inside `decodeModel` would never run, and every allocation
/// failure after the parse would leak the whole model (found by the cache's
/// failing-allocator sweep in `cache_tests.zig`, when this lived there).
fn finishModel(source: Source, key: []const u8, absolute: []const u8, settings: import_settings.Settings, parsed: gltf.Model) gltf.Error!DecodedModel {
    const allocator = source.allocator;
    var model = parsed;
    errdefer model.deinit();
    var left_out = model.notes.lines();
    while (left_out.next()) |line| log.warn("{s}: {s}", .{ key, line });
    // The sidecar's model keys (scale, up axis, merge) BEFORE the upload: a
    // merge changes how many buffers there are, and the placement is what
    // `gpu/world_renderer.zig` composes with the entity's matrix.
    try model.applyImport(settings.modelImport());
    try kept_clips.addTo(.{ .ctx = &source, .readFn = readBeside }, allocator, absolute, key, &model);
    if (source.prepare.arrange) _ = try mesh_prepare.arrange(allocator, &model);
    if (source.prepare.levels and settings.detail_levels) try mesh_levels.attach(allocator, &model, cooked.Store.of(source, key, absolute));
    if (source.prepare.uv_density) {
        for (model.primitives) |*primitive| {
            primitive.uv_density[0] = uv_density.of(primitive.mesh.vertices, primitive.mesh.indices);
            if (primitive.uvs1) |uvs1| primitive.uv_density[1] = uv_density.ofLayout(primitive.mesh.vertices, uvs1, primitive.mesh.indices);
        }
    }
    for (model.primitives) |*primitive| {
        if (primitive.mesh.vertices.len == 0) continue;
        var bounds = gltf.Bounds.empty;
        for (primitive.mesh.vertices) |vertex| bounds.include(.{ vertex.px, vertex.py, vertex.pz });
        primitive.local_bounds = bounds;
    }
    if (source.prepare.scatter and source.prepare.levels and settings.detail_levels)
        try @import("scatter_levels.zig").attach(allocator, &model);
    try pose_bounds.attach(allocator, &model);
    const shapes = try shapeLists(source, key, &model);
    errdefer freeShapes(allocator, shapes);
    const images = try allocator.alloc(?mip_chain.Chain, model.images.len);
    @memset(images, null);
    errdefer freeChains(allocator, images);
    const linear_images = try allocator.alloc(?mip_chain.Chain, model.images.len);
    @memset(linear_images, null);
    const store = cooked.Store.of(source, key, absolute);
    var uncooked = false;
    for (images, linear_images, model.images, 0..) |*color_slot, *linear_slot, image, index| {
        const worn = wornAs(&model, @intCast(index));
        if (!worn.color and worn.numbers == null) continue;
        const encoded = image.bytes orelse continue;
        // The mesh file's own sidecar decides whether its images are mipped.
        for ([_]?texture_cook.Role{ if (worn.color) .color else null, worn.numbers }, [_]*?mip_chain.Chain{ color_slot, linear_slot }) |wanted, slot| {
            const role = wanted orelse continue;
            slot.* = chainOf(source, store, encoded, role, role.encoding(), settings, &uncooked) catch |err| {
                if (err != error.Stopped) log.warn("{s}: image {d} \"{s}\" is {s}; what wears it is drawn without it", .{ key, index, image.name, picture.explain(encoded, @errorCast(err)) });
                break;
            };
            if (tooBig(&slot.*.?)) |big| log.warn("{s}: image {d} \"{s}\": {f}", .{ key, index, image.name, big });
        }
    }
    const layers: []?LayerMaps = decodeLayers(source, store, key, settings, &model, &uncooked) catch &.{};
    return .{ .model = model, .images = images, .linear_images = linear_images, .layers = layers, .shapes = shapes, .uncooked = uncooked };
}

fn freeShapes(allocator: Allocator, shapes: []?morph_lists.Lists) void {
    for (shapes) |*slot| if (slot.*) |*lists| lists.deinit(allocator);
    allocator.free(shapes);
}

/// The lists of each primitive whose shapes the card moves. A part that has too
/// much for the card's buffers stays with the processor, and the log says so.
fn shapeLists(source: Source, key: []const u8, model: *const gltf.Model) error{OutOfMemory}![]?morph_lists.Lists {
    const allocator = source.allocator;
    if (!source.prepare.shapes) return &.{};
    var shapes: []?morph_lists.Lists = &.{};
    errdefer freeShapes(allocator, shapes);
    for (model.primitives, 0..) |*primitive, index| switch (morph_lists.wayOf(primitive)) {
        .processor => {},
        .too_large => |much| log.warn("{s}: the shapes of \"{s}\" are too much for one of the graphics card's buffers ({d} MB, {d} vertices): the processor moves them, which takes longer", .{ key, primitive.name, much.bytes >> 20, much.vertices }),
        .card => {
            if (shapes.len == 0) {
                shapes = try allocator.alloc(?morph_lists.Lists, model.primitives.len);
                @memset(shapes, null);
            }
            shapes[index] = try .of(allocator, &primitive.morph.?, primitive.mesh.vertices.len);
        },
    };
    return shapes;
}

fn freeLayers(allocator: Allocator, layers: []?LayerMaps) void {
    for (layers) |*slot| if (slot.*) |*maps| maps.deinit(allocator);
    allocator.free(layers);
}

/// Each material's layer maps. A model without any allocates nothing; one with
/// no memory for them is drawn without them.
fn decodeLayers(source: Source, store: ?cooked.Store, key: []const u8, settings: import_settings.Settings, model: *const gltf.Model, uncooked: *bool) error{ OutOfMemory, Stopped }![]?LayerMaps {
    const allocator = source.allocator;
    for (model.materials) |*material| {
        if (readsLayerMaps(material)) break;
    } else return &.{};
    var shelf = PictureShelf{ .allocator = allocator, .key = key, .images = model.images, .pictures = try allocator.alloc(PictureShelf.Slot, model.images.len) };
    @memset(shelf.pictures, .untried);
    defer shelf.deinit();
    const layers = try allocator.alloc(?LayerMaps, model.materials.len);
    @memset(layers, null);
    errdefer freeLayers(allocator, layers);
    for (layers, model.materials) |*slot, *material| {
        slot.* = try LayerMaps.build(allocator, material, .{ .ctx = &shelf, .pictureFn = PictureShelf.levelOf }, settings.mipmaps);
        const place = store orelse continue;
        if (!settings.compress or settings.filter == .nearest) continue;
        if (slot.*) |*maps| {
            const want = texture_cook.ArrayWork{ .store = place, .mode = source.prepare.textures, .mips = settings.mipmaps, .stop = source.stop, .uncooked = uncooked };
            try want.settle(allocator, maps.colors, &(@as([layer_maps.max_pictures]texture_cook.Role, @splat(.color))));
            try want.settle(allocator, maps.numbers, &maps.numberRoles());
        }
    }
    return layers;
}

fn readsLayerMaps(material: *const gltf.Material) bool {
    for (surface_layers.Layer.named_maps) |named| if (material.imageOf(named.map) != null) return true;
    return false;
}

/// A model's images decoded once each, however many materials' layers read them.
const PictureShelf = struct {
    allocator: Allocator,
    key: []const u8,
    images: []const gltf.Image,
    pictures: []Slot,

    const Slot = union(enum) { untried, missing, there: mip_chain.Level };

    fn deinit(self: *PictureShelf) void {
        for (self.pictures) |slot| switch (slot) {
            .there => |level| self.allocator.free(level.rgba),
            else => {},
        };
        self.allocator.free(self.pictures);
    }

    fn levelOf(ctx: *anyopaque, index: u32) ?mip_chain.Level {
        const self: *PictureShelf = @ptrCast(@alignCast(ctx));
        const slot = &self.pictures[index];
        if (slot.* == .untried) slot.* = if (self.decode(index)) |level| .{ .there = level } else .missing;
        return if (slot.* == .there) slot.there else null;
    }

    fn decode(self: *PictureShelf, index: u32) ?mip_chain.Level {
        const image = self.images[index];
        const encoded = image.bytes orelse return null;
        const decoded = picture.decode(self.allocator, encoded) catch |err| {
            log.warn("{s}: image {d} \"{s}\" is {s}; what wears it is drawn without it", .{ self.key, index, image.name, picture.explain(encoded, err) });
            return null;
        };
        if (mip_chain.TooBig.of(decoded.width, decoded.height)) |big| log.warn("{s}: image {d} \"{s}\": {f}", .{ self.key, index, image.name, big });
        return .{ .width = decoded.width, .height = decoded.height, .rgba = decoded.rgba };
    }
};

/// External buffers and images of a `.gltf`, read through the same `Reader`
/// and `Io` as the file itself. The paths are the ones `gltf.externalPath`
/// accepted, so it joins and reads: decoding one again would turn
/// `%252e%252e` into a `..` the check never saw.
pub const ReaderResolver = struct {
    dir: []const u8,
    source: Source,

    pub fn resolver(self: *ReaderResolver) gltf.Resolver {
        return .{ .ctx = self, .loadFn = load };
    }

    fn load(ctx: *anyopaque, allocator: Allocator, relative: []const u8) anyerror![]u8 {
        const self: *ReaderResolver = @ptrCast(@alignCast(ctx));
        const path = try std.fs.path.join(allocator, &.{ self.dir, relative });
        defer allocator.free(path);
        return self.source.reader.read(self.source.io, allocator, path, gltf.max_file_bytes);
    }
};

// ─── Tile maps and material files ──────────────────────────────────────────

/// Read and parse a `Tilemap.map` text file. Null when it cannot load or parse
/// (logged). No extension is required: the content is either a valid grid or
/// it is not, and the parser's own errors already name what is wrong.
pub fn decodeTilemap(source: Source, key: []const u8, absolute: []const u8) ?tilemap.TileGrid {
    const allocator = source.allocator;
    const bytes = source.reader.read(source.io, allocator, absolute, max_tilemap_bytes) catch |err| {
        log.err("{s}: cannot read ({s})", .{ key, @errorName(err) });
        return null;
    };
    defer allocator.free(bytes);
    var diag = tilemap.Diag{};
    return tilemap.parseDiag(allocator, bytes, &diag) catch |err| {
        const detail = if (diag.message().len > 0) diag.message() else @errorName(err);
        log.err("{s}: not a valid tile-index file ({s}: {s})", .{ key, @errorName(err), detail });
        return null;
    };
}

/// Decode and index local transforms alongside model loads.
pub fn decodePlaces(source: Source, key: []const u8, absolute: []const u8) ?@import("places.zig").Grid {
    const places = @import("places.zig");
    const bytes = source.reader.read(source.io, source.allocator, absolute, places.max_bytes) catch |err| {
        log.err("{s}: cannot read places ({s})", .{ key, @errorName(err) });
        return null;
    };
    defer source.allocator.free(bytes);
    return places.parse(source.allocator, bytes) catch |err| {
        log.err("{s}: invalid places ({s})", .{ key, @errorName(err) });
        return null;
    };
}

/// Read and parse an `assets/materials/*.json`. Null when it cannot (logged).
pub fn decodeMaterial(source: Source, key: []const u8, absolute: []const u8) ?material_file.Material {
    const allocator = source.allocator;
    const bytes = source.reader.read(source.io, allocator, absolute, material_file.max_bytes) catch |err| {
        log.err("{s}: cannot read ({s})", .{ key, @errorName(err) });
        return null;
    };
    defer allocator.free(bytes);
    var diag = material_file.Diag{};
    return material_file.parse(allocator, bytes, &diag) catch |err| {
        const detail = if (diag.message().len > 0) diag.message() else @errorName(err);
        log.err("{s}: not a valid material ({s})", .{ key, detail });
        return null;
    };
}

test {
    _ = @import("decode_tests.zig");
}
