//! **The street** (docs/TESTING.md → "Targets"): a generated scene of 100,000
//! still objects, nearly all of them behind a wall. A town of small houses,
//! each four walls and a roof around ninety-five things standing on its floor,
//! and a camera that walks down the middle of its street and looks about: what
//! it sees is a few hundred walls, and what it does not see must cost nothing,
//! with nothing in the scene to say so (docs/RENDERING.md → "What hides what").
//!
//! **The town** is the same street in the evening: a sun with four cascades that
//! turns, forty lamps along the verges, a quarter of them spots, and one crowd
//! that walks down it. It is what shadow maps are measured on (docs/RENDERING.md
//! → "Kept shadow maps"), with a camera that walks and with one that stands.
//!
//! The door is `zig build fixtures -- --street <project> [--objects N]`, and
//! `--town` for the other; the
//! render tests build a small one (`gpu/world_occlusion_render_tests.zig`).
//! Deterministic: the same `Spec` writes the same bytes on every machine.
const std = @import("std");
const footprint = @import("../scene/footprint.zig");

const Allocator = std.mem.Allocator;

/// What to generate.
pub const Spec = struct {
    /// Walls, roofs and the things behind them, all together.
    objects: u32 = 100_000,
    /// The town's light and life; null: the street, still.
    town: ?Town = null,
};

pub const Town = struct {
    lamps: u32 = 40,
    /// How many walk in the crowd.
    units: u32 = 200,
    /// Whether the camera walks, or stands where the street begins.
    walks: bool = true,
};

/// Where the town's two scenes go, project-relative.
pub const town_path = "scenes/town.json";
pub const town_still_path = "scenes/town_still.json";
/// The script its sun turns by.
pub const sun_script_path = "scripts/town_sun.lua";

/// A day in three quarters of an hour, as a game with days has it.
pub const sun_script_source =
    \\-- scripts/town_sun.lua -- written by the town fixture (src/harness/street_scene.zig).
    \\function on_start(self)
    \\  self.state.t = 0
    \\end
    \\
    \\function on_update(self, dt)
    \\  local s = self.state
    \\  s.t = s.t + dt
    \\  local turn = 0.4 + s.t * 0.00116
    \\  local down = -0.45
    \\  self:set("Transform", { rotation = {
    \\    x = math.cos(turn) * math.sin(down), y = math.sin(turn) * math.cos(down),
    \\    z = -math.sin(turn) * math.sin(down), w = math.cos(turn) * math.cos(down),
    \\  } })
    \\end
    \\
;

/// Where the scene goes, project-relative.
pub const scene_path = "scenes/street.json";
/// The script the camera walks by.
pub const script_path = "scripts/street_walk.lua";
/// The camera, the sun and the ground.
pub const fixed_entities: u32 = 3;
/// Objects of one house: four walls, a roof and what stands inside.
pub const per_house: u32 = 100;

const parts = 5;
/// Houses on each side of the street, one behind the other.
const deep = 10;
/// Metres from one house to the next, and its own size.
const pitch: f32 = 10.5;
const side: f32 = 10;
const wall_height: f32 = 4;
const wall_thickness: f32 = 0.3;
/// From the middle of the street to the first wall.
const verge: f32 = 5;

/// Down the street at a walk, looking to one side and the other.
pub const script_source =
    \\-- scripts/street_walk.lua -- written by the street fixture (src/harness/street_scene.zig).
    \\function on_start(self)
    \\  self.state.t = 0
    \\end
    \\
    \\function on_update(self, dt)
    \\  local s = self.state
    \\  s.t = s.t + dt
    \\  local half = math.sin(s.t * 0.9) * 0.45
    \\  self:set("Transform", {
    \\    position = { x = math.sin(s.t * 0.7) * 2, y = 1.7, z = -s.t * 3 },
    \\    rotation = { x = 0, y = math.sin(half), z = 0, w = math.cos(half) },
    \\  })
    \\end
    \\
;

/// One object: a built-in mesh in a built-in colour, standing somewhere.
pub const Object = struct {
    mesh: []const u8,
    material: []const u8,
    position: [3]f32,
    scale: [3]f32,
    /// A turn about the vertical, in radians.
    yaw: f32 = 0,
};

const shapes = [_][]const u8{ "cube", "sphere", "cylinder", "cone", "torus" };
const colours = [_][]const u8{ "blue", "orange", "green", "yellow", "red", "white", "gold", "metal" };
const plasters = [_][]const u8{ "#c8b59a", "#a9907a", "#b7bcc0", "#d8cfc0" };

/// How many entities the scene holds.
pub fn entityCount(spec: Spec) u32 {
    return fixed_entities + spec.objects + if (spec.town) |town| town.lamps + 2 else 0;
}

