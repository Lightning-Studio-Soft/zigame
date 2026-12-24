//! **Four scenes made of air** (docs/TESTING.md → "Targets"): a street at night
//! with a hundred lamps in rain haze, a wide valley with fog lying in it and
//! hills kilometres off, a church the sun shines into, and a cave a torch is
//! carried through. What the air and the sky are looked at and measured on
//! (docs/RENDERING.md → "Air that light shines through", "The full sky").
//!
//! The door is `zig build fixtures -- --air <project>`. Deterministic: the
//! same bytes on every machine, `@sqrt` and the four operations alone.
const std = @import("std");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const street_path = "scenes/night_street.json";
pub const valley_path = "scenes/valley.json";
pub const church_path = "scenes/church.json";
pub const cave_path = "scenes/cave.json";
pub const map_path = "assets/heightmaps/valley.r16";
pub const torch_path = "scripts/torch.lua";

/// Lights of the street, the moon left out.
pub const street_lamps = 100;

const map_side = 513;
const map_metres: f32 = 8000;
const map_height: f32 = 1000;

/// The torch walks through the cave and back.
pub const torch_source =
    \\-- scripts/torch.lua -- written by the air fixture (src/harness/air_scenes.zig).
    \\function on_update(self, dt)
    \\  local s = self.state
    \\  s.t = (s.t or 0) + dt
    \\  self:set("Transform", { position = { x = math.sin(s.t * 0.8) * 1.2, y = 1.9, z = -9 - math.sin(s.t * 0.35) * 6 } })
    \\end
    \\
;

/// Writes entities one after another, numbered as they come.
const Scene = struct {
    out: *Writer,
    count: u32 = 0,

    fn begin(self: *Scene) Writer.Error!void {
        try self.out.writeAll("{\"zigame_scene\":1,\"entities\":[");
    }

    fn end(self: *Scene) Writer.Error!void {
        try self.out.writeAll("\n]}\n");
    }

    /// One entity; `components` is what stands between its braces.
    fn add(self: *Scene, name: []const u8, comptime components: []const u8, args: anytype) Writer.Error!void {
        try self.out.print("{s}\n{{\"id\":{d},\"name\":\"{s} {d}\",\"parent\":null,\"components\":{{", .{ if (self.count == 0) "" else ",", self.count, name, self.count });
        try self.out.print(components, args);
        try self.out.writeAll("}}");
        self.count += 1;
    }

    fn block(self: *Scene, name: []const u8, mesh: []const u8, colour: []const u8, at: [3]f32, size: [3]f32) Writer.Error!void {
        try self.add(name, "\"Transform\":{{\"position\":[{d:.2},{d:.2},{d:.2}],\"scale\":[{d:.2},{d:.2},{d:.2}]}},\"MeshRenderer\":{{\"mesh\":\"{s}\",\"material\":\"{s}\"}},\"Material\":{{\"roughness\":0.85}}", .{ at[0], at[1], at[2], size[0], size[1], size[2], mesh, colour });
    }

    fn glowing(self: *Scene, at: [3]f32, size: [3]f32, light: [3]f32) Writer.Error!void {
        try self.add("Glow", "\"Transform\":{{\"position\":[{d:.2},{d:.2},{d:.2}],\"scale\":[{d:.2},{d:.2},{d:.2}]}},\"MeshRenderer\":{{\"mesh\":\"cube\",\"material\":\"white\",\"cast_shadows\":false}},\"Material\":{{\"emissive\":[{d:.2},{d:.2},{d:.2},1],\"emissive_strength\":3}}", .{ at[0], at[1], at[2], size[0], size[1], size[2], light[0], light[1], light[2] });
    }
};

/// The bits of `value` spread over all thirty-two.
fn mixed(value: u32) u32 {
    var bits = value *% 0x9e3779b1;
    bits ^= bits >> 15;
    bits *%= 0x85ebca77;
    bits ^= bits >> 13;
    return bits;
}

