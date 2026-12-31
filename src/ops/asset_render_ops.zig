//! **`render_asset`** (docs/ASSETS.md → "The engine's own views"): one model file under `assets/`
//! (or a Tripo job's own model before it is imported, `assets/tripo_preview.zig`)
//! drawn by zigame's OWN renderer — the session's `Renderer`, which in `zigame asset render` and
//! `zigame mcp` is the headless one `zigame screenshot` uses (`gpu/headless.zig`) — from named
//! views and a turntable, in a neutral studio light, the camera framed to the file's bounds, as
//! PNGs plus one labelled contact sheet under `.zigame/captures/views/<name>/`, with the file's
//! numbers: bounds in metres, triangles, vertices, materials, skins, morph targets.
//!
//! Why: a file is judged in the engine that will draw it. CharLab read its exports back in
//! Blender, which forgave three bugs zigame then showed (sparse morphs refused, default morph
//! weights of 1, `alphaMode` and `doubleSided` ignored), and its own harness drew `left`
//! mirrored for many experiments. So the views are defined once, here (`viewAngle`), and a test
//! with an asymmetric marked model holds every one of them to the side it names.
//!
//! The model is drawn in a world of its own (the live scene is untouched): the file at the
//! origin exactly as a `MeshRenderer` naming it draws it — its import settings applied, no
//! `Animator`, so a skinned mesh stands at its bind pose (the rest pose a game shows before a
//! clip plays) and a morphed one at the file's default weights — plus a camera, three studio
//! lights that turn with the camera so every view is lit alike, and a grey sky. The camera's
//! own `PostProcess` is off, so the project's grading never reaches these pictures.
//!
//! With `clip` the model plays that clip instead, on a floor at the height it stands at rest:
//! every view is a strip from the clip's start to its end (`clip_picture.zig` says which moments
//! and how big a box they need), a row or more of the sheet each.
//!
//! Core tier: no GPU here. The pictures come from `Session.renderer`; without one the answer
//! carries the numbers and says why nothing was drawn.
const std = @import("std");
const api = @import("api.zig");
const picture_errors = @import("picture_errors.zig");
const ops_mod = @import("ops.zig");
const gltf = @import("../assets/gltf.zig");
const asset_path = @import("../assets/asset_path.zig");
const tripo_preview = @import("../assets/tripo_preview.zig");
const import_settings = @import("../assets/import_settings.zig");
const kept_clips = @import("../animation/kept_clips.zig");
const BodyPicture = @import("body_picture.zig").BodyPicture;
const clip_picture = @import("clip_picture.zig");
const png = @import("../image/png.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const euler = @import("../math/euler.zig");
const footprint = @import("../scene/footprint.zig");
const bench = @import("../harness/bench.zig");
const log = @import("../util/log.zig").scoped(.assets);

const Session = ops_mod.Session;
const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;

// ─── The views ──────────────────────────────────────────────────────────────

/// The named views, in the order every door lists them.
pub const named_views = [_][]const u8{ "front", "back", "left", "right", "top", "three_quarter" };

/// The view that is N pictures round the model.
pub const turntable = "turntable";

/// Most pictures one turntable takes (one every 5°).
pub const max_turntable_frames: u32 = 72;

/// Most views one call asks for.
pub const max_views: usize = 16;

/// Most pictures one call draws of a clip: what a turntable and every other
/// view come to.
pub const max_clip_pictures: usize = max_turntable_frames + max_views;

/// Where the camera looks from: degrees round +Y from the asset's front
/// (+Z) toward its own left (+X), and degrees up from level.
pub const Angle = struct { azimuth: f32, elevation: f32 };

/// The turntable's height: a little above level, as Blender's turntable.
pub const turntable_elevation: f32 = 12;

/// **What each view means — the one place it is defined.** glTF's frame:
/// +Y is up and the front of an asset faces +Z, so its own left is +X
/// (a right-handed frame, -X is its right). Each view is named for the SIDE
/// of the asset it shows: `left` stands the camera at +X and shows the
/// asset's own left side, its face pointing to the picture's left; `front`
/// shows its face with its own left hand on the picture's right; `top` looks
/// straight down with the face at the bottom of the picture. Front, back and
/// the sides are seen from 8° up and the three-quarter view from 35° toward
/// the asset's left and 20° up — the angles of `blender_render`'s views,
/// which follow this same naming (one convention for both renderers), so
/// the two sets of pictures compare side by side.
pub fn viewAngle(name: []const u8) ?Angle {
    const table = [_]struct { name: []const u8, angle: Angle }{
        .{ .name = "front", .angle = .{ .azimuth = 0, .elevation = 8 } },
        .{ .name = "back", .angle = .{ .azimuth = 180, .elevation = 8 } },
        .{ .name = "left", .angle = .{ .azimuth = 90, .elevation = 8 } },
        .{ .name = "right", .angle = .{ .azimuth = -90, .elevation = 8 } },
        .{ .name = "top", .angle = .{ .azimuth = 0, .elevation = 90 } },
        .{ .name = "three_quarter", .angle = .{ .azimuth = 35, .elevation = 20 } },
    };
    for (table) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry.angle;
    }
    return null;
}

/// Picture `frame` of a `frames`-picture turntable: from the front, turning
/// toward the asset's left (frame 1 of 4 is the `left` side).
pub fn turntableAngle(frame: u32, frames: u32) Angle {
    const count: f32 = @floatFromInt(@max(frames, 1));
    return .{ .azimuth = 360.0 * @as(f32, @floatFromInt(frame)) / count, .elevation = turntable_elevation };
}

/// The unit vector from the model's middle toward a camera at `angle`.
pub fn direction(angle: Angle) [3]f32 {
    const azimuth = math.toRadians(angle.azimuth);
    const elevation = math.toRadians(angle.elevation);
    return .{ @sin(azimuth) * @cos(elevation), @sin(elevation), @cos(azimuth) * @cos(elevation) };
}

/// The camera's vertical field of view.
pub const fov_degrees: f32 = 40;

/// Room round the model: its box fills at most 1/1.1 of the picture.
const frame_margin: f32 = 1.1;

/// The smallest model the framing honours (half a centimetre across).
const min_radius: f32 = 0.0025;

/// Where the camera of one view stands.
pub const Frame = struct {
    position: [3]f32,
    rotation: math.Quat,
    fov_degrees: f32,
    near: f32,
    far: f32,
    /// From the camera to the middle of the model.
    distance: f32,
};