/// Object `index` of the town: a house after another, each its walls first.
pub fn object(index: u32) Object {
    const house = index / per_house;
    const part = index % per_house;
    const left = house % 2 == 0;
    const row: f32 = @floatFromInt((house / 2) % deep);
    const along: f32 = @floatFromInt(house / 2 / deep);
    const middle = [2]f32{ (verge + side / 2 + row * pitch) * @as(f32, if (left) -1 else 1), -along * pitch };
    const plaster = plasters[house % plasters.len];
    if (part < parts) {
        const half = (side - wall_thickness) / 2;
        const shape: struct { at: [3]f32, size: [3]f32 } = switch (part) {
            0 => .{ .at = .{ -half, wall_height / 2, 0 }, .size = .{ wall_thickness, wall_height, side } },
            1 => .{ .at = .{ half, wall_height / 2, 0 }, .size = .{ wall_thickness, wall_height, side } },
            2 => .{ .at = .{ 0, wall_height / 2, -half }, .size = .{ side, wall_height, wall_thickness } },
            3 => .{ .at = .{ 0, wall_height / 2, half }, .size = .{ side, wall_height, wall_thickness } },
            else => .{ .at = .{ 0, wall_height + wall_thickness / 2, 0 }, .size = .{ side, wall_thickness, side } },
        };
        return .{
            .mesh = "cube",
            .material = plaster,
            .position = .{ middle[0] + shape.at[0], shape.at[1], middle[1] + shape.at[2] },
            .scale = shape.size,
        };
    }
    // Seven by seven on the floor, and another layer over them.
    const thing = part - parts;
    const column: f32 = @floatFromInt(thing % 7);
    const line: f32 = @floatFromInt(thing / 7 % 7);
    const layer: f32 = @floatFromInt(thing / 49);
    const roll = mixed(index);
    const size = 0.5 + @as(f32, @floatFromInt(roll % 5)) * 0.1;
    return .{
        .mesh = shapes[(roll >> 4) % shapes.len],
        .material = colours[(roll >> 9) % colours.len],
        .position = .{ middle[0] + (column - 3) * 1.25, 0.5 + layer * 1.2, middle[1] + (line - 3) * 1.25 },
        .scale = .{ size, size, size },
        .yaw = @as(f32, @floatFromInt((roll >> 14) % 16)) * 0.4,
    };
}

/// The bits of `value` spread over all thirty-two.
fn mixed(value: u32) u32 {
    var bits = value *% 0x9e3779b1;
    bits ^= bits >> 15;
    bits *%= 0x85ebca77;
    bits ^= bits >> 13;
    return bits;
}

/// How long the street is, in metres.
pub fn length(spec: Spec) f32 {
    const houses = (spec.objects + per_house - 1) / per_house;
    return @as(f32, @floatFromInt((houses + 2 * deep - 1) / (2 * deep))) * pitch;
}

