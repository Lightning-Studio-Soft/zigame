//! **Asset thumbnails** for the `/assets` sheet — the same shape
//! `history_thumbs.zig` gives a checkpoint's picture, over `assets/` instead of
//! over `git`.
//!
//! Two producers, one cache, because two kinds of file mean two honest
//! pictures:
//!
//!  - a **texture** is already a picture, so its thumbnail is the file itself,
//!    box-filtered down and letterboxed. No GPU, no lighting, no camera —
//!    which also means it works in a headless test and on a machine with no
//!    adapter;
//!  - a **model** is rendered through the engine's own screenshot path: a
//!    scratch `World` holding the mesh, a light and a camera framed on the
//!    model's measured bounds, handed to the SAME `ops.Renderer` the
//!    `screenshot` op uses. A session with no renderer simply has no model
//!    thumbnails, like a headless host has no checkpoint ones.
//!
//! A **sound**, a **font**, a **material** and an **other** have no picture at
//! all and never will: the sheet draws the kind's icon, which is information,
//! where a rendered grey square would be noise.
//!
//! Three rules, all three inherited from `history_thumbs.zig` because they were
//! paid for there:
//!
//! 1. **A thumbnail is never load-bearing.** Every failure is silent; the row
//!    draws its icon.
//! 2. **The file is derived once** into `.zigame/thumbs/asset-<hash>.png` and
//!    read from there afterwards, so a sheet that is opened twice costs one
//!    decode.
//! 3. **Bytes for one asset have one address for the whole session.** dvui keys
//!    its texture cache on the image bytes' POINTER, so a cache that freed and
//!    reallocated would eventually draw one asset's picture on another's row.
//!    `Cache` never evicts; past `max_entries` it stops loading and the icon
//!    takes over.
const std = @import("std");
const api = @import("../ops/api.zig");
const png = @import("../image/png.zig");
const picture = @import("../image/picture.zig");
const resample = @import("../image/resample.zig");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const math = @import("../math/vec.zig");
const euler = @import("../math/euler.zig");
const import_mod = @import("../assets/import.zig");
const Transform = @import("../math/transform.zig").Transform;
const Session = @import("../ops/ops.zig").Session;
const log = @import("../util/log.zig").scoped(.assets);

const Allocator = std.mem.Allocator;

/// The slot a row draws a thumbnail in, in pixels. 4:3 rather than the
/// checkpoint strip's 16:9: an asset is an object, not a screenshot.
pub const width: u32 = 128;
pub const height: u32 = 96;

/// Where derived thumbnails live — the same folder the checkpoint ones use, so
/// there is one place to delete and one place to bound.
pub const dir = ".zigame/thumbs";

/// Largest source file the texture path will decode. A 4096² PNG is ~10 MB;
/// past this the row keeps its icon rather than spending a second on a decode
/// nobody asked for.
pub const max_source_bytes: usize = 32 * 1024 * 1024;
/// Thumbnails held in memory at once (rule 3).
pub const max_entries: usize = 256;

/// Whether this kind has a picture at all.
pub fn hasPicture(kind: api.AssetKind) bool {
    return switch (kind) {
        .texture, .model => true,
        .sound, .font, .material, .other, .hdri => false,
    };
}

/// `.zigame/thumbs/asset-<hash>.png` for an asset path. The name is a hash and
/// not the path because a path has slashes in it, and a flattened one collides
/// (`a/b.png` and `a_b.png`).
pub fn thumbPath(buffer: []u8, asset: []const u8) []const u8 {
    var hash = std.hash.Wyhash.init(0xa55e7);
    hash.update(asset);
    return std.fmt.bufPrint(buffer, "{s}/asset-{x:0>16}.png", .{ dir, hash.final() }) catch dir;
}

/// **Derive the thumbnail for one asset**, if it is not there already. Silent
/// on every failure. Returns true when a file exists afterwards.
pub fn ensure(session: *Session, allocator: Allocator, asset: []const u8, kind: api.AssetKind) bool {
    if (!hasPicture(kind)) return false;
    var path_buffer: [96]u8 = undefined;
    const relative = thumbPath(&path_buffer, asset);
    if (session.project.exists(relative)) return true;
    const pixels = switch (kind) {
        .texture => texturePixels(session, allocator, asset) catch |err| {
            log.debug("thumbnail for {s}: {s}", .{ asset, @errorName(err) });
            return false;
        },
        .model => modelPixels(session, allocator, asset) catch |err| {
            log.debug("thumbnail for {s}: {s}", .{ asset, @errorName(err) });
            return false;
        },
        else => return false,
    };
    defer allocator.free(pixels);
    const encoded = png.encodeRgba(allocator, width, height, pixels) catch return false;
    defer allocator.free(encoded);
    session.project.writeFile(relative, encoded) catch |err| {
        log.debug("thumbnail for {s} not written: {s}", .{ asset, @errorName(err) });
        return false;
    };
    return true;
}

/// The texture path: decode the file, box-filter it into the slot, keep its
/// aspect and leave the rest transparent.
fn texturePixels(session: *Session, allocator: Allocator, asset: []const u8) ![]u8 {
    const bytes = try session.project.readFile(allocator, asset, max_source_bytes);
    defer allocator.free(bytes);
    var image = try picture.decode(allocator, bytes);
    defer image.deinit(allocator);
    return fit(allocator, image.rgba, image.width, image.height);
}

/// **Box-filter `source` into the slot**, centred, aspect kept, the rest
/// transparent (`image/resample.zig`).
///
/// A box filter and not a nearest sample because a sprite sheet's gutters and a
/// UI atlas's hairlines vanish entirely under point sampling — the thumbnail
/// then says "empty picture" about a file that is full of art. Every source
/// pixel that falls inside a destination cell is averaged by the share it
/// covers, so a 4096² image reduces to something that still reads.
pub fn fit(allocator: Allocator, source: []const u8, source_w: u32, source_h: u32) ![]u8 {
    return resample.fit(allocator, source, source_w, source_h, width, height, .straight);
}