/// A number from 0 to 1 out of `value`.
fn chance(value: u32) f32 {
    return @as(f32, @floatFromInt(mixed(value) & 0xffff)) / 65535.0;
}

fn writeStreet(out: *Writer) Writer.Error!void {
    var scene = Scene{ .out = out };
    try scene.begin();
    try scene.add("Camera", "\"Transform\":{{\"position\":[-1.2,1.7,4],\"rotation\":[0.035,0,0,0.99939]}},\"Camera\":{{\"fov\":62,\"near\":0.1,\"far\":600}},\"PostProcess\":{{\"bloom\":0.25,\"fxaa\":true}}", .{});
    try scene.add("Sky", "\"Environment\":{{\"sky\":\"gradient\",\"zenith_color\":[0.002,0.004,0.010,1],\"horizon_color\":[0.010,0.012,0.020,1],\"ground_color\":[0.003,0.003,0.004,1],\"air\":true,\"air_density\":0.03,\"air_height\":4,\"air_height_falloff\":0.09,\"air_distance\":170,\"air_light\":4,\"air_ambient\":5,\"air_anisotropy\":0.3,\"air_noise\":0.45,\"air_noise_size\":7,\"air_wind\":[0.7,0,0.3]}}", .{});
    try scene.add("Moon", "\"Transform\":{{\"position\":[0,40,0],\"rotation\":[-0.4,0.25,0.12,0.87]}},\"Light\":{{\"kind\":\"directional\",\"color\":[0.55,0.68,1,1],\"intensity\":0.06,\"shadow_cascades\":3,\"shadow_distance\":90}}", .{});
    try scene.add("Road", "\"Transform\":{{\"position\":[0,0,-70],\"scale\":[12,1,18]}},\"MeshRenderer\":{{\"mesh\":\"plane\",\"material\":\"#1b1c20\"}},\"Material\":{{\"roughness\":0.35}}", .{});
    for ([_]f32{ -1, 1 }, 0..) |side, edge| {
        try scene.block("Pavement", "cube", "#3a3a3e", .{ side * 5.6, 0.08, -70 }, .{ 2.6, 0.16, 160 });
        var along: f32 = 6;
        var number: u32 = 0;
        while (along > -140) : (number += 1) {
            const roll = mixed(number * 2 + @as(u32, @intCast(edge)));
            const wide = 7 + 5 * chance(roll);
            const tall = 8 + 11 * chance(roll +% 1);
            const plaster = ([_][]const u8{ "#6b5a4c", "#57504a", "#4c5258", "#705f56" })[roll % 4];
            try scene.block("House", "cube", plaster, .{ side * 11.4, tall / 2, along - wide / 2 }, .{ 9, tall, wide - 0.5 });
            var row: f32 = 0;
            while (3 + row * 3 < tall - 1) : (row += 1) {
                var column: f32 = 0;
                while (column < 3) : (column += 1) {
                    const key = roll +% @as(u32, @intFromFloat(row * 7 + column * 3 + 5));
                    if (chance(key) < 0.6) continue;
                    try scene.glowing(.{ side * 6.89, 3 + row * 3, along - wide * (0.2 + 0.3 * column) }, .{ 0.06, 1.4, 1 }, .{ 0.5, 0.33, 0.14 });
                }
            }
            along -= wide;
        }
    }
    // Lamps down both sides, and between them the lights over the doors.
    for (0..street_lamps) |index| {
        const side: f32 = if (index % 2 == 0) -1 else 1;
        const pair: f32 = @floatFromInt(index / 2);
        if (index < 28) {
            const at = [3]f32{ side * 4.5, 5.4, 1 - pair * 11 - (side + 1) * 2.7 };
            try scene.block("Post", "cylinder", "#17181a", .{ at[0] + side * 0.7, 2.7, at[2] }, .{ 0.12, 5.4, 0.12 });
            try scene.block("Arm", "cube", "#17181a", .{ at[0] + side * 0.3, 5.5, at[2] }, .{ 0.9, 0.08, 0.1 });
            try scene.glowing(.{ at[0], 5.42, at[2] }, .{ 0.4, 0.06, 0.2 }, .{ 2.4, 1.5, 0.7 });
            try scene.add("Lamp", "\"Transform\":{{\"position\":[{d:.2},{d:.2},{d:.2}],\"rotation\":[-0.7071068,0,0,0.7071068]}},\"Light\":{{\"kind\":\"spot\",\"color\":[1,0.72,0.38,1],\"intensity\":95,\"range\":13,\"inner_cone\":22,\"outer_cone\":50,\"cast_shadows\":{s}}}", .{ at[0], at[1] - 0.1, at[2], if (index < 8) "true" else "false" });
        } else {
            const door: f32 = @floatFromInt((index - 28) / 2);
            const key: u32 = @intCast(index);
            const tint: [3]f32 = if (chance(key) > 0.7) .{ 0.3, 0.75, 1 } else if (chance(key +% 9) > 0.6) .{ 1, 0.25, 0.35 } else .{ 1, 0.7, 0.4 };
            const at = [3]f32{ side * 6.6, 2.7, 3 - door * 3.9 - side };
            try scene.glowing(at, .{ 0.1, 0.18, 0.5 }, tint);
            try scene.add("Door light", "\"Transform\":{{\"position\":[{d:.2},{d:.2},{d:.2}]}},\"Light\":{{\"kind\":\"point\",\"color\":[{d:.2},{d:.2},{d:.2},1],\"intensity\":5,\"range\":6,\"cast_shadows\":false}}", .{ side * 6.2, at[1], at[2], tint[0], tint[1], tint[2] });
        }
    }
    try scene.end();
}