/// The camera's rotation at `angle`: yaw round +Y by the azimuth, then pitch
/// down by the elevation, so its -Z looks back along `direction(angle)` and
/// its +Y stays upright (at the top view, toward the asset's back).
fn cameraRotation(angle: Angle) math.Quat {
    return euler.quatFromDegrees(.{ -angle.elevation, angle.azimuth, 0 });
}

fn components3(vector: math.Vec) [3]f32 {
    return .{ vector[0], vector[1], vector[2] };
}

fn dot(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

/// How far from the box's middle a camera at `angle` must stand for every
/// corner of the box to fit the picture with the margin.
fn fitDistance(bounds: gltf.Bounds, middle: [3]f32, angle: Angle, tan_x: f32, tan_y: f32) f32 {
    const place = Transform{ .rotation = cameraRotation(angle) };
    const right = components3(place.right());
    const up = components3(place.up());
    const back = components3(-place.forward());
    var need: f32 = 0;
    for (0..8) |corner| {
        var offset: [3]f32 = undefined;
        for (0..3) |axis| {
            const high = corner & (@as(usize, 1) << @intCast(axis)) != 0;
            offset[axis] = (if (high) bounds.max[axis] else bounds.min[axis]) - middle[axis];
        }
        // The corner is `dot(offset, back)` nearer the camera than the middle.
        const toward = dot(offset, back);
        need = @max(need, toward + @abs(dot(offset, right)) * frame_margin / tan_x);
        need = @max(need, toward + @abs(dot(offset, up)) * frame_margin / tan_y);
    }
    return need;
}

/// **The camera for one view, framed to `bounds`.** It looks at the box's
/// middle from `angle`, at ONE distance for every view of the model: the
/// nearest from which the whole box fits the picture from each named view and
/// from a turntable every 5° (and from `angle` itself). So the model is the
/// same size in every picture of a sheet, front to turntable, and the view
/// that shows it widest fills the picture to the margin.
pub fn frameCamera(bounds: gltf.Bounds, angle: Angle, aspect: f32) Frame {
    var middle: [3]f32 = undefined;
    var length_squared: f32 = 0;
    for (0..3) |axis| {
        middle[axis] = (bounds.min[axis] + bounds.max[axis]) * 0.5;
        const extent = bounds.max[axis] - bounds.min[axis];
        length_squared += extent * extent;
    }
    const radius = @max(@sqrt(length_squared) * 0.5, min_radius);
    const tan_y = @tan(math.toRadians(fov_degrees) * 0.5);
    const tan_x = tan_y * @max(aspect, 0.01);
    // Never inside the box's bounding sphere, so near is always in front.
    var distance = radius * 1.05;
    for (named_views) |name| distance = @max(distance, fitDistance(bounds, middle, viewAngle(name).?, tan_x, tan_y));
    var step: u32 = 0;
    while (step < max_turntable_frames) : (step += 1) {
        distance = @max(distance, fitDistance(bounds, middle, turntableAngle(step, max_turntable_frames), tan_x, tan_y));
    }
    distance = @max(distance, fitDistance(bounds, middle, angle, tan_x, tan_y));
    const toward = direction(angle);
    return .{
        .position = .{ middle[0] + toward[0] * distance, middle[1] + toward[1] * distance, middle[2] + toward[2] * distance },
        .rotation = cameraRotation(angle),
        .fov_degrees = fov_degrees,
        .near = @max((distance - radius) * 0.9, distance * 0.001),
        .far = distance + radius * 1.5,
        .distance = distance,
    };
}

/// A rotation whose -Z (a light's or a camera's forward) points along `along`.
fn facing(along: [3]f32) math.Quat {
    const unit = math.normalize3(math.vec3(along[0], along[1], along[2]));
    const pitch = std.math.asin(std.math.clamp(unit[1], -1, 1));
    const yaw = std.math.atan2(-unit[0], -unit[2]);
    return euler.quatFromDegrees(.{ math.toDegrees(pitch), math.toDegrees(yaw), 0 });
}

// ─── The studio ─────────────────────────────────────────────────────────────

/// The neutral grey behind the model (linear; 18 % grey reads as mid-grey).
pub const backdrop: [3]f32 = .{ 0.18, 0.18, 0.18 };

/// One studio light, in the CAMERA's frame (+X right, +Y up, -Z into the
/// picture): which way it shines, how bright, and whether it casts shadows.
const StudioLight = struct { along: [3]f32, intensity: f32, shadows: bool };

/// Key from the camera's upper left, fill from its right, rim from behind.
const studio_lights = [_]StudioLight{
    .{ .along = .{ 0.55, -0.6, -0.6 }, .intensity = 2.2, .shadows = true },
    .{ .along = .{ -0.8, -0.15, -0.55 }, .intensity = 0.7, .shadows = false },
    .{ .along = .{ -0.2, -0.45, 0.9 }, .intensity = 1.0, .shadows = false },
};

/// The floor a clip is played on: matte, and under the studio's lights a
/// little lighter than the backdrop, so a pale foot and its shadow both show.
const floor_color = "#6c6c6c";

/// The model's own world: the model, a camera, the studio lights, the sky.
const Studio = struct {
    world: World,
    model: @import("../ecs/world.zig").Entity,
    camera: @import("../ecs/world.zig").Entity,
    lights: [studio_lights.len]@import("../ecs/world.zig").Entity,

    fn init(allocator: Allocator, reference: []const u8) !Studio {
        var world = World.init(allocator);
        errdefer world.deinit();
        const model = try world.createEntity();
        try world.setComponent(model, Transform, Transform.ident);
        var drawn = components.MeshRenderer{};
        drawn.setMesh(reference);
        try world.setComponent(model, components.MeshRenderer, drawn);
        const sky = try world.createEntity();
        try world.setComponent(sky, components.Environment, .{
            .sky = .color,
            .sky_color = .{ backdrop[0], backdrop[1], backdrop[2], 1 },
            .ambient_intensity = 0.8,
            .reflection_intensity = 0.5,
        });
        const camera = try world.createEntity();
        try world.setComponent(camera, Transform, Transform.ident);
        try world.setComponent(camera, components.CameraComponent, .{ .fov = fov_degrees });
        // Off, and present: a camera's own PostProcess overrides the
        // project's defaults, so no grading reaches these pictures.
        try world.setComponent(camera, components.PostProcess, .{ .enabled = false });
        var lights: [studio_lights.len]@import("../ecs/world.zig").Entity = undefined;
        for (&lights) |*light| {
            light.* = try world.createEntity();
            try world.setComponent(light.*, Transform, Transform.ident);
        }
        return .{ .world = world, .model = model, .camera = camera, .lights = lights };
    }

    /// Lay a floor at `height` under everything in `bounds`, as wide as the
    /// box is long from corner to corner.
    fn layFloor(self: *Studio, height: f32, bounds: gltf.Bounds) !void {
        const size = bounds.extent();
        const across = @max(@sqrt(dot(size, size)), min_radius) / footprint.plane_size;
        const floor = try self.world.createEntity();
        try self.world.setComponent(floor, Transform, .{
            .position = math.vec3((bounds.min[0] + bounds.max[0]) * 0.5, height, (bounds.min[2] + bounds.max[2]) * 0.5),
            .scale = math.vec3(across, 1, across),
        });
        var drawn = components.MeshRenderer{ .cast_shadows = false };
        drawn.setMesh("plane");
        drawn.setMaterial(floor_color);
        try self.world.setComponent(floor, components.MeshRenderer, drawn);
    }

    fn deinit(self: *Studio) void {
        self.world.deinit();
    }

    /// Stand the camera (and turn the lights with it) for one picture.
    fn place(self: *Studio, frame: Frame) !void {
        try self.world.setComponent(self.camera, Transform, .{
            .position = math.vec3(frame.position[0], frame.position[1], frame.position[2]),
            .rotation = frame.rotation,
        });
        try self.world.setComponent(self.camera, components.CameraComponent, .{ .fov = frame.fov_degrees, .near = frame.near, .far = frame.far });
        for (studio_lights, self.lights) |light, entity| {
            const along = math.rotate(frame.rotation, math.vec3(light.along[0], light.along[1], light.along[2]));
            try self.world.setComponent(entity, Transform, .{ .rotation = facing(.{ along[0], along[1], along[2] }) });
            try self.world.setComponent(entity, components.LightComponent, .{
                .kind = .directional,
                .intensity = light.intensity,
                .cast_shadows = light.shadows,
                .shadow_distance = frame.far,
            });
        }
    }
};

// ─── The contact sheet ──────────────────────────────────────────────────────

/// Pixels between the pictures of a sheet, and round them.
pub const sheet_gutter: u32 = 4;

/// The longest side a sheet may have before its pictures are shrunk.
pub const sheet_max_side: u32 = 2048;

/// The same of a clip's sheet: four pictures of 512 side by side are not shrunk.
pub const strip_max_side: u32 = 4 * 512 + 5 * sheet_gutter;

const sheet_background = [4]u8{ 24, 24, 24, 255 };

/// One picture of a sheet: tightly packed RGBA8, rows top to bottom.
pub const Tile = struct { pixels: []const u8, label: []const u8 };

/// **Every picture on one image**, in order, left to right and top to
/// bottom, as near square as the count allows, each labelled with its view
/// in its top-left corner. The pictures are put on it one by one, so whoever
/// draws them never holds more than one. Free with `deinit`.
pub const Sheet = struct {
    pixels: []u8,
    width: u32,
    height: u32,
    columns: u32,
    /// How many times smaller than the pictures the tiles are (1: not shrunk).
    scale: u32,
    /// What a picture was, and what it is on the sheet, in pixels.
    picture: [2]u32,
    tile: [2]u32,

    /// An empty sheet for `count` pictures of `width` x `height`, `columns` in a
    /// row. When it would be longer than `max_side` the pictures are shrunk by the
    /// smallest whole factor that fits (a box filter).
    pub fn begin(allocator: Allocator, count: usize, width: u32, height: u32, max_side: u32, columns: u32) error{OutOfMemory}!Sheet {
        const rows = (@as(u32, @intCast(@max(count, 1))) + columns - 1) / columns;
        var self = Sheet{ .pixels = &.{}, .width = 0, .height = 0, .columns = columns, .scale = 1, .picture = .{ width, height }, .tile = undefined };
        while (true) : (self.scale += 1) {
            self.tile = .{ @max(width / self.scale, 1), @max(height / self.scale, 1) };
            self.width = columns * self.tile[0] + (columns + 1) * sheet_gutter;
            self.height = rows * self.tile[1] + (rows + 1) * sheet_gutter;
            if (@max(self.width, self.height) <= max_side or @max(self.tile[0], self.tile[1]) == 1) break;
        }
        self.pixels = try allocator.alloc(u8, @as(usize, self.width) * self.height * 4);
        for (0..@as(usize, self.width) * self.height) |index| @memcpy(self.pixels[index * 4 ..][0..4], &sheet_background);
        return self;
    }

    pub fn deinit(self: *Sheet, allocator: Allocator) void {
        allocator.free(self.pixels);
        self.* = undefined;
    }

    /// Put `tile` in place `index`, shrunk by a box filter, with its label. The
    /// sheet keeps nothing of it.
    pub fn put(self: *Sheet, index: usize, tile: Tile) void {
        const width, const height = self.picture;
        const left = sheet_gutter + @as(u32, @intCast(index % self.columns)) * (self.tile[0] + sheet_gutter);
        const top = sheet_gutter + @as(u32, @intCast(index / self.columns)) * (self.tile[1] + sheet_gutter);
        for (0..self.tile[1]) |y| {
            for (0..self.tile[0]) |x| {
                var sum = [4]u32{ 0, 0, 0, 0 };
                var samples: u32 = 0;
                for (0..self.scale) |dy| {
                    const source_y = y * self.scale + dy;
                    if (source_y >= height) continue;
                    for (0..self.scale) |dx| {
                        const source_x = x * self.scale + dx;
                        if (source_x >= width) continue;
                        const at = (source_y * width + source_x) * 4;
                        for (0..4) |channel| sum[channel] += tile.pixels[at + channel];
                        samples += 1;
                    }
                }
                const out = ((top + y) * self.width + left + x) * 4;
                for (0..4) |channel| self.pixels[out + channel] = @intCast(sum[channel] / @max(samples, 1));
            }
        }
        drawLabel(self, left, top, self.tile[0], self.tile[1], tile.label);
    }
};

/// How many pictures go in a row for a sheet of `count` as near square as that
/// allows.
fn columnsFor(count: usize) u32 {
    var columns: u32 = 1;
    while (columns * columns < count) columns += 1;
    return columns;
}

/// The sheet of pictures that are all there already, in order, left to right and
/// top to bottom, as near square as their number allows. Every tile is
/// `width × height`.
pub fn composeSheet(allocator: Allocator, tiles: []const Tile, width: u32, height: u32, max_side: u32) error{OutOfMemory}!Sheet {
    var sheet = try Sheet.begin(allocator, tiles.len, width, height, max_side, columnsFor(tiles.len));
    for (tiles, 0..) |tile, index| sheet.put(index, tile);
    return sheet;
}

/// A 3×5 pixel font for the labels: lower-case letters drawn as capitals,
/// digits, `_`, `-` and `.`. Each row is three bits, the left pixel highest.
fn glyph(char: u8) [5]u3 {
    return switch (std.ascii.toLower(char)) {
        'a' => .{ 0b010, 0b101, 0b111, 0b101, 0b101 },
        'b' => .{ 0b110, 0b101, 0b110, 0b101, 0b110 },
        'c' => .{ 0b011, 0b100, 0b100, 0b100, 0b011 },
        'd' => .{ 0b110, 0b101, 0b101, 0b101, 0b110 },
        'e' => .{ 0b111, 0b100, 0b110, 0b100, 0b111 },
        'f' => .{ 0b111, 0b100, 0b110, 0b100, 0b100 },
        'g' => .{ 0b011, 0b100, 0b101, 0b101, 0b011 },
        'h' => .{ 0b101, 0b101, 0b111, 0b101, 0b101 },
        'i' => .{ 0b111, 0b010, 0b010, 0b010, 0b111 },
        'j' => .{ 0b001, 0b001, 0b001, 0b101, 0b010 },
        'k' => .{ 0b101, 0b101, 0b110, 0b101, 0b101 },
        'l' => .{ 0b100, 0b100, 0b100, 0b100, 0b111 },
        'm' => .{ 0b101, 0b111, 0b111, 0b101, 0b101 },
        'n' => .{ 0b110, 0b101, 0b101, 0b101, 0b101 },
        'o' => .{ 0b010, 0b101, 0b101, 0b101, 0b010 },
        'p' => .{ 0b110, 0b101, 0b110, 0b100, 0b100 },
        'q' => .{ 0b010, 0b101, 0b101, 0b110, 0b011 },
        'r' => .{ 0b110, 0b101, 0b110, 0b101, 0b101 },
        's' => .{ 0b011, 0b100, 0b010, 0b001, 0b110 },
        't' => .{ 0b111, 0b010, 0b010, 0b010, 0b010 },
        'u' => .{ 0b101, 0b101, 0b101, 0b101, 0b111 },
        'v' => .{ 0b101, 0b101, 0b101, 0b101, 0b010 },
        'w' => .{ 0b101, 0b101, 0b111, 0b111, 0b101 },
        'x' => .{ 0b101, 0b101, 0b010, 0b101, 0b101 },
        'y' => .{ 0b101, 0b101, 0b010, 0b010, 0b010 },
        'z' => .{ 0b111, 0b001, 0b010, 0b100, 0b111 },
        '0' => .{ 0b111, 0b101, 0b101, 0b101, 0b111 },
        '1' => .{ 0b010, 0b110, 0b010, 0b010, 0b111 },
        '2' => .{ 0b110, 0b001, 0b010, 0b100, 0b111 },
        '3' => .{ 0b110, 0b001, 0b010, 0b001, 0b110 },
        '4' => .{ 0b101, 0b101, 0b111, 0b001, 0b001 },
        '5' => .{ 0b111, 0b100, 0b110, 0b001, 0b110 },
        '6' => .{ 0b011, 0b100, 0b111, 0b101, 0b111 },
        '7' => .{ 0b111, 0b001, 0b010, 0b010, 0b010 },
        '8' => .{ 0b111, 0b101, 0b111, 0b101, 0b111 },
        '9' => .{ 0b111, 0b101, 0b111, 0b001, 0b110 },
        '_' => .{ 0b000, 0b000, 0b000, 0b000, 0b111 },
        '-' => .{ 0b000, 0b000, 0b111, 0b000, 0b000 },
        '.' => .{ 0b000, 0b000, 0b000, 0b000, 0b010 },
        else => .{ 0, 0, 0, 0, 0 },
    };
}

/// `text` in white on a darkened box in the tile's top-left corner, clipped
/// to the tile; the pixel size grows with the tile (1 up to 255 px wide).
fn drawLabel(sheet: *Sheet, left: u32, top: u32, tile_width: u32, tile_height: u32, text: []const u8) void {
    if (text.len == 0) return;
    const size: u32 = @max(tile_width / 128, 1);
    const box_width: u32 = @min(@as(u32, @intCast(text.len)) * 4 * size + size, tile_width);
    const box_height: u32 = @min(7 * size, tile_height);
    for (0..box_height) |y| {
        for (0..box_width) |x| {
            const at = ((top + y) * sheet.width + left + x) * 4;
            for (0..3) |channel| sheet.pixels[at + channel] /= 4;
        }
    }
    for (text, 0..) |char, index| {
        const rows = glyph(char);
        const glyph_left = size + @as(u32, @intCast(index)) * 4 * size;
        for (rows, 0..) |bits, row| {
            for (0..3) |column| {
                if ((bits >> @intCast(2 - column)) & 1 == 0) continue;
                for (0..size) |dy| {
                    for (0..size) |dx| {
                        const x = glyph_left + @as(u32, @intCast(column)) * size + @as(u32, @intCast(dx));
                        const y = size + @as(u32, @intCast(row)) * size + @as(u32, @intCast(dy));
                        if (x >= tile_width or y >= tile_height) continue;
                        const at = ((top + y) * sheet.width + left + x) * 4;
                        @memcpy(sheet.pixels[at..][0..4], &[4]u8{ 255, 255, 255, 255 });
                    }
                }
            }
        }
    }
}

// ─── The op ─────────────────────────────────────────────────────────────────

/// Where the pictures of `reference` go by default.
const views_folder = ".zigame/captures/views";

/// `.zigame/captures/views/<stem>`, with `-<node>`, `-<clip>` and `-body` for
/// what is asked of it, every character that is not a letter, a digit, `-` or
/// `_` made `_`.
fn defaultOutDir(scratch: Allocator, ref: asset_path.Ref, clip: []const u8, body: bool) error{OutOfMemory}![]const u8 {
    const base = std.fs.path.basename(ref.path);
    const stem = base[0 .. base.len - std.fs.path.extension(base).len];
    const name = try std.fmt.allocPrint(scratch, "{s}{s}{s}{s}{s}{s}", .{
        if (stem.len == 0 and ref.fragment == null) "model" else stem,
        if (ref.fragment == null) "" else "-",
        ref.fragment orelse "",
        if (clip.len == 0) "" else "-",
        clip,
        if (body) "-body" else "",
    });
    for (name) |*char| {
        if (!std.ascii.isAlphanumeric(char.*) and char.* != '-' and char.* != '_') char.* = '_';
    }
    return std.fmt.allocPrint(scratch, "{s}/{s}", .{ views_folder, name });
}

/// One picture to draw.
const Shot = struct {
    /// Its file's name, and on the sheet its label.
    name: []const u8,
    label: []const u8,
    angle: Angle,
    /// Which moment of the clip it shows.
    moment: usize = 0,
};

/// The pictures of `views`: a turntable's `frames`, and every moment of the clip.
fn shotsOf(scratch: Allocator, views: []const []const u8, frames: u32, clip: ?*const clip_picture.ClipPicture) error{OutOfMemory}![]const Shot {
    var shots: std.ArrayList(Shot) = .empty;
    for (views) |view| {
        const angle = viewAngle(view) orelse {
            for (0..frames) |frame| {
                const name = try std.fmt.allocPrint(scratch, "{s}_{d:0>2}", .{ turntable, frame });
                try shots.append(scratch, .{ .name = name, .label = name, .angle = turntableAngle(@intCast(frame), frames) });
            }
            continue;
        };
        const strip = clip orelse {
            try shots.append(scratch, .{ .name = view, .label = view, .angle = angle });
            continue;
        };
        for (strip.times, 0..) |time, moment| {
            const still = strip.times.len == 1;
            try shots.append(scratch, .{
                .name = if (still) view else try std.fmt.allocPrint(scratch, "{s}_{d:0>2}", .{ view, moment }),
                .label = if (still) view else try std.fmt.allocPrint(scratch, "{s} {d:.2} s", .{ view, time }),
                .angle = angle,
                .moment = moment,
            });
        }
    }
    return shots.items;
}

/// A refusal: the answer with `refused` set.
fn refuse(result: *api.RenderAssetResult, comptime format: []const u8, args: anytype) error{OutOfMemory}!api.RenderAssetResult {
    result.refused = try std.fmt.allocPrint(result.arena.allocator(), format, args);
    result.ok = false;
    return result.*;
}

/// The view that draws nothing: the file's numbers only, with or without a GPU
/// (`views: ["none"]`) — how the agent reads a model's node and clip names
/// instead of parsing the GLB by hand (run 6).
pub const no_view = "none";

fn knownView(name: []const u8) bool {
    if (std.mem.eql(u8, name, turntable) or std.mem.eql(u8, name, no_view)) return true;
    return viewAngle(name) != null;
}

/// The primitive names a `#Node` may pick, once each, in file order.
fn primitiveNames(scratch: Allocator, model: *const gltf.Model) error{OutOfMemory}![]const u8 {
    var names: std.ArrayList(u8) = .empty;
    var listed: usize = 0;
    outer: for (model.primitives, 0..) |primitive, index| {
        for (model.primitives[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.name, primitive.name)) continue :outer;
        }
        if (listed == 12) {
            try names.appendSlice(scratch, ", …");
            break;
        }
        if (listed > 0) try names.appendSlice(scratch, ", ");
        try names.appendSlice(scratch, primitive.name);
        listed += 1;
    }
    return names.items;
}

