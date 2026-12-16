//! **The dense scene** (docs/TESTING.md → "Targets"): a town in a forest, for
//! measuring what a full picture costs — a few thousand placed models, thirty-six
//! of them distinct, each with its own pictures. What mesh order, detail
//! levels, compressed textures and occlusion are measured on.
//!
//! Written into a project, like the scale scene beside it, so every door
//! measures what a person's project would be. The door is `zig build fixtures
//! -- --dense <project>`; the two scenes are the same place seen from a street
//! (`scenes/dense.json`: houses hide most of it) and from a hill
//! (`scenes/dense_high.json`: nearly all of it is in view).
//!
//! Deterministic: the same bytes every time.
const std = @import("std");
const dense_models = @import("dense_models.zig");

const Allocator = std.mem.Allocator;

pub const scene_path = "scenes/dense.json";
pub const high_scene_path = "scenes/dense_high.json";
pub const asset_dir = "assets/dense";

pub const View = enum { street, high };

/// Half the side of the square everything stands in, metres.
const reach: f32 = 210;
/// Half the side of the town in its middle.
const town: f32 = 92;
/// Metres between two streets.
const block: f32 = 23;

const Family = dense_models.Family;

/// One placed model.
const Placed = struct {
    model: usize,
    x: f32,
    z: f32,
    yaw: f32,
    scale: f32,
};

/// How many entities the scene holds: the models, the ground, the camera and the sun.
pub fn entityCount(allocator: Allocator) error{OutOfMemory}!usize {
    const placed = try placements(allocator);
    defer allocator.free(placed);
    return placed.len + 3;
}

/// A model of `family`, picked by `random`.
fn pick(random: std.Random, family: Family) usize {
    var first: usize = 0;
    while (dense_models.models[first].family != family) first += 1;
    var count: usize = 0;
    while (first + count < dense_models.models.len and dense_models.models[first + count].family == family) count += 1;
    return first + random.uintLessThan(usize, count);
}

/// Everything that stands in the scene, in the order the file lists it. Caller frees.
fn placements(allocator: Allocator) error{OutOfMemory}![]Placed {
    var list: std.ArrayList(Placed) = .empty;
    defer list.deinit(allocator);
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    const turn: f32 = std.math.tau;

    // The town: a house per block, furniture along the streets between them.
    const blocks: i32 = @intFromFloat(town / block);
    var row: i32 = -blocks;
    while (row <= blocks) : (row += 1) {
        var column: i32 = -blocks;
        while (column <= blocks) : (column += 1) {
            const x = @as(f32, @floatFromInt(column)) * block;
            const z = @as(f32, @floatFromInt(row)) * block;
            if (row == 0 and column == 0) {
                // The square: a well among columns and statues.
                try list.append(allocator, .{ .model = pick(random, .well), .x = x, .z = z, .yaw = 0, .scale = 1.4 });
                for (0..10) |index| {
                    const angle = @as(f32, @floatFromInt(index)) / 10 * turn;
                    try list.append(allocator, .{ .model = pick(random, if (index % 2 == 0) .column else .statue), .x = x + @cos(angle) * 6, .z = z + @sin(angle) * 6, .yaw = -angle, .scale = 1 });
                }
                continue;
            }
            const quarter = @as(f32, @floatFromInt(random.uintLessThan(u32, 4))) * turn / 4;
            try list.append(allocator, .{ .model = pick(random, .house), .x = x, .z = z, .yaw = quarter, .scale = 1 + random.float(f32) * 0.15 });
            for (0..12) |index| {
                const family: Family = switch (index % 6) {
                    0 => .lamp,
                    1, 2 => .fence,
                    3 => .barrel,
                    4 => .crate,
                    else => if (random.boolean()) .haystack else .broadleaf,
                };
                const along = (random.float(f32) - 0.5) * block * 0.9;
                const side: f32 = if (random.boolean()) 1 else -1;
                const across = side * (block * 0.5 - 2.6 - random.float(f32));
                const crossed = random.boolean();
                try list.append(allocator, .{
                    .model = pick(random, family),
                    .x = x + (if (crossed) along else across),
                    .z = z + (if (crossed) across else along),
                    .yaw = if (family == .fence) (if (crossed) 0 else turn / 4) else random.float(f32) * turn,
                    .scale = 0.9 + random.float(f32) * 0.3,
                });
            }
        }
    }
    // The forest around it, thinner toward the town.
    var tries: u32 = 0;
    while (tries < 4600) : (tries += 1) {
        const x = (random.float(f32) * 2 - 1) * reach;
        const z = (random.float(f32) * 2 - 1) * reach;
        const roll = random.float(f32);
        const family: Family = if (roll < 0.42) .broadleaf else if (roll < 0.78) .conifer else .rock;
        const placed = Placed{ .model = pick(random, family), .x = x, .z = z, .yaw = random.float(f32) * turn, .scale = 0.8 + random.float(f32) * 0.7 };
        if (@max(@abs(x), @abs(z)) < town + block * 0.7) continue;
        try list.append(allocator, placed);
    }
    return list.toOwnedSlice(allocator);
}