/// Height of the valley's ground, 0 to 1, at a point of the map (0 to 1 each
/// way): a river plain with hills that grow toward the edges.
pub fn ground(x: f32, z: f32) f32 {
    // The plain winds: its middle moves with z.
    const bend = 0.5 + 0.06 * wave(z * 1.7 + 0.2);
    const away = @abs(x - bend) * 2;
    const slope = smooth((away - 0.10) / 0.55);
    var rough: f32 = 0;
    var size: f32 = 7;
    var strength: f32 = 0.5;
    for (0..6) |octave| {
        // Ridges: the crease of the noise turned up.
        const ridge = 1 - @abs(noise(x * size, z * size, @intCast(octave)) * 2 - 1);
        rough += ridge * ridge * strength;
        size *= 2.03;
        strength *= 0.47;
    }
    return std.math.clamp(0.02 + slope * (0.15 + 0.75 * rough) + 0.012 * rough, 0, 1);
}

/// A wave of period 1 between -1 and 1, without a sine.
fn wave(at: f32) f32 {
    const part = at - @floor(at);
    const half = @abs(part * 2 - 1);
    return smooth(half) * 2 - 1;
}

fn smooth(at: f32) f32 {
    const clean = std.math.clamp(at, 0, 1);
    return clean * clean * (3 - 2 * clean);
}

fn noise(x: f32, z: f32, layer: u32) f32 {
    const left = @floor(x);
    const top = @floor(z);
    const across = smooth(x - left);
    const down = smooth(z - top);
    const column: u32 = @intFromFloat(left);
    const row: u32 = @intFromFloat(top);
    const seed = layer *% 0x6b43a9b5;
    const a = chance(column +% row *% 7919 +% seed);
    const b = chance(column +% 1 +% row *% 7919 +% seed);
    const c = chance(column +% (row +% 1) *% 7919 +% seed);
    const d = chance(column +% 1 +% (row +% 1) *% 7919 +% seed);
    return (a + (b - a) * across) * (1 - down) + (c + (d - c) * across) * down;
}

/// Metres of height at a place in the valley's world.
fn groundAt(x: f32, z: f32) f32 {
    return ground(x / map_metres + 0.5, z / map_metres + 0.5) * map_height;
}