/// The numbers of the primitives `fragment` selects (all of them when null).
fn measure(scratch: Allocator, result: *api.RenderAssetResult, model: *const gltf.Model, fragment: ?[]const u8) error{OutOfMemory}!void {
    var materials: std.ArrayList(api.AssetMaterial) = .empty;
    var material_seen = try scratch.alloc(bool, model.materials.len);
    @memset(material_seen, false);
    var skins: std.ArrayList(api.AssetSkin) = .empty;
    var skin_seen = try scratch.alloc(bool, model.skins.len);
    @memset(skin_seen, false);
    var morphs: std.ArrayList(api.AssetMorph) = .empty;
    var nodes: std.ArrayList([]const u8) = .empty;
    outer: for (model.primitives, 0..) |primitive, index| {
        if (primitive.name.len == 0) continue;
        for (model.primitives[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.name, primitive.name)) continue :outer;
        }
        if (nodes.items.len >= 64) break;
        try nodes.append(scratch, try scratch.dupe(u8, primitive.name));
    }
    result.nodes = nodes.items;
    for (model.primitives) |*primitive| {
        if (fragment) |wanted| {
            if (!std.mem.eql(u8, primitive.name, wanted)) continue;
        }
        result.primitives += 1;
        result.triangles += primitive.mesh.triangleCount();
        result.vertices += primitive.mesh.vertices.len;
        if (primitive.material) |index| {
            if (index < model.materials.len and !material_seen[index]) {
                material_seen[index] = true;
                const source = model.materials[index];
                try materials.append(scratch, .{
                    .name = try scratch.dupe(u8, source.name),
                    .base_color = source.base_color,
                    .textured = source.base_color_image != null,
                    .emissive = source.emissive,
                    .alpha_cutoff = source.alpha_cutoff,
                    .double_sided = source.double_sided,
                    .unlit = source.unlit,
                });
            }
        }
        if (primitive.skin) |index| {
            if (index < model.skins.len and !skin_seen[index]) {
                skin_seen[index] = true;
                try skins.append(scratch, .{ .name = try scratch.dupe(u8, model.skins[index].name), .joints = @intCast(model.skins[index].joints.len) });
            }
        }
        if (primitive.morph) |morph| {
            const count = morph.targets.len;
            const weights = try scratch.alloc(f32, count);
            for (weights, 0..) |*weight, target| weight.* = morph.defaultWeight(target);
            const names = try scratch.alloc([]const u8, morph.target_names.len);
            for (morph.target_names, names) |source, *name| name.* = try scratch.dupe(u8, source);
            try morphs.append(scratch, .{ .primitive = try scratch.dupe(u8, primitive.name), .targets = @intCast(count), .names = names, .default_weights = weights });
        }
    }
    result.materials = materials.items;
    result.skins = skins.items;
    result.morphs = morphs.items;
    const clips = try scratch.alloc([]const u8, model.animations.len);
    for (model.animations, clips) |clip, *name| name.* = try scratch.dupe(u8, clip.name);
    result.animations = clips;
    const variants = try scratch.alloc([]const u8, model.variants.len);
    for (model.variants, variants) |variant, *name| name.* = try scratch.dupe(u8, variant);
    result.variants = variants;
}