/// The scene file's text. Caller frees.
pub fn sceneJson(allocator: Allocator, spec: Spec) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    writeScene(&out.writer, spec) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeScene(writer: *std.Io.Writer, spec: Spec) std.Io.Writer.Error!void {
    try writer.writeAll("{\"zigame_scene\":1,\"entities\":[\n");
    if (spec.town) |town| try writeEvening(writer, town) else try writer.writeAll(
        \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,1.7,0]},"Camera":{"mode":"perspective","fov":60,"near":0.1,"far":1000,"active":true},"Script":{"path":"
    ++ script_path ++
        \\","enabled":true},"Environment":{"sky":"gradient","ambient_intensity":0.8}}},
        \\{"id":1,"name":"Sun","parent":null,"components":{"Transform":{"position":[0,10,0],"rotation":[-0.35355338,0.35355338,0.14644661,0.8535534]},"Light":{"kind":"directional","color":[1,0.96,0.9,1],"intensity":2.4,"cast_shadows":true}}},
        \\
    );
    try writer.writeAll(
        \\{"id":2,"name":"Ground","parent":null,"components":{"Transform":{"position":[0,0,
    );
    // Under every house, and forty metres on.
    const reach = length(spec);
    const across = 2 * (verge + deep * pitch) + 80;
    try writer.print("{d:.1}],\"scale\":[{d:.1},1,{d:.1}]}},\"MeshRenderer\":{{\"mesh\":\"plane\",\"material\":\"ground\"}}}}}}", .{
        -reach / 2, across / footprint.plane_size, (reach + 80) / footprint.plane_size,
    });
    for (0..spec.objects) |index| {
        const item = object(@intCast(index));
        try writer.print(",\n{{\"id\":{d},\"name\":\"Thing {d}\",\"parent\":null,\"components\":{{\"Transform\":{{\"position\":[{d:.2},{d:.2},{d:.2}],\"rotation\":[0,{d:.5},0,{d:.5}],\"scale\":[{d:.2},{d:.2},{d:.2}]}},\"MeshRenderer\":{{\"mesh\":\"{s}\",\"material\":\"{s}\"}}}}}}", .{
            fixed_entities + index, index,
            item.position[0],       item.position[1],
            item.position[2],       @sin(item.yaw / 2),
            @cos(item.yaw / 2),     item.scale[0],
            item.scale[1],          item.scale[2],
            item.mesh,              item.material,
        });
    }
    if (spec.town) |town| try writeTown(writer, town, fixed_entities + spec.objects);
    try writer.writeAll("\n]}\n");
}

/// The town's camera and its sun, in the street's places.
fn writeEvening(writer: *std.Io.Writer, town: Town) std.Io.Writer.Error!void {
    try writer.writeAll(
        \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,1.7,0]},"Camera":{"mode":"perspective","fov":60,"near":0.1,"far":1000,"active":true},
    );
    if (town.walks) try writer.writeAll("\"Script\":{\"path\":\"" ++ script_path ++ "\",\"enabled\":true},");
    try writer.writeAll(
        \\"Environment":{"sky":"gradient","ambient_intensity":0.4}}},
        \\{"id":1,"name":"Sun","parent":null,"components":{"Transform":{"position":[0,10,0],"rotation":[-0.4,0.17,0.08,0.9]},"Script":{"path":"
    ++ sun_script_path ++
        \\","enabled":true},"Light":{"kind":"directional","color":[1,0.86,0.7,1],"intensity":1.6,"cast_shadows":true,"shadow_cascades":4,"shadow_distance":120}}},
        \\
    );
}

/// Its lamps, and the crowd with what it walks to.
fn writeTown(writer: *std.Io.Writer, town: Town, first: u32) std.Io.Writer.Error!void {
    for (0..town.lamps) |index| {
        const along = -@as(f32, @floatFromInt(index / 2)) * 5 - 3;
        const across: f32 = if (index % 2 == 0) -(verge - 1.2) else verge - 1.2;
        // Every fourth hangs over the street and shines straight down.
        const spot = index % 4 == 3;
        try writer.print(",\n{{\"id\":{d},\"name\":\"Lamp {d}\",\"parent\":null,\"components\":{{\"Transform\":{{\"position\":[{d:.2},{d:.2},{d:.2}],\"rotation\":[-0.70710678,0,0,0.70710678]}},\"Light\":{{\"kind\":\"{s}\",\"color\":[1,0.74,0.42,1],\"intensity\":{d},\"range\":{d},\"cast_shadows\":true}}}}}}", .{
            first + index,                    index,
            if (spot) across / 2 else across, @as(f32, if (spot) 5.5 else 3.2),
            along,                            if (spot) "spot" else "point",
            @as(u32, if (spot) 40 else 14),   @as(u32, if (spot) 12 else 9),
        });
    }
    try writer.print(
        \\,
        \\{{"id":{d},"name":"Square","parent":null,"components":{{"Transform":{{"position":[0,0,-90]}},"Tag":{{"value":"square"}}}}}},
        \\{{"id":{d},"name":"Walkers","parent":null,"components":{{"Transform":{{"position":[0,0,-14]}},"Crowd":{{"capacity":{d},"spawn_at_start":{d},"spawn_radius":4,"region_size":240,"speed":1.4,"radius":0.3,"unit_height":1.7,"mesh":"cylinder","material":"orange","target_tag":"square","seed":7}}}}}}
    , .{ first + town.lamps, first + town.lamps + 1, town.units, town.units });
}

/// Write the scene and its camera's script into the project at `root` (which
/// must exist: `zigame new` it first). Answers how many bytes they are.
pub fn writeProject(io: std.Io, allocator: Allocator, root: []const u8, spec: Spec) !u64 {
    const scene = try sceneJson(allocator, spec);
    defer allocator.free(scene);
    var directory = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer directory.close(io);
    for ([_][]const u8{ scene_path, script_path }, [_][]const u8{ scene, script_source }) |path, bytes| {
        try directory.createDirPath(io, std.fs.path.dirname(path).?);
        try directory.writeFile(io, .{ .sub_path = path, .data = bytes });
    }
    return scene.len + script_source.len;
}

/// Write the town's two scenes and their scripts into the project at `root`.
pub fn writeTownProject(io: std.Io, allocator: Allocator, root: []const u8, spec: Spec) !u64 {
    var directory = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer directory.close(io);
    var written: u64 = 0;
    for ([_][]const u8{ "scenes", "scripts" }) |path| try directory.createDirPath(io, path);
    for ([_][]const u8{ town_path, town_still_path }, [_]bool{ true, false }) |path, walks| {
        var town = spec.town orelse Town{};
        town.walks = walks;
        const scene = try sceneJson(allocator, .{ .objects = spec.objects, .town = town });
        defer allocator.free(scene);
        try directory.writeFile(io, .{ .sub_path = path, .data = scene });
        written += scene.len;
    }
    for ([_][]const u8{ script_path, sun_script_path }, [_][]const u8{ script_source, sun_script_source }) |path, bytes| {
        try directory.writeFile(io, .{ .sub_path = path, .data = bytes });
        written += bytes.len;
    }
    return written;
}

test {
    _ = @import("street_scene_tests.zig");
}
