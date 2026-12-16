//! **The scale scene** (docs/TESTING.md → "Targets"): a generated project for
//! measuring what the engine does at the size Phase 18's targets name — ten
//! thousand static entities and five hundred scripted ones, and a project that
//! weighs 50 MB on disk.
//!
//! Written, not built in memory, so every door measures the same thing a
//! person's project would be: `zigame bench <dir> --scene scenes/scale.json`
//! (the frame, the load, the render at 1080p), `zigame run`, the editor. The
//! door is `zig build fixtures -- --scale <project>` (`assets/fixtures_main.zig`),
//! and CI's bench step builds one and gates its counts.
//!
//! Deterministic: the same `Spec` writes the same bytes on every machine, so a
//! count measured on one (allocations per frame, draw calls) is the count on
//! all of them.
//!
//! - **Static**: a square grid of 1 m cubes on the ground, 1.5 m apart, each a
//!   `Transform` + `MeshRenderer` and nothing else. With `asset_bytes` they wear
//!   the generated textures in turn; without, the built-in colours.
//! - **Scripted**: a grid of spheres above them, each running
//!   `scripts/scale_bob.lua` — read its `Transform`, bob, write it back: the
//!   commonest shape of game code, and a table or two per call.
//! - **Weight**: `asset_bytes` of 1024×1024 noise PNGs under `assets/scale/`
//!   (noise does not compress, so the files weigh what their pixels do).
const std = @import("std");
const png = @import("../image/png.zig");

const Allocator = std.mem.Allocator;

/// What to generate.
pub const Spec = struct {
    /// Cubes on the ground: `Transform` + `MeshRenderer`.
    static: u32 = 10_000,
    /// Spheres running `script_path`.
    scripted: u32 = 500,
    /// Bytes of textures to write under `asset_dir`: textures of
    /// `texture_size`² are written until the files on disk reach it (so it is
    /// what the project weighs, whatever the encoder squeezed); 0 for none.
    asset_bytes: u64 = 0,
};

/// Where the scene goes, project-relative.
pub const scene_path = "scenes/scale.json";
/// The script every scripted entity runs.
pub const script_path = "scripts/scale_bob.lua";
/// Where the textures go.
pub const asset_dir = "assets/scale";
/// Each texture is this many pixels square.
pub const texture_size: u32 = 1024;
/// Entities that are neither static nor scripted: the camera and the sun.
pub const fixed_entities: u32 = 2;
/// Metres between two cubes of the grid.
pub const spacing: f32 = 1.5;

/// The script: bob on a sine, one read and one write of `Transform` a frame.
pub const script_source =
    \\-- scripts/scale_bob.lua -- written by the scale fixture (src/harness/scale_scene.zig).
    \\-- One read and one write of Transform per frame: the commonest shape of game code.
    \\function on_start(self)
    \\  local s = self.state
    \\  s.base = self:get("Transform").position.y
    \\  s.t = self.id * 0.1
    \\end
    \\
    \\function on_update(self, dt)
    \\  local s = self.state
    \\  s.t = s.t + dt
    \\  local p = self:get("Transform").position
    \\  self:set("Transform", { position = { x = p.x, y = s.base + math.sin(s.t * 2) * 0.5, z = p.z } })
    \\end
    \\
;

/// Every entity the scene holds.
pub fn entityCount(spec: Spec) u32 {
    return fixed_entities + spec.static + spec.scripted;
}

/// The project-relative path of texture `index`. Caller frees.
pub fn texturePath(allocator: Allocator, index: u32) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(allocator, asset_dir ++ "/tex_{d:0>2}.png", .{index});
}

/// Side of the square grid `count` items fill.
fn gridSide(count: u32) u32 {
    if (count == 0) return 0;
    const side: u32 = @intFromFloat(@ceil(@sqrt(@as(f64, @floatFromInt(count)))));
    return @max(side, 1);
}

const colours = [_][]const u8{ "blue", "orange", "green", "yellow", "red", "white" };