fn writeValley(out: *Writer) Writer.Error!void {
    var scene = Scene{ .out = out };
    try scene.begin();
    const eye = [3]f32{ -420, 0, 1500 };
    try scene.add("Camera", "\"Transform\":{{\"position\":[{d:.1},{d:.1},{d:.1}],\"rotation\":[-0.0305,-0.0784,-0.0024,0.9964]}},\"Camera\":{{\"fov\":55,\"near\":0.3,\"far\":9000}},\"PostProcess\":{{\"bloom\":0.1,\"fxaa\":true}}", .{ eye[0], groundAt(eye[0], eye[2]) + 60, eye[2] });
    try scene.add("Sky", "\"Environment\":{{\"sky\":\"atmosphere\",\"atmosphere_model\":\"full\",\"time_of_day\":6.9,\"sun_tilt\":-35,\"air\":true,\"air_density\":0.006,\"air_height\":52,\"air_height_falloff\":0.035,\"air_distance\":900,\"air_anisotropy\":0.6,\"air_noise\":0.7,\"air_noise_size\":120,\"air_wind\":[2,0,1]}}", .{});
    try scene.add("Sun", "\"Transform\":{{\"position\":[0,100,0]}},\"Light\":{{\"kind\":\"directional\",\"color\":[1,1,1,1],\"intensity\":3.5,\"shadow_cascades\":4,\"shadow_distance\":1500}}", .{});
    try scene.add("Land", "\"Transform\":{{\"position\":[0,0,0]}},\"Terrain\":{{\"heightmap\":\"heightmaps/valley.r16\",\"size\":{d:.0},\"height\":{d:.0},\"material\":\"#55702f\"}},\"TerrainMaterials\":{{\"materials\":[{{\"material\":\"#6d675c\",\"slope_min\":30,\"slope_blend\":10}},{{\"material\":\"#e8ebee\",\"height_min\":560,\"height_blend\":80,\"slope_max\":50}}]}}", .{ map_metres, map_height });
    // Firs on the slopes below the eye.
    var made: u32 = 0;
    var tried: u32 = 0;
    while (made < 900) : (tried += 1) {
        const x = -900 + 1500 * chance(tried *% 3);
        const z = 1500 - 1700 * chance(tried *% 3 +% 1);
        const foot = groundAt(x, z);
        if (foot > 330) continue;
        const tall = 14 + 14 * chance(tried *% 3 +% 2);
        try scene.add("Fir", "\"Transform\":{{\"position\":[{d:.1},{d:.1},{d:.1}],\"scale\":[{d:.1},{d:.1},{d:.1}]}},\"MeshRenderer\":{{\"mesh\":\"cone\",\"material\":\"#1f3a1c\"}},\"Material\":{{\"roughness\":0.95}}", .{ x, foot + tall / 2 - 0.6, z, tall * 0.42, tall, tall * 0.42 });
        made += 1;
    }
    try scene.end();
}