/// Encode and write one picture to `absolute`.
fn writePng(session: *Session, absolute: []const u8, width: u32, height: u32, pixels: []const u8) api.Error!void {
    const encoded = png.encodeRgba(session.allocator, width, height, pixels) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.err("render_asset: encode {s} ({s})", .{ absolute, @errorName(err) });
            return error.RenderFailed;
        },
    };
    defer session.allocator.free(encoded);
    std.Io.Dir.cwd().writeFile(session.io, .{ .sub_path = absolute, .data = encoded }) catch |err| {
        log.err("render_asset: write {s} ({s})", .{ absolute, @errorName(err) });
        return error.IoFailed;
    };
}

/// The most pixels one call draws, all its pictures together: sixteen of the largest.
const max_pixels: u64 = 1 << 30;

/// What one call does draw instead of `count` pictures of `width` x `height`: that many of that size,
/// or all of them at the size here. Null when it draws them as they were asked for.
pub fn tooMuch(count: u64, width: u32, height: u32) ?struct { count: u64, width: u32, height: u32 } {
    const each = @as(u64, width) * height;
    if (count * each <= max_pixels) return null;
    const shrink = @sqrt(@as(f64, @floatFromInt(max_pixels)) / @as(f64, @floatFromInt(count * each)));
    return .{
        .count = max_pixels / each,
        .width = @max(@as(u32, @intFromFloat(@as(f64, @floatFromInt(width)) * shrink)), 1),
        .height = @max(@as(u32, @intFromFloat(@as(f64, @floatFromInt(height)) * shrink)), 1),
    };
}