/// The scene file's text, the static cubes wearing `textures` textures in
/// turn (0: the built-in colours). Caller frees.
pub fn sceneJson(allocator: Allocator, spec: Spec, textures: u32) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    writeScene(&out.writer, spec, textures) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeScene(writer: *std.Io.Writer, spec: Spec, textures: u32) std.Io.Writer.Error!void {
    const side = gridSide(spec.static);
    const half: f32 = @as(f32, @floatFromInt(side)) * spacing / 2;
    // Far enough back and up to take the whole grid in at 50°.
    const back = half * 1.6 + 10;
    try writer.writeAll("{\"zigame_scene\":1,\"entities\":[\n");
    try writer.print(
        \\{{"id":0,"name":"Camera","parent":null,"components":{{"Transform":{{"position":[0,{d:.1},{d:.1}],"rotation":[-0.25881905,0,0,0.9659258],"scale":[1,1,1]}},"Camera":{{"mode":"perspective","fov":50,"near":0.1,"far":2000,"active":true}}}}}},
        \\{{"id":1,"name":"Sun","parent":null,"components":{{"Transform":{{"position":[0,10,0],"rotation":[-0.38268343,0,0,0.9238795],"scale":[1,1,1]}},"Light":{{"kind":"directional","color":[1,0.96,0.9,1],"intensity":2,"cast_shadows":true}}}}}}
    , .{ back * 0.55, back });
    var id: u32 = fixed_entities;
    for (0..spec.static) |index| {
        const column: u32 = @intCast(index % side);
        const row: u32 = @intCast(index / side);
        const x = @as(f32, @floatFromInt(column)) * spacing - half;
        const z = @as(f32, @floatFromInt(row)) * spacing - half;
        try writer.print(",\n{{\"id\":{d},\"name\":\"Static {d}\",\"parent\":null,\"components\":{{\"Transform\":{{\"position\":[{d:.2},0.5,{d:.2}]}},\"MeshRenderer\":{{\"mesh\":\"cube\",\"material\":\"", .{ id, index, x, z });
        if (textures > 0) {
            try writer.print(asset_dir ++ "/tex_{d:0>2}.png", .{@as(u32, @intCast(index % textures))});
        } else {
            try writer.writeAll(colours[index % colours.len]);
        }
        try writer.writeAll("\"}}}");
        id += 1;
    }
    const scripted_side = gridSide(spec.scripted);
    const scripted_half: f32 = @as(f32, @floatFromInt(scripted_side)) * spacing * 2 / 2;
    for (0..spec.scripted) |index| {
        const column: u32 = @intCast(index % scripted_side);
        const row: u32 = @intCast(index / scripted_side);
        const x = @as(f32, @floatFromInt(column)) * spacing * 2 - scripted_half;
        const z = @as(f32, @floatFromInt(row)) * spacing * 2 - scripted_half;
        try writer.print(",\n{{\"id\":{d},\"name\":\"Scripted {d}\",\"parent\":null,\"components\":{{\"Transform\":{{\"position\":[{d:.2},4,{d:.2}],\"scale\":[0.8,0.8,0.8]}},\"MeshRenderer\":{{\"mesh\":\"sphere\",\"material\":\"gold\"}},\"Script\":{{\"path\":\"" ++ script_path ++ "\",\"enabled\":true}}}}}}", .{ id, index, x, z });
        id += 1;
    }
    try writer.writeAll("\n]}\n");
}

/// Texture `index`: 1024² of noise, opaque. Caller frees.
pub fn texturePng(allocator: Allocator, index: u32) error{ OutOfMemory, EncodeFailed }![]u8 {
    const pixels = try allocator.alloc(u8, @as(usize, texture_size) * texture_size * 4);
    defer allocator.free(pixels);
    // xorshift32, seeded per texture: deterministic and incompressible.
    var state: u32 = 0x9e3779b9 ^ (index *% 0x85ebca6b) | 1;
    var cursor: usize = 0;
    while (cursor < pixels.len) : (cursor += 4) {
        state ^= state << 13;
        state ^= state >> 17;
        state ^= state << 5;
        pixels[cursor] = @truncate(state);
        pixels[cursor + 1] = @truncate(state >> 8);
        pixels[cursor + 2] = @truncate(state >> 16);
        pixels[cursor + 3] = 255;
    }
    // The cheapest deflate: noise does not compress anyway, and a fixture
    // that takes minutes to write is one nobody regenerates.
    return png.encodeRgbaOptions(allocator, texture_size, texture_size, pixels, .{ .filter = .none, .compression = .fastest }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.EncodeFailed,
    };
}

/// What `writeProject` wrote.
pub const Written = struct {
    entities: u32,
    textures: u32,
    /// Bytes written: the scene, the script and every texture.
    bytes: u64,
};

/// Write the textures, the scene that wears them and its script into the
/// project at `root` (which must exist: `zigame new` it first). Overwrites a
/// previous run's.
pub fn writeProject(io: std.Io, allocator: Allocator, root: []const u8, spec: Spec) !Written {
    const cwd = std.Io.Dir.cwd();
    var written: Written = .{ .entities = entityCount(spec), .textures = 0, .bytes = 0 };

    var texture_bytes: u64 = 0;
    while (texture_bytes < spec.asset_bytes) : (written.textures += 1) {
        const bytes = try texturePng(allocator, written.textures);
        defer allocator.free(bytes);
        const relative = try texturePath(allocator, written.textures);
        defer allocator.free(relative);
        try writeInside(io, allocator, cwd, root, relative, bytes);
        texture_bytes += bytes.len;
    }
    written.bytes += texture_bytes;

    const scene = try sceneJson(allocator, spec, written.textures);
    defer allocator.free(scene);
    try writeInside(io, allocator, cwd, root, scene_path, scene);
    written.bytes += scene.len;

    try writeInside(io, allocator, cwd, root, script_path, script_source);
    written.bytes += script_source.len;
    return written;
}

fn writeInside(io: std.Io, allocator: Allocator, cwd: std.Io.Dir, root: []const u8, relative: []const u8, bytes: []const u8) !void {
    const absolute = try std.fs.path.join(allocator, &.{ root, relative });
    defer allocator.free(absolute);
    if (std.fs.path.dirname(absolute)) |dir| try cwd.createDirPath(io, dir);
    try cwd.writeFile(io, .{ .sub_path = absolute, .data = bytes });
}

test {
    _ = @import("scale_scene_tests.zig");
}