fn writeChurch(out: *Writer) Writer.Error!void {
    var scene = Scene{ .out = out };
    try scene.begin();
    try scene.add("Camera", "\"Transform\":{{\"position\":[2.6,1.8,11],\"rotation\":[0.045,0.12,0,0.99175]}},\"Camera\":{{\"fov\":68,\"near\":0.1,\"far\":200}},\"PostProcess\":{{\"bloom\":0.15,\"fxaa\":true}}", .{});
    try scene.add("Sky", "\"Environment\":{{\"sky\":\"gradient\",\"ambient_intensity\":0.07,\"reflection_intensity\":0.1,\"air\":true,\"air_density\":0.035,\"air_height\":20,\"air_distance\":45,\"air_light\":3,\"air_anisotropy\":0.35,\"air_noise\":0.25,\"air_noise_size\":3,\"air_wind\":[0.05,0.02,0]}}", .{});
    // From the right, high and a little from behind the altar.
    try scene.add("Sun", "\"Transform\":{{\"position\":[20,20,0],\"rotation\":[-0.2391,0.5525,0.1692,0.7803]}},\"Light\":{{\"kind\":\"directional\",\"color\":[1,0.84,0.62,1],\"intensity\":14,\"shadow_cascades\":2,\"shadow_distance\":45}}", .{});
    const stone = "#8c8478";
    try scene.block("Floor", "cube", "#5d564d", .{ 0, -0.25, 0 }, .{ 14, 0.5, 34 });
    try scene.block("Roof", "cube", stone, .{ 0, 10.25, 0 }, .{ 14, 0.5, 34 });
    try scene.block("End", "cube", stone, .{ 0, 5, -16.75 }, .{ 14, 10, 0.5 });
    try scene.block("Front", "cube", stone, .{ 0, 5, 16.75 }, .{ 14, 10, 0.5 });
    try scene.block("Wall", "cube", stone, .{ -6.75, 5, 0 }, .{ 0.5, 10, 34 });
    // The sunny side: piers with tall windows between them.
    try scene.block("Sill", "cube", stone, .{ 6.75, 1.5, 0 }, .{ 0.5, 3, 34 });
    try scene.block("Lintel", "cube", stone, .{ 6.75, 9, 0 }, .{ 0.5, 2, 34 });
    for (0..9) |index| {
        const z = -15.5 + @as(f32, @floatFromInt(index)) * 3.9;
        try scene.block("Pier", "cube", stone, .{ 6.75, 5.5, z }, .{ 0.5, 5, 2.5 });
        try scene.block("Mullion", "cube", "#2a2622", .{ 6.75, 5.5, z + 1.95 }, .{ 0.1, 5, 0.12 });
    }
    for (0..6) |index| {
        const z = -13 + @as(f32, @floatFromInt(index)) * 4.6;
        for ([_]f32{ -3.9, 3.9 }) |x| {
            try scene.block("Column", "cylinder", "#a39a8b", .{ x, 5, z }, .{ 0.8, 10, 0.8 });
            try scene.block("Foot", "cube", "#8f8678", .{ x, 0.25, z }, .{ 1.2, 0.5, 1.2 });
        }
        for ([_]f32{ -1.8, 1.8 }) |x| if (index > 1) try scene.block("Bench", "cube", "#4a3322", .{ x, 0.45, z }, .{ 2.4, 0.9, 0.5 });
    }
    try scene.block("Altar", "cube", "#c9c0ae", .{ 0, 0.6, -13.5 }, .{ 3, 1.2, 1.2 });
    try scene.end();
}

