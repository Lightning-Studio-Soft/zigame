//! The engine's shaders as lines of the public surface, and which changes of
//! them break a project's own shader.
const std = @import("std");
const compare = @import("compare.zig");
const releases = @import("releases.zig");
const shader_names = @import("shader_names.zig");
const shader_check = @import("../project/shader_check.zig");

const testing = std.testing;

/// Two modules that differ in their vertex stage, as the engine's do.
const plain =
    \\struct VertexIn { @location(0) position: vec3<f32> };
    \\@vertex fn vs_custom(in: VertexIn) -> @builtin(position) vec4<f32> { return vec4<f32>(in.position, 1.0); }
    \\
++ both;
const skinned =
    \\struct VertexIn { @location(0) position: vec3<f32>, @location(1) joints: vec4<u32> };
    \\@group(2) @binding(0) var<storage, read> joint_matrices: array<mat4x4<f32>>;
    \\fn skin_matrix(joints: vec4<u32>) -> mat4x4<f32> { return joint_matrices[joints.x]; }
    \\@vertex fn vs_main(in: VertexIn) -> @builtin(position) vec4<f32> { return skin_matrix(in.joints) * vec4<f32>(in.position, 1.0); }
    \\
++ both;
const both =
    \\const PI: f32 = 3.14159;
    \\const steps = 4;
    \\override LIT: bool = true;
    \\alias Color = vec3f;
    \\struct GpuLight { direction: vec4<f32>, @size(16) color: vec3f };
    \\struct Surface { uv: vec2<f32>, maps: array<vec4<u32>, 2> }
    \\@group(0) @binding(1) var<storage, read> lights: array<GpuLight>;
    \\fn radiance(light: GpuLight, @interpolate(flat) at: vec3<f32>,) -> vec3f { return light.color / dot(at, at); }
    \\fn drop(s: Surface) { if (s.uv.x > 1.0) { discard; } }
    \\fn active() -> bool { return LIT; }
    \\@fragment fn fs_custom() -> @location(0) vec4<f32> { return vec4<f32>(1.0); }
    \\
;

/// The lines of a module, `from` replaced by `to` in both its forms.
fn lines(arena: std.mem.Allocator, from: []const u8, to: []const u8) ![]const u8 {
    var modules = [_][]const u8{ plain, skinned };
    if (from.len != 0) {
        for (&modules) |*module| module.* = try std.mem.replaceOwned(u8, arena, module.*, from, to);
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    try shader_names.writeOf(arena, &out.writer, &modules);
    return out.written();
}

test "shader names: a line for all that a project's shader can name, and none for the vertex stage or an entry point" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(
        "shader PI\tkind=const\ttype=f32\n" ++
            "shader steps\tkind=const\n" ++
            "shader LIT\tkind=override\ttype=bool\n" ++
            "shader Color\tkind=alias\ttype=vec3<f32>\n" ++
            "shader GpuLight\tkind=struct\tfields=(direction, color)\n" ++
            "shader GpuLight.direction\ttype=vec4<f32>\trequired=true\n" ++
            "shader GpuLight.color\ttype=vec3<f32>\trequired=true\n" ++
            "shader Surface\tkind=struct\n" ++
            "shader Surface.uv\ttype=vec2<f32>\n" ++
            "shader Surface.maps\ttype=array<vec4<u32>,2>\n" ++
            "shader lights\tkind=var\ttype=array<GpuLight>\n" ++
            "shader radiance\tkind=fn\tparameters=(GpuLight, vec3<f32>)\tresult=vec3<f32>\n" ++
            "shader drop\tkind=fn\tparameters=(Surface)\tresult=nothing\n" ++
            "shader active\tkind=fn\tparameters=()\tresult=bool\n",
        try lines(arena_state.allocator(), "", ""),
    );
}

/// What a change of the module breaks, one `name what` a line.
fn expectBreaks(expected: []const u8, from: []const u8, to: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = try lines(arena, "", "");
    const after = try lines(arena, from, to);
    if (!std.mem.eql(u8, from, to)) try testing.expect(std.mem.indexOf(u8, plain, from) != null);
    var out: std.ArrayList(u8) = .empty;
    for (try compare.compare(arena, before, after)) |change| {
        if (change.kind == .breaks) try out.appendSlice(arena, try std.fmt.allocPrint(arena, "{s} {s}\n", .{ change.name, change.what }));
    }
    try testing.expectEqualStrings(expected, out.items);
}