/// The refusal of a call that asks for more pixels than one call draws, or null. `frames` is what it
/// may ask fewer of besides views.
fn refuseTooMuch(result: *api.RenderAssetResult, count: u64, request: api.RenderAssetRequest, frames: []const u8) error{OutOfMemory}!?api.RenderAssetResult {
    const instead = tooMuch(count, request.width, request.height) orelse return null;
    return try refuse(result, "{d} pictures of {d}x{d} are more than one call draws: ask for {d} or fewer at that size (fewer views, or fewer {s}), or for all {d} at {d}x{d} or smaller", .{ count, request.width, request.height, instead.count, frames, count, instead.width, instead.height });
}

/// **`render_asset`**: see the file comment. Everything in the answer lives
/// in its arena (`RenderAssetResult.deinit`).
pub fn renderAsset(session: *Session, allocator: Allocator, request: api.RenderAssetRequest) api.Error!api.RenderAssetResult {
    const arena = try api.newArena(allocator);
    errdefer api.freeArena(arena);
    const scratch = arena.allocator();
    var result = api.RenderAssetResult{ .arena = arena };
    var clock = bench.Stopwatch.start(session.io);
    result.file = try scratch.dupe(u8, request.file);

    // ── What is asked for ──
    const ref = asset_path.parseRef(request.file);
    const under_assets = std.mem.startsWith(u8, ref.path, asset_path.assets_dir ++ "/");
    // The one model outside assets/ it draws: a Tripo job's own, so the person
    // sees it the engine's way before `tripo_import` (`assets/tripo_preview.zig`).
    const tripo_model = tripo_preview.isModel(ref.path);
    if (ref.path.len == 0 or !(under_assets or tripo_model) or asset_path.escapesProject(ref.path)) {
        return refuse(&result, "render_asset draws a model under assets/ (assets/x.glb, or assets/x.glb#Node) — the one exception is a Tripo job's own model before it is imported (art/tripo/<job>/….glb) — and \"{s}\" is not one; a file elsewhere comes in first with import_asset (`zigame asset <dir> add <file>`)", .{request.file});
    }
    if (asset_path.kindOf(ref.path) != .gltf) {
        return refuse(&result, "{s} is not a .glb or .gltf file", .{ref.path});
    }
    if (request.file.len >= (components.MeshRenderer{}).mesh.len) {
        return refuse(&result, "{s} is longer than a MeshRenderer can name ({d} bytes)", .{ request.file, (components.MeshRenderer{}).mesh.len - 1 });
    }
    const wanted: []const []const u8 = if (request.views.len > 0) request.views else if (request.clip.len > 0) &clip_picture.default_views else &(named_views ++ .{turntable});
    if (wanted.len > max_views) return refuse(&result, "at most {d} views at once", .{max_views});
    for (wanted) |view| {
        if (!knownView(view)) return refuse(&result, "no view is called {s}: the views are front, back, left, right, top, three_quarter and turntable (or none alone, for the numbers only)", .{view});
        if (std.mem.eql(u8, view, no_view) and wanted.len != 1) return refuse(&result, "none draws nothing, so it is the only view asked for", .{});
        if (std.mem.eql(u8, view, turntable) and request.clip.len > 0) return refuse(&result, "the turntable goes round a model that stands still: a clip is seen from front, back, left, right, top and three_quarter", .{});
    }
    const numbers_only = wanted.len == 1 and std.mem.eql(u8, wanted[0], no_view);
    if (request.width == 0 or request.height == 0 or request.width > api.max_render_side or request.height > api.max_render_side) {
        return refuse(&result, "a picture is 1 to {d} pixels a side", .{api.max_render_side});
    }
    const out_relative = if (request.out_dir.len > 0) blk: {
        const cleaned = try scratch.dupe(u8, request.out_dir);
        std.mem.replaceScalar(u8, cleaned, '\\', '/');
        if (!std.mem.startsWith(u8, cleaned, ".zigame/") or asset_path.escapesProject(cleaned)) {
            return refuse(&result, "the pictures go under .zigame/ (never project content), not {s}", .{request.out_dir});
        }
        break :blk std.mem.trimEnd(u8, cleaned, "/");
    } else try defaultOutDir(scratch, ref, request.clip, request.body);
    const frames = std.math.clamp(request.turntable_frames, 1, max_turntable_frames);
    if (!numbers_only) {
        var count: u64 = 0;
        for (wanted) |view| count += if (std.mem.eql(u8, view, turntable)) frames else 1;
        if (try refuseTooMuch(&result, count, request, "turntable frames")) |refusal| return refusal;
    }

    // ── The file, read the way the renderer reads it ──
    const absolute = session.project.resolve(scratch, ref.path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(&result, "{s} is not inside the project", .{ref.path}),
    };
    var diag = gltf.Diag{};
    var model = gltf.loadFile(allocator, absolute, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadFailed => return refuse(&result, "{s} does not exist or cannot be read", .{ref.path}),
        else => return refuse(&result, "{s} is not a model this engine reads ({s}{s}{s})", .{ ref.path, @errorName(err), if (diag.len > 0) ": " else "", diag.message() }),
    };
    defer model.deinit();
    const settings = import_settings.read(scratch, &session.project, ref.path).modelImport();
    model.applyImport(settings) catch |err| {
        return refuse(&result, "{s}: its import settings could not be applied ({s})", .{ ref.path, @errorName(err) });
    };
    try kept_clips.addTo(.disk, allocator, absolute, ref.path, &model);
    result.import_applied = !settings.isNone();
    if (ref.fragment) |node| {
        if (!model.hasPrimitiveNamed(node)) {
            return refuse(&result, "{s} has no node called \"{s}\" (it has: {s})", .{ ref.path, node, try primitiveNames(scratch, &model) });
        }
    }
    const bounds = model.boundsNamed(ref.fragment) orelse return refuse(&result, "{s} has nothing to draw (no vertices)", .{request.file});
    for (0..3) |axis| {
        if (!std.math.isFinite(bounds.min[axis]) or !std.math.isFinite(bounds.max[axis])) {
            return refuse(&result, "{s} has vertex positions that are not numbers", .{request.file});
        }
        result.bounds_min[axis] = bounds.min[axis];
        result.bounds_max[axis] = bounds.max[axis];
        result.size[axis] = bounds.max[axis] - bounds.min[axis];
    }
    try measure(scratch, &result, &model, ref.fragment);
    const strip: ?clip_picture.ClipPicture = if (request.clip.len > 0) blk: {
        const found = clip_picture.ClipPicture.of(scratch, session.allocator, &model, ref.path, ref.fragment, request.clip, frames, &result.refused) catch return error.OutOfMemory;
        const clip = found orelse return result;
        if (wanted.len * clip.times.len > max_clip_pictures) {
            return refuse(&result, "{d} pictures of a clip from {d} views are too many at once (at most {d} in all): ask for fewer of either", .{ clip.times.len, wanted.len, max_clip_pictures });
        }
        if (!numbers_only) {
            if (try refuseTooMuch(&result, wanted.len * clip.times.len, request, "frames")) |refusal| return refusal;
        }
        result.clip = .{ .name = try scratch.dupe(u8, request.clip), .seconds = clip.seconds, .times = clip.times };
        break :blk clip;
    } else null;
    if (numbers_only) {
        result.ok = true;
        result.milliseconds = clock.lap() / std.time.ns_per_ms;
        return result;
    }

    // ── The pictures ──
    var body: ?BodyPicture = if (request.body)
        (try BodyPicture.read(scratch, session, &model, ref.path, settings.rootMatrix(), &result.refused)) orelse return result
    else
        null;
    if (body) |*picture| result.body = picture.file;
    const renderer = session.renderer orelse {
        result.milliseconds = clock.lap() / std.time.ns_per_ms;
        return refuse(&result, "this session has no renderer (no GPU here): the numbers are the file's, nothing was drawn", .{});
    };
    result.out_dir = out_relative;
    const out_absolute = session.project.resolveForWrite(scratch, out_relative) catch return refuse(&result, "the pictures go under .zigame/ (never project content), not {s}", .{out_relative});
    std.Io.Dir.cwd().createDirPath(session.io, out_absolute) catch |err| {
        log.err("render_asset: create {s} ({s})", .{ out_relative, @errorName(err) });
        return error.IoFailed;
    };
    // The file as it is on disk NOW, not a copy the renderer read earlier.
    renderer.invalidateAsset(ref.path);
    var studio = Studio.init(session.allocator, request.file) catch return error.OutOfMemory;
    defer studio.deinit();
    const framed = if (strip) |*clip| clip.bounds else bounds;
    if (strip) |*clip| studio.layFloor(clip.ground, framed) catch return error.OutOfMemory;

    const shots = try shotsOf(scratch, wanted, frames, if (strip) |*clip| clip else null);
    const aspect = @as(f32, @floatFromInt(request.width)) / @as(f32, @floatFromInt(request.height));
    // Each picture goes to its place on the sheet as soon as it is drawn: all of
    // them at once, as large as they may be, would be more than there is memory.
    const row: u32 = if (strip) |*clip| clip_picture.columnsFor(@intCast(wanted.len), @intCast(clip.times.len)) else 0;
    const places = try scratch.alloc(usize, shots.len);
    var count: usize = 0;
    for (shots, places) |*shot, *place| {
        // A view's strip begins a row.
        if (row > 0 and shot.moment == 0 and shots.len > wanted.len) {
            while (count % row != 0) count += 1;
        }
        place.* = count;
        count += 1;
    }
    var sheet = try if (row > 0)
        Sheet.begin(session.allocator, count, request.width, request.height, strip_max_side, row)
    else
        Sheet.begin(session.allocator, count, request.width, request.height, sheet_max_side, columnsFor(count));
    defer sheet.deinit(session.allocator);
    var paths: std.ArrayList([]const u8) = .empty;
    const names = try scratch.alloc([]const u8, shots.len);
    for (shots, names, places) |*shot, *name, place| {
        name.* = shot.name;
        var frame = frameCamera(framed, shot.angle, aspect);
        if (strip) |*clip| {
            // The floor comes nearer than the model does.
            frame.near = @min(frame.near, frame.distance * 0.05);
            studio.world.setComponent(studio.model, components.Animator, clip.playing(shot.moment)) catch return error.OutOfMemory;
            if (body) |*picture| picture.follow(session.allocator, &model, clip.clip, clip.times[shot.moment]) catch return error.OutOfMemory;
        }
        studio.place(frame) catch return error.OutOfMemory;
        const pixels = renderer.render(session.allocator, &studio.world, .game, request.width, request.height, 0) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.err("render_asset: render {s} ({s})", .{ shot.name, picture_errors.words(err) });
                return picture_errors.of(err);
            },
        };
        defer session.allocator.free(pixels);
        if (body) |*picture| {
            const position = math.vec3(frame.position[0], frame.position[1], frame.position[2]);
            try picture.over(session.allocator, pixels, request.width, request.height, position, frame.rotation, frame.fov_degrees, frame.near, frame.far);
        }
        const relative = try std.fmt.allocPrint(scratch, "{s}/{s}.png", .{ out_relative, shot.name });
        try writePng(session, try std.fmt.allocPrint(scratch, "{s}{c}{s}.png", .{ out_absolute, std.fs.path.sep, shot.name }), request.width, request.height, pixels);
        try paths.append(scratch, relative);
        sheet.put(place, .{ .pixels = pixels, .label = shot.label });
    }
    result.paths = paths.items;
    result.views = names;
    try writePng(session, try std.fmt.allocPrint(scratch, "{s}{c}sheet.png", .{ out_absolute, std.fs.path.sep }), sheet.width, sheet.height, sheet.pixels);
    result.sheet = try std.fmt.allocPrint(scratch, "{s}/sheet.png", .{out_relative});
    result.sheet_columns = sheet.columns;
    result.ok = true;
    result.milliseconds = clock.lap() / std.time.ns_per_ms;
    log.info("render_asset: {d} pictures of {s} in {s} ({d} ms)", .{ result.paths.len, request.file, out_relative, result.milliseconds });
    return result;
}