fn writeCave(out: *Writer) Writer.Error!void {
    var scene = Scene{ .out = out };
    try scene.begin();
    try scene.add("Camera", "\"Transform\":{{\"position\":[0.3,1.7,3]}},\"Camera\":{{\"fov\":70,\"near\":0.1,\"far\":120}},\"PostProcess\":{{\"bloom\":0.2,\"fxaa\":true}}", .{});
    try scene.add("Sky", "\"Environment\":{{\"sky\":\"color\",\"sky_color\":[0.004,0.005,0.008,1],\"air\":true,\"air_density\":0.07,\"air_light\":2.5,\"air_height\":2,\"air_height_falloff\":0.1,\"air_distance\":40,\"air_anisotropy\":0.2,\"air_noise\":0.5,\"air_noise_size\":3,\"air_wind\":[0.1,0.05,0.2]}}", .{});
    try scene.add("Dark sun", "\"Transform\":{{\"position\":[0,9,0]}},\"Light\":{{\"kind\":\"directional\",\"intensity\":0}}", .{});
    try scene.add("Torch", "\"Transform\":{{\"position\":[0,1.9,-9]}},\"MeshRenderer\":{{\"mesh\":\"sphere\",\"material\":\"white\",\"cast_shadows\":false}},\"Material\":{{\"emissive\":[1,0.45,0.12,1],\"emissive_strength\":6}},\"Light\":{{\"kind\":\"point\",\"color\":[1,0.55,0.22,1],\"intensity\":26,\"range\":14}},\"Script\":{{\"path\":\"" ++ torch_path ++ "\"}}", .{});
    for (0..220) |index| {
        // Boulders around a tunnel: which way out, as an unnormalised turn.
        const key: u32 = @intCast(index * 5);
        const across = chance(key) * 2 - 1;
        const up = chance(key +% 1) * 2 - 1;
        const long = @max(@sqrt(across * across + up * up), 0.05);
        const size = 1.6 + 1.8 * chance(key +% 2);
        const reach = 3.2 + size * 0.45;
        try scene.block("Rock", "sphere", if (index % 3 == 0) "#4c463f" else "#5a5148", .{ across / long * reach, 1.8 + up / long * reach * 0.8, 6 - 34 * chance(key +% 3) }, .{ size * 1.3, size, size * 1.2 });
    }
    try scene.block("Ground", "cube", "#40392f", .{ 0, -0.5, -10 }, .{ 12, 1, 44 });
    try scene.block("Shell", "cube", "#000000", .{ 0, 9, -10 }, .{ 24, 1, 50 });
    for ([_]f32{ -5, 5 }) |x| try scene.block("Side", "cube", "#3a352f", .{ x * 1.3, 3, -10 }, .{ 1, 12, 50 });
    try scene.block("Back", "cube", "#2a2622", .{ 0, 3, -32 }, .{ 14, 12, 1 });
    try scene.end();
}

fn textOf(allocator: Allocator, comptime write: fn (*Writer) Writer.Error!void) error{OutOfMemory}![]u8 {
    var out: Writer.Allocating = .init(allocator);
    defer out.deinit();
    write(&out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// The scene file at `path`, one of the four. Caller frees.
pub fn sceneJson(allocator: Allocator, path: []const u8) error{OutOfMemory}!?[]u8 {
    if (std.mem.eql(u8, path, street_path)) return try textOf(allocator, writeStreet);
    if (std.mem.eql(u8, path, valley_path)) return try textOf(allocator, writeValley);
    if (std.mem.eql(u8, path, church_path)) return try textOf(allocator, writeChurch);
    if (std.mem.eql(u8, path, cave_path)) return try textOf(allocator, writeCave);
    return null;
}

/// Write all four, the valley's height map and the torch's script into the
/// project at `root` (which must exist: `zigame new` it first). Answers how
/// many bytes they are.
pub fn writeProject(io: std.Io, allocator: Allocator, root: []const u8) !u64 {
    var directory = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer directory.close(io);
    var total: u64 = 0;
    for ([_][]const u8{ street_path, valley_path, church_path, cave_path }) |path| {
        const text = (try sceneJson(allocator, path)).?;
        defer allocator.free(text);
        try put(io, directory, path, text);
        total += text.len;
    }
    try put(io, directory, torch_path, torch_source);
    const map = try allocator.alloc(u8, map_side * map_side * 2);
    defer allocator.free(map);
    for (0..map_side) |row| for (0..map_side) |column| {
        const x = @as(f32, @floatFromInt(column)) / (map_side - 1);
        const z = @as(f32, @floatFromInt(row)) / (map_side - 1);
        const value: u16 = @intFromFloat(ground(x, z) * 65535);
        std.mem.writeInt(u16, map[(row * map_side + column) * 2 ..][0..2], value, .little);
    };
    try put(io, directory, map_path, map);
    return total + torch_source.len + map.len;
}

fn put(io: std.Io, directory: std.Io.Dir, path: []const u8, bytes: []const u8) !void {
    try directory.createDirPath(io, std.fs.path.dirname(path).?);
    try directory.writeFile(io, .{ .sub_path = path, .data = bytes });
}

test {
    _ = @import("air_scenes_tests.zig");
}