test "shader names: a function that is gone, takes one thing more or gives another breaks a shader that calls it" {
    try expectBreaks("shader active is gone\n", "fn active(", "fn is_active(");
    try expectBreaks("shader active its parameters went from () to (u32)\n", "fn active()", "fn active(light: u32)");
    try expectBreaks("shader radiance its parameters went from (GpuLight, vec3<f32>) to (GpuLight, vec3<f32>, f32)\n", "at: vec3<f32>,", "at: vec3<f32>, range: f32");
    try expectBreaks("shader active its result went from bool to f32\n", "-> bool {", "-> f32 {");
    try expectBreaks("shader drop its result went from nothing to f32\n", "fn drop(s: Surface)", "fn drop(s: Surface) -> f32");
    try expectBreaks("shader PI its kind went from const to override\n", "const PI", "override PI");
    try expectBreaks("shader lights its type went from array<GpuLight> to array<GpuLight,8>\n", "array<GpuLight>", "array<GpuLight, 8>");
}

test "shader names: what is new, and what no shader can see, breaks nothing" {
    try expectBreaks("", "const PI", "fn probe_light(at: vec3f) -> vec3f { return at; }\nstruct Probe { at: vec3f, sun: f32 }\nconst PI");
    // Another name of a parameter, another number, and a type by its short name.
    try expectBreaks("", "light: GpuLight", "lamp: GpuLight");
    try expectBreaks("", "3.14159", "3.1415926535");
    try expectBreaks("", "vec4<f32>", "vec4f");
    try expectBreaks("", "@vertex fn vs_custom", "@vertex fn vs_other");
    try expectBreaks("", "@fragment fn fs_custom", "@fragment fn fs_other");
    try expectBreaks("", "position: vec3<f32>", "position: vec2<f32>");
}

test "shader names: a field more breaks a structure that a shader makes itself, and no other" {
    try expectBreaks("", "uv: vec2<f32>,", "uv: vec2<f32>, fog: f32,");
    try expectBreaks("shader GpuLight its fields went from (direction, color) to (direction, color, range)\n" ++
        "shader GpuLight.range is new and must be given, so a call that worked is refused\n", "color: vec3f", "color: vec3f, range: f32");
    // Two that change places: `GpuLight(a, b)` gives each the other's numbers.
    try expectBreaks("shader GpuLight its fields went from (direction, color) to (color, direction)\n", "direction: vec4<f32>, @size(16) color: vec3f", "@size(16) color: vec3f, direction: vec4<f32>");
    try expectBreaks("", "uv: vec2<f32>, maps: array<vec4<u32>, 2>", "maps: array<vec4<u32>, 2>, uv: vec2<f32>");
    // One gone or of another type breaks either.
    try expectBreaks("shader Surface.uv is gone\n", "uv: vec2<f32>,", "");
    try expectBreaks("shader Surface.uv its type went from vec2<f32> to vec4<f32>\n", "uv: vec2<f32>", "uv: vec4<f32>");
}

test "shader names: what a screen shader is given, and nothing of how the engine makes it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    try shader_names.write(arena, &out.writer);
    for ([_][]const u8{
        "shader Screen\tkind=struct\n",
        "shader Screen.world_position\ttype=vec3<f32>\n",
        "shader Screen.values\ttype=array<f32,16>\n",
        "shader screen_color\tkind=fn\tparameters=(vec2<f32>)\tresult=vec3<f32>\n",
        "shader screen_distance\tkind=fn\tparameters=(vec2<f32>)\tresult=f32\n",
        "shader screen_normal\tkind=fn\tparameters=(vec2<f32>)\tresult=vec3<f32>\n",
        "shader shader_texture1\tkind=var\ttype=texture_2d<f32>\n",
        "shader shader_texture2\tkind=var\ttype=texture_2d<f32>\n",
        "shader shader_sampler\tkind=var\ttype=sampler\n",
    }) |line| {
        errdefer std.debug.print("missing: {s}", .{line});
        try testing.expectEqual(1, std.mem.count(u8, out.written(), line));
    }
    try testing.expect(std.mem.indexOf(u8, out.written(), "screen_data") == null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "fs_screen") == null);
}

test "shader names: the optional Mirror constructor keeps its field order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    try shader_names.write(arena, &out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "shader Mirror\tkind=struct\tfields=(normal, roughness, weight, replaced)\n") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "shader Mirror.weight\ttype=vec3<f32>\trequired=true\n") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "shader fs_custom_mirror") == null);
}

test "shader names: every name 1.0.0 had, and only that, is one a file may not take" {
    var each = std.mem.tokenizeScalar(u8, releases.first_shader_names, '\n');
    var names: usize = 0;
    while (each.next()) |line| {
        try testing.expect(std.mem.startsWith(u8, line, "shader "));
        const name = line["shader ".len..std.mem.indexOfScalar(u8, line, '\t').?];
        if (std.mem.indexOfScalar(u8, name, '.') != null) continue;
        names += 1;
        try testing.expect(shader_check.isEngines(name));
    }
    try testing.expectEqual(@as(usize, 138), names);
    for ([_][]const u8{ "air_density", "skin_matrix", "VertexIn", "vs_main", "fs_custom", "uv", "shader", "", "surface" }) |name| {
        try testing.expect(!shader_check.isEngines(name));
    }
}