/// The vtable entry (`Session.ops()`).
pub fn opRenderAsset(ctx: *anyopaque, allocator: Allocator, request: api.RenderAssetRequest) api.Error!api.RenderAssetResult {
    const session: *Session = @ptrCast(@alignCast(ctx));
    return renderAsset(session, allocator, request);
}

// ─── The answer as JSON (the MCP tool and `--json`) ─────────────────────────

/// A length rounded to a tenth of a millimetre, so the JSON reads `1.2`
/// rather than `1.2000000476837158`.
fn rounded(value: f32) f64 {
    return @round(@as(f64, value) * 10000.0) / 10000.0;
}

fn writeTriple(json: *Stringify, value: [3]f32) Stringify.Error!void {
    try json.beginArray();
    for (value) |lane| try json.write(rounded(lane));
    try json.endArray();
}

fn writeShapes(json: *Stringify, morphs: []const api.AssetMorph) Stringify.Error!void {
    try json.objectField("morphs");
    try json.beginArray();
    for (morphs) |morph| {
        try json.beginObject();
        try json.objectField("primitive");
        try json.write(morph.primitive);
        try json.objectField("targets");
        try json.write(morph.targets);
        try json.objectField("names");
        try json.write(morph.names);
        try json.objectField("default_weights");
        try json.beginArray();
        for (morph.default_weights) |weight| try json.write(rounded(weight));
        try json.endArray();
        try json.endObject();
    }
    try json.endArray();
}