/// The model path: a scratch world holding the mesh, one light and one camera
/// framed on the model's own measured bounds, rendered through the session's
/// renderer — the same door `ops.screenshot` goes through.
///
/// The camera is a `Camera` COMPONENT and the render asks for `.game`, because
/// that is the only choice both renderer implementations answer the same way
/// (the editor's would use the person's own fly camera, which is looking at
/// the scene, not at this).
fn modelPixels(session: *Session, allocator: Allocator, asset: []const u8) ![]u8 {
    const renderer = session.renderer orelse return error.NoRenderer;
    // The same measurement the importer makes, so a centimetre export is
    // framed as a metre object here too (docs/ASSETS.md → "The units rule") —
    // and of the model AS IT LOADS: a sidecar that already scaled it is not
    // scaled a second time by the ladder.
    const info = try import_mod.inspectInProject(allocator, &session.project, asset);
    const scale = info.unit_scale;
    const extent = @max(0.01, info.largestExtent() * scale);

    var world = world_mod.World.init(allocator);
    defer world.deinit();

    const model = try world.createNamedEntity("model");
    var renderer_component = components.MeshRenderer{};
    renderer_component.setMesh(asset);
    try world.setComponent(model, components.MeshRenderer, renderer_component);
    try world.setComponent(model, Transform, .{ .scale = math.vec3(scale, scale, scale) });

    // Three-quarter view from above: the angle a person draws an object at,
    // and the one that shows three faces of a box instead of one.
    const distance = extent * 2.0;
    const eye = math.vec3(distance * 0.72, distance * 0.55, distance * 0.72);
    const camera = try world.createNamedEntity("camera");
    try world.setComponent(camera, components.CameraComponent, .{ .fov = 40, .near = @max(0.01, extent * 0.01), .far = distance * 8 });
    try world.setComponent(camera, Transform, lookingAt(eye, math.vec3(0, extent * 0.25, 0)));

    const light = try world.createNamedEntity("light");
    try world.setComponent(light, components.LightComponent, .{ .kind = .directional, .intensity = 3.0 });
    try world.setComponent(light, Transform, lookingAt(math.vec3(-1, 2, 1), math.vec3(0, 0, 0)));

    return renderer.render(allocator, &world, .game, width, height, 0);
}

/// A transform whose **-Z points from `eye` at `target`** — the convention a
/// camera and a directional light both use. Built out of degrees through
/// `math/euler.zig` rather than by hand, so the one place that turns angles
/// into a quaternion in this repo is the one the inspector shows.
pub fn lookingAt(eye: math.Vec, target: math.Vec) Transform {
    const forward = math.normalize3(target - eye);
    const yaw = std.math.radiansToDegrees(std.math.atan2(-forward[0], -forward[2]));
    const pitch = std.math.radiansToDegrees(std.math.asin(std.math.clamp(forward[1], -1, 1)));
    return .{ .position = eye, .rotation = euler.quatFromDegrees(.{ pitch, yaw, 0 }) };
}

/// The PNG bytes of the thumbnails a sheet has drawn, keyed by asset path.
///
/// Loads on demand and never frees until `deinit` (rule 3 in the header). An
/// asset with no picture is remembered as absent, so a row of sounds costs one
/// failed lookup each and not one per frame.
pub const Cache = struct {
    allocator: Allocator,
    /// Asset path → PNG bytes, or an empty slice meaning "looked, not there".
    entries: std.StringHashMapUnmanaged([]u8) = .empty,

    pub fn init(allocator: Allocator) Cache {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Cache) void {
        var iterator = self.entries.iterator();
        while (iterator.next()) |pair| {
            self.allocator.free(pair.key_ptr.*);
            if (pair.value_ptr.*.len > 0) self.allocator.free(pair.value_ptr.*);
        }
        self.entries.deinit(self.allocator);
        self.entries = .empty;
    }

    /// The bytes for one asset, deriving the thumbnail on the first ask. Null
    /// means "draw the kind's icon".
    pub fn get(self: *Cache, session: *Session, asset: []const u8, kind: api.AssetKind) ?[]const u8 {
        if (asset.len == 0 or !hasPicture(kind)) return null;
        if (self.entries.get(asset)) |bytes| return if (bytes.len > 0) bytes else null;
        if (self.entries.count() >= max_entries) return null;

        const bytes = self.load(session, asset, kind);
        const key = self.allocator.dupe(u8, asset) catch {
            if (bytes) |owned| self.allocator.free(owned);
            return null;
        };
        self.entries.put(self.allocator, key, bytes orelse &.{}) catch {
            self.allocator.free(key);
            if (bytes) |owned| self.allocator.free(owned);
            return null;
        };
        return bytes;
    }

    /// Forget one asset's answer, so the next `get` derives it again — what a
    /// re-import needs.
    pub fn forget(self: *Cache, asset: []const u8) void {
        if (self.entries.fetchRemove(asset)) |removed| {
            self.allocator.free(removed.key);
            if (removed.value.len > 0) self.allocator.free(removed.value);
        }
    }

    fn load(self: *Cache, session: *Session, asset: []const u8, kind: api.AssetKind) ?[]u8 {
        if (!ensure(session, self.allocator, asset, kind)) return null;
        var path_buffer: [96]u8 = undefined;
        const relative = thumbPath(&path_buffer, asset);
        return session.project.readFile(self.allocator, relative, 4 * 1024 * 1024) catch null;
    }
};

test {
    _ = @import("asset_thumbs_tests.zig");
}