/// A scene file's text. Caller frees.
pub fn sceneJson(allocator: Allocator, view: View) error{OutOfMemory}![]u8 {
    const placed = try placements(allocator);
    defer allocator.free(placed);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    writeScene(&out.writer, placed, view) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// The surface whose maps a family wears on top of its own pictures, or null.
fn surfaceOf(family: Family) ?dense_models.Surface {
    return switch (family) {
        .rock, .column, .statue, .well => .stone,
        .crate, .fence => .wood,
        .lamp => .metal,
        .haystack => .plaster,
        else => null,
    };
}

fn writeScene(writer: *std.Io.Writer, placed: []const Placed, view: View) std.Io.Writer.Error!void {
    try writer.writeAll("{\"zigame_scene\":1,\"entities\":[\n");
    const eye: [3]f32 = if (view == .street) .{ block * 0.5, 1.7, town + 4 } else .{ 30, 46, reach - 20 };
    const pitch: f32 = if (view == .street) 0 else -0.28;
    try writer.print(
        \\{{"id":0,"name":"Camera","parent":null,"components":{{"Transform":{{"position":[{d:.2},{d:.2},{d:.2}],"rotation":[{d:.6},0,0,{d:.6}]}},"Camera":{{"mode":"perspective","fov":60,"near":0.1,"far":900,"active":true}},"Environment":{{"sky":"gradient","ambient_intensity":0.9}}}}}},
        \\{{"id":1,"name":"Sun","parent":null,"components":{{"Transform":{{"position":[0,40,0],"rotation":[-0.4,0.25,0.11,0.875]}},"Light":{{"kind":"directional","color":[1,0.95,0.86,1],"intensity":2.0,"cast_shadows":true}}}}}},
        \\{{"id":2,"name":"Ground","parent":null,"components":{{"Transform":{{"position":[0,0,0],"scale":[{d:.0},1,{d:.0}]}},"MeshRenderer":{{"mesh":"plane","material":"
    ++ asset_dir ++
        \\/maps/grass.png"}},"Material":{{"roughness":0.95,"uv_scale":[70,70],"normal_texture":"
    ++ asset_dir ++
        \\/maps/grass_n.png"}}}}}}
    , .{ eye[0], eye[1], eye[2], @sin(pitch * 0.5), @cos(pitch * 0.5), reach * 2.2, reach * 2.2 });
    for (placed, 3..) |item, id| {
        const entry = dense_models.models[item.model];
        try writer.print(",\n{{\"id\":{d},\"name\":\"{s} {d}\",\"parent\":null,\"components\":{{\"Transform\":{{\"position\":[{d:.3},0,{d:.3}],\"rotation\":[0,{d:.6},0,{d:.6}],\"scale\":[{d:.3},{d:.3},{d:.3}]}},\"MeshRenderer\":{{\"mesh\":\"" ++ asset_dir ++ "/{s}_{d}.glb\",\"material\":\"\"}}", .{
            id,                     @tagName(entry.family), id,         item.x,     item.z,
            @sin(item.yaw * 0.5),   @cos(item.yaw * 0.5),   item.scale, item.scale, item.scale,
            @tagName(entry.family), entry.index,
        });
        if (surfaceOf(entry.family)) |surface| {
            try writer.print(",\"Material\":{{\"keep_base\":true,\"normal_texture\":\"" ++ asset_dir ++ "/maps/{s}_n.png\",\"metallic_roughness_texture\":\"" ++ asset_dir ++ "/maps/{s}_mr.png\"}}", .{ @tagName(surface), @tagName(surface) });
        }
        try writer.writeAll("}}");
    }
    try writer.writeAll("\n]}\n");
}

/// What `writeProject` wrote.
pub const Written = struct {
    entities: usize,
    models: usize,
    bytes: u64,
};

/// Write the models, their maps and both scenes into the project at `root`
/// (which must exist: `zigame new` it first). Overwrites a previous run's.
pub fn writeProject(io: std.Io, allocator: Allocator, root: []const u8) !Written {
    var written: Written = .{ .entities = try entityCount(allocator), .models = dense_models.models.len, .bytes = 0 };
    for (dense_models.models) |entry| {
        const bytes = try dense_models.glb(allocator, entry, dense_models.texture_size);
        defer allocator.free(bytes);
        const relative = try std.fmt.allocPrint(allocator, asset_dir ++ "/{s}_{d}.glb", .{ @tagName(entry.family), entry.index });
        defer allocator.free(relative);
        try writeInside(io, allocator, root, relative, bytes);
        written.bytes += bytes.len;
    }
    inline for (.{ .stone, .wood, .metal, .plaster, .grass }) |surface| {
        inline for (.{ .{ .color, "" }, .{ .normal, "_n" }, .{ .metallic_roughness, "_mr" } }) |map| {
            if (map[0] == .color and surface != .grass) continue;
            const bytes = try dense_models.picture(allocator, surface, map[0], 11, dense_models.texture_size);
            defer allocator.free(bytes);
            try writeInside(io, allocator, root, asset_dir ++ "/maps/" ++ @tagName(surface) ++ map[1] ++ ".png", bytes);
            written.bytes += bytes.len;
        }
    }
    inline for (.{ .{ View.street, scene_path }, .{ View.high, high_scene_path } }) |scene| {
        const json = try sceneJson(allocator, scene[0]);
        defer allocator.free(json);
        try writeInside(io, allocator, root, scene[1], json);
        written.bytes += json.len;
    }
    return written;
}

fn writeInside(io: std.Io, allocator: Allocator, root: []const u8, relative: []const u8, bytes: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const absolute = try std.fs.path.join(allocator, &.{ root, relative });
    defer allocator.free(absolute);
    if (std.fs.path.dirname(absolute)) |dir| try cwd.createDirPath(io, dir);
    try cwd.writeFile(io, .{ .sub_path = absolute, .data = bytes });
}

test {
    _ = @import("dense_scene_tests.zig");
}