fn writeWornShapes(json: *Stringify, morphs: []const api.AssetMorph) Stringify.Error!void {
    try json.objectField("morphs");
    try json.beginArray();
    var room = shapes_room;
    const told = for (morphs, 0..) |*morph, index| {
        const takes = morph.primitive.len + 60;
        if (takes > room) break index;
        room -= takes;
        try json.beginObject();
        try json.objectField("primitive");
        try json.write(morph.primitive);
        try json.objectField("targets");
        try json.write(morph.targets);
        try json.objectField("worn");
        try json.beginArray();
        var part_room: usize = @min(worn_room, room);
        room -= part_room;
        var left: usize = 0;
        for (morph.default_weights, 0..) |weight, target| {
            if (weight == 0) continue;
            // By its number where the file names none, as a `BlendShapes` has it.
            var number: [20]u8 = undefined;
            const named = target < morph.names.len and morph.names[target].len > 0;
            const name = if (named) morph.names[target] else std.fmt.bufPrint(&number, "{d}", .{target}) catch unreachable;
            if (left > 0 or name.len + 30 > part_room) {
                left += 1;
                continue;
            }
            part_room -= name.len + 30;
            try json.beginObject();
            try json.objectField("shape");
            try json.write(name);
            try json.objectField("weight");
            try json.write(rounded(weight));
            try json.endObject();
        }
        room += part_room;
        try json.endArray();
        if (left > 0) {
            try json.objectField("more_worn");
            try json.write(left);
        }
        try json.endObject();
    } else morphs.len;
    try json.endArray();
    if (told < morphs.len) {
        try json.objectField("more_morphs");
        try json.write(morphs.len - told);
    }
    if (morphs.len > 0) {
        try json.objectField("morphs_note");
        try json.write("detail lists every shape with its weight");
    }
}

/// Which of a model's shapes (morph targets) an answer names.
pub const NamedShapes = enum {
    /// All, each with the weight its file gives it: for a program, and for who asks.
    every,
    /// How many each part has, and those its file wears: for an agent, which reads
    /// every answer again and again (`mcp/answer_budget.zig`).
    worn,
};

/// The characters that `NamedShapes.worn` may take, and one part's worn shapes of them.
const shapes_room: usize = 1_500;
const worn_room: usize = 300;

/// `render_asset`'s answer, the same text for every door but for its shapes.
pub fn writeJson(json: *Stringify, result: *const api.RenderAssetResult, shapes: NamedShapes) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("ok");
    try json.write(result.ok);
    try json.objectField("refused");
    try json.write(result.refused);
    try json.objectField("file");
    try json.write(result.file);
    if (result.body.len > 0) {
        try json.objectField("body");
        try json.write(result.body);
    }
    if (result.clip) |*clip| {
        try json.objectField("clip");
        try json.beginObject();
        try json.objectField("name");
        try json.write(clip.name);
        try json.objectField("seconds");
        try json.write(rounded(clip.seconds));
        try json.objectField("times");
        try json.beginArray();
        for (clip.times) |time| try json.write(rounded(time));
        try json.endArray();
        try json.endObject();
    }
    try json.objectField("out_dir");
    try json.write(result.out_dir);
    try json.objectField("sheet");
    try json.write(result.sheet);
    try json.objectField("sheet_columns");
    try json.write(result.sheet_columns);
    try json.objectField("views");
    try json.write(result.views);
    try json.objectField("paths");
    try json.write(result.paths);
    try json.objectField("bounds_min");
    try writeTriple(json, result.bounds_min);
    try json.objectField("bounds_max");
    try writeTriple(json, result.bounds_max);
    try json.objectField("size");
    try writeTriple(json, result.size);
    try json.objectField("primitives");
    try json.write(result.primitives);
    try json.objectField("triangles");
    try json.write(result.triangles);
    try json.objectField("vertices");
    try json.write(result.vertices);
    try json.objectField("materials");
    try json.beginArray();
    for (result.materials) |material| {
        try json.beginObject();
        try json.objectField("name");
        try json.write(material.name);
        try json.objectField("base_color");
        try json.beginArray();
        for (material.base_color) |lane| try json.write(rounded(lane));
        try json.endArray();
        try json.objectField("textured");
        try json.write(material.textured);
        try json.objectField("emissive");
        try writeTriple(json, material.emissive);
        try json.objectField("alpha_cutoff");
        try json.write(rounded(material.alpha_cutoff));
        try json.objectField("double_sided");
        try json.write(material.double_sided);
        try json.objectField("unlit");
        try json.write(material.unlit);
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("skins");
    try json.beginArray();
    for (result.skins) |skin| {
        try json.beginObject();
        try json.objectField("name");
        try json.write(skin.name);
        try json.objectField("joints");
        try json.write(skin.joints);
        try json.endObject();
    }
    try json.endArray();
    switch (shapes) {
        .every => try writeShapes(json, result.morphs),
        .worn => try writeWornShapes(json, result.morphs),
    }
    try json.objectField("nodes");
    try json.write(result.nodes);
    try json.objectField("animations");
    try json.write(result.animations);
    try json.objectField("variants");
    try json.write(result.variants);
    try json.objectField("import_applied");
    try json.write(result.import_applied);
    try json.objectField("milliseconds");
    try json.write(result.milliseconds);
    try json.endObject();
}

test {
    _ = @import("asset_render_ops_tests.zig");
}
