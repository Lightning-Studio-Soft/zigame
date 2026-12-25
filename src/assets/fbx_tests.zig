//! FBX and OBJ into `.glb`, measured through the engine's own reader: what a
//! game would load, in metres.
const std = @import("std");
const gltf = @import("gltf.zig");
const png = @import("../image/png.zig");
const model_convert = @import("model_convert.zig");
const fbx = @import("fbx.zig");
const fixtures = @import("fbx_fixtures.zig");
const anim = @import("fbx_anim.zig");

const testing = std.testing;
const allocator = testing.allocator;

/// The files beside a model, held in memory; and every path that was asked
/// for, so a test can say which weren't.
const Beside = struct {
    names: []const []const u8 = &.{},
    contents: []const []const u8 = &.{},
    asked: std.ArrayList([]const u8) = .empty,
    arena: std.mem.Allocator,

    fn files(self: *Beside) model_convert.Files {
        return .{ .ctx = self, .loadFn = load };
    }

    fn load(ctx: *anyopaque, arena: std.mem.Allocator, path: []const u8) anyerror![]u8 {
        const self: *Beside = @ptrCast(@alignCast(ctx));
        try self.asked.append(self.arena, try self.arena.dupe(u8, path));
        for (self.names, self.contents) |name, bytes| {
            if (std.mem.eql(u8, name, path)) return arena.dupe(u8, bytes);
        }
        return error.FileNotFound;
    }
};

/// A conversion and the model the engine reads from it.
const Converted = struct {
    arena: std.heap.ArenaAllocator,
    result: model_convert.Result,
    model: gltf.Model,

    fn deinit(self: *Converted) void {
        self.model.deinit();
        self.arena.deinit();
    }

    fn warned(self: *const Converted, needle: []const u8) bool {
        for (self.result.warnings) |line| {
            if (std.mem.indexOf(u8, line, needle) != null) return true;
        }
        return false;
    }
};

fn convert(name: []const u8, bytes: []const u8, files: ?model_convert.Files) !Converted {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    var diag = gltf.Diag{};
    const request = model_convert.Request{ .name = name, .format = model_convert.formatOf(name).?, .bytes = bytes, .files = files };
    const result = fbx.convert(arena.allocator(), &request, &diag) catch |err| {
        std.debug.print("{s} was refused: {s}\n", .{ name, diag.message() });
        return err;
    };
    const model = gltf.parse(allocator, result.glb, null, &diag) catch |err| {
        std.debug.print("{s}: the .glb was refused: {s}\n", .{ name, diag.message() });
        return err;
    };
    return .{ .arena = arena, .result = result, .model = model };
}

/// Where a vertex is drawn: its node's place and turn on it.
fn placed(primitive: *const gltf.Primitive, vertex: anytype) [3]f32 {
    return gltf.placePoint(primitive.transform, .{ vertex.px, vertex.py, vertex.pz });
}

fn dot(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn expectSize(model: *const gltf.Model, wanted: [3]f32) !void {
    const info = @import("import.zig").modelInfo(.glb, model);
    const size = info.extent();
    for (size, wanted) |have, want| {
        testing.expectApproxEqAbs(want, have, 1e-4) catch |err| {
            std.debug.print("size {d} x {d} x {d} m, expected {d} x {d} x {d}\n", .{ size[0], size[1], size[2], wanted[0], wanted[1], wanted[2] });
            return err;
        };
    }
}

test "fbx: a box of 100 x 200 x 50 cm is 1 x 2 x 0.5 m, whatever its unit and its up" {
    const boxes = [_]fixtures.Box{
        .{},
        .{ .z_up = true },
        .{ .size = .{ 1, 2, 0.5 }, .unit = 100 },
        .{ .size = .{ 1000, 2000, 500 }, .unit = 0.1, .z_up = true },
    };
    for (boxes) |options| {
        const text = try fixtures.box(allocator, options);
        defer allocator.free(text);
        var crate = try convert("crate.fbx", text, null);
        defer crate.deinit();
        try expectSize(&crate.model, .{ 1, 2, 0.5 });
        try testing.expect(crate.result.metres);
        try testing.expectEqual(@as(usize, 12), crate.model.triangleCount());
        try testing.expectEqual(@as(usize, 1), crate.model.primitives.len);
        try testing.expectEqualStrings("Crate", crate.model.primitives[0].name);
        // Standing on the ground, not through it.
        for (crate.model.primitives[0].mesh.vertices) |vertex| try testing.expect(placed(&crate.model.primitives[0], vertex)[1] > -1e-5);
        const material = crate.model.materials[crate.model.primitives[0].material.?];
        try testing.expectEqualStrings("Wood", material.name);
        try testing.expectEqualSlices(f32, &.{ 0.5, 0.25, 0.125, 1 }, &material.base_color);
        try testing.expectEqual(@as(f32, 0), material.metallic);
        try testing.expectEqual(@as(usize, 0), crate.result.warnings.len);
    }
}

test "fbx: every face of the box faces out, with a normal that says so" {
    const text = try fixtures.box(allocator, .{ .z_up = true });
    defer allocator.free(text);
    var crate = try convert("crate.fbx", text, null);
    defer crate.deinit();
    const primitive = &crate.model.primitives[0];
    const mesh = primitive.mesh;
    var triangle: usize = 0;
    while (triangle < mesh.indices.len) : (triangle += 3) {
        const first = mesh.vertices[mesh.indices[triangle]];
        const a = placed(primitive, first);
        const b = placed(primitive, mesh.vertices[mesh.indices[triangle + 1]]);
        const d = placed(primitive, mesh.vertices[mesh.indices[triangle + 2]]);
        var u: [3]f32 = undefined;
        var v: [3]f32 = undefined;
        var middle: [3]f32 = undefined;
        for (0..3) |lane| {
            u[lane] = b[lane] - a[lane];
            v[lane] = d[lane] - a[lane];
            middle[lane] = (a[lane] + b[lane] + d[lane]) / 3;
        }
        middle[1] -= 1;
        const facing = [3]f32{ u[1] * v[2] - u[2] * v[1], u[2] * v[0] - u[0] * v[2], u[0] * v[1] - u[1] * v[0] };
        try testing.expect(dot(facing, middle) > 0);
        // The normal turns with its node.
        const tip = gltf.placePoint(primitive.transform, .{ first.px + first.nx, first.py + first.ny, first.pz + first.nz });
        try testing.expect(dot(facing, .{ tip[0] - a[0], tip[1] - a[1], tip[2] - a[2] }) > 0);
    }
}

test "fbx: a skinned pole has two bones, stands two metres and bends in a one-second clip" {
    const text = try fixtures.pole(allocator);
    defer allocator.free(text);
    var pole = try convert("pole.fbx", text, null);
    defer pole.deinit();
    const model = &pole.model;
    try testing.expectEqual(@as(usize, 20), model.triangleCount());
    try testing.expectEqual(@as(usize, 1), model.skins.len);
    try testing.expectEqual(@as(usize, 2), model.skins[0].joints.len);
    try testing.expectEqualStrings("Root", model.nodes[model.skins[0].joints[0]].name);
    try testing.expectEqualStrings("Tip", model.nodes[model.skins[0].joints[1]].name);
    try expectSize(model, .{ 0.2, 2, 0.2 });
    try testing.expectEqual(@as(usize, 1), model.animations.len);
    try testing.expectEqualStrings("Bend", model.animations[0].name);
    try testing.expectApproxEqAbs(@as(f32, 1), model.animations[0].duration, 1e-4);

    // Only the bone that turns is driven, and it ends a quarter turn about Z.
    try testing.expectEqual(@as(usize, 1), model.animations[0].channels.len);
    const channel = model.animations[0].channels[0];
    try testing.expectEqualStrings("Tip", model.nodes[channel.node].name);
    try testing.expectEqual(gltf.Path.rotation, channel.path);
    const values = model.animations[0].samplers[channel.sampler].values;
    try testing.expectApproxEqAbs(@sqrt(0.5), @abs(values[values.len - 2]), 1e-3);
    try testing.expectApproxEqAbs(@sqrt(0.5), @abs(values[values.len - 1]), 1e-3);
}

test "fbx: painted corners are kept in linear light, and the import says who reads them" {
    const text = try fixtures.box(allocator, .{ .painted = .{ 1, 0.5, 0 } });
    defer allocator.free(text);
    var crate = try convert("crate.fbx", text, null);
    defer crate.deinit();
    // sRGB 0.5 is 0.2140 in linear light: 55 of 255.
    try testing.expectEqual([4]u8{ 255, 55, 0, 255 }, crate.model.primitives[0].colors.?[0]);
    try testing.expect(crate.warned("vertex colours"));
}

test "fbx: a morph target keeps its name and its lift, in metres" {
    const text = try fixtures.box(allocator, .{ .morph = true });
    defer allocator.free(text);
    var crate = try convert("crate.fbx", text, null);
    defer crate.deinit();
    const morph = crate.model.primitives[0].morph.?;
    try testing.expectEqual(@as(?usize, 0), morph.indexOf("Grow"));
    var highest: f32 = 0;
    for (crate.model.primitives[0].mesh.vertices, 0..) |vertex, index| {
        const delta = morph.targets[0].moveOf(@intCast(index));
        try testing.expectApproxEqAbs(@as(f32, if (vertex.py > 1) 0.5 else 0), delta[1], 1e-5);
        highest = @max(highest, delta[1]);
    }
    try testing.expectApproxEqAbs(@as(f32, 0.5), highest, 1e-5);
}

test "fbx: a mesh keeps every shape its file has, and what a clip and the file wear past the 64th" {
    for ([_]usize{ 65, 130, 200 }) |count| for ([_]bool{ false, true }) |by_clip| {
        errdefer std.debug.print("\n[fbx] {d} shapes, by a clip {}\n", .{ count, by_clip });
        const text = try fixtures.box(allocator, .{ .morph = true, .lifts = count - 1, .morph_clip = by_clip, .clip_lifts = true, .wears_lift = !by_clip });
        defer allocator.free(text);
        var crate = try convert("crate.fbx", text, null);
        defer crate.deinit();
        const primitive = &crate.model.primitives[0];
        const morph = &primitive.morph.?;
        try testing.expectEqual(count, morph.targets.len);
        var buffer: [16]u8 = undefined;
        for (morph.targets[1..], 2..) |*target, number| {
            try testing.expectEqual(@as(?usize, number - 1), morph.indexOf(try std.fmt.bufPrint(&buffer, "Lift{d:0>3}", .{number})));
            for (primitive.mesh.vertices, 0..) |vertex, index| {
                const lift = if (vertex.py > 1) 0.01 * @as(f32, @floatFromInt(number - 1)) else 0;
                try testing.expectApproxEqAbs(lift, target.moveOf(@intCast(index))[1], 1e-5);
            }
        }
        for (0..count) |index| try testing.expectEqual(@as(f32, if (!by_clip and index == count - 1) 1 else 0), morph.defaultWeight(index));
        if (!by_clip) continue;
        const clip = crate.model.animations[0];
        const track = clip.samplers[clip.channels[0].sampler];
        try testing.expectEqual(track.times.len * count, track.values.len);
        for (track.values[track.values.len - count ..], 0..) |weight, index| try testing.expectApproxEqAbs(@as(f32, if (index == count - 1) 1 else 0), weight, 1e-3);
    };
}

test "fbx: a morph target's clip brings it from none to all in one second" {
    const text = try fixtures.box(allocator, .{ .morph = true, .morph_clip = true });
    defer allocator.free(text);
    var crate = try convert("crate.fbx", text, null);
    defer crate.deinit();
    try testing.expectEqual(@as(usize, 1), crate.model.animations.len);
    const clip = crate.model.animations[0];
    try testing.expectEqualStrings("Swell", clip.name);
    try testing.expectEqual(@as(usize, 1), clip.channels.len);
    try testing.expectEqual(gltf.Path.weights, clip.channels[0].path);
    const track = clip.samplers[clip.channels[0].sampler];
    try testing.expectEqual(track.times.len, track.values.len);
    for (track.times, track.values) |time, weight| try testing.expectApproxEqAbs(time, weight, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 1), track.times[track.times.len - 1], 1e-4);
}

test "fbx: a light, a camera and a collision mesh are left out, in one line" {
    const text = try fixtures.box(allocator, .{ .extras = true });
    defer allocator.free(text);
    var crate = try convert("crate.fbx", text, null);
    defer crate.deinit();
    try testing.expectEqual(@as(usize, 1), crate.model.nodes.len);
    try testing.expectEqual(@as(usize, 1), crate.model.primitives.len);
    try testing.expectEqual(@as(usize, 1), crate.result.warnings.len);
    try testing.expectEqualStrings("left out: 1 light, 1 camera, 1 collision mesh (UCX_, UBX_, USP_, UCP_)", crate.result.warnings[0]);
}

// ─── Textures ───────────────────────────────────────────────────────────────

fn redPixel() ![]u8 {
    return png.encodeRgba(allocator, 1, 1, &.{ 200, 30, 20, 255 });
}

test "fbx: a texture is found beside the model, held in it, and white under the picture" {
    const pixel = try redPixel();
    defer allocator.free(pixel);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const text = try fixtures.box(allocator, .{ .texture = "..\\..\\art\\wood.png" });
    defer allocator.free(text);
    // Where the artist had it is gone; a kit keeps it in `textures/`.
    var beside = Beside{ .arena = scratch.allocator(), .names = &.{"textures/wood.png"}, .contents = &.{pixel} };
    var crate = try convert("crate.fbx", text, beside.files());
    defer crate.deinit();
    const material = crate.model.materials[0];
    try testing.expectEqualSlices(u8, pixel, crate.model.images[material.base_color_image.?].bytes.?);
    try testing.expectEqualSlices(f32, &.{ 1, 1, 1, 1 }, &material.base_color);
    try testing.expectEqual(@as(usize, 0), crate.result.warnings.len);
    // Nothing outside the model's folder was ever asked for.
    for (beside.asked.items) |path| {
        try testing.expect(std.mem.indexOf(u8, path, "..") == null);
        try testing.expect(path[0] != '/' and std.mem.indexOfScalar(u8, path, ':') == null);
    }
}

test "fbx: a tiled texture repeats as the file says" {
    const pixel = try redPixel();
    defer allocator.free(pixel);
    const text = try fixtures.box(allocator, .{ .texture = "wood.png", .embedded = pixel, .tile = .{ 0.5, 0.25 } });
    defer allocator.free(text);
    var crate = try convert("crate.fbx", text, null);
    defer crate.deinit();
    var low: [2]f32 = .{ 100, 100 };
    var high: [2]f32 = .{ -100, -100 };
    for (crate.model.primitives[0].mesh.vertices) |vertex| {
        low = .{ @min(low[0], vertex.u), @min(low[1], vertex.v) };
        high = .{ @max(high[0], vertex.u), @max(high[1], vertex.v) };
    }
    try testing.expectApproxEqAbs(@as(f32, 2), high[0] - low[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 4), high[1] - low[1], 1e-5);
}

test "fbx: an embedded texture needs no file" {
    const pixel = try redPixel();
    defer allocator.free(pixel);
    const text = try fixtures.box(allocator, .{ .texture = "wood.png", .embedded = pixel });
    defer allocator.free(text);
    var crate = try convert("crate.fbx", text, null);
    defer crate.deinit();
    try testing.expectEqualSlices(u8, pixel, crate.model.images[0].bytes.?);
    try testing.expectEqual(@as(usize, 0), crate.result.warnings.len);
}

test "fbx: a missing texture is named, and so is a map the engine reads from a Material" {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const text = try fixtures.box(allocator, .{ .texture = "wood.png", .normal_map = "wood_n.png" });
    defer allocator.free(text);
    var beside = Beside{ .arena = scratch.allocator() };
    var crate = try convert("crate.fbx", text, beside.files());
    defer crate.deinit();
    try testing.expectEqual(@as(?u32, null), crate.model.materials[0].base_color_image);
    try testing.expect(crate.warned("texture wood.png wasn't found"));
    try testing.expect(crate.warned("normal wood_n.png"));
    try testing.expectEqual(@as(usize, 2), crate.result.warnings.len);
}

test "fbx: a .tga the file names is taken from the .png the kit ships, else written again as PNG" {
    const pixel = try redPixel();
    defer allocator.free(pixel);
    const tga = [_]u8{ 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 1, 0, 24, 0x20, 20, 30, 200 };
    const text = try fixtures.box(allocator, .{ .texture = "wood.tga" });
    defer allocator.free(text);
    for ([_][]const u8{ "wood.tga", "wood.png" }, [_][]const u8{ &tga, pixel }) |name, bytes| {
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        var beside = Beside{ .arena = scratch.allocator(), .names = &.{name}, .contents = &.{bytes} };
        var crate = try convert("crate.fbx", text, beside.files());
        defer crate.deinit();
        var image = try png.decode(allocator, crate.model.images[0].bytes.?);
        defer image.deinit(allocator);
        try testing.expectEqualSlices(u8, &.{ 200, 30, 20, 255 }, image.rgba);
    }
}

// ─── OBJ ────────────────────────────────────────────────────────────────────

test "fbx: an .obj wears its .mtl, and one whose .mtl is missing says which" {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var beside = Beside{ .arena = scratch.allocator(), .names = &.{"square.mtl"}, .contents = &.{fixtures.square_mtl} };
    var sign = try convert("sign.obj", fixtures.square_obj, beside.files());
    defer sign.deinit();
    try testing.expect(!sign.result.metres);
    try testing.expectEqual(@as(usize, 2), sign.model.triangleCount());
    try testing.expectEqualStrings("Sign", sign.model.primitives[0].name);
    try expectSize(&sign.model, .{ 1, 1, 0 });
    const red = sign.model.materials[0];
    try testing.expectEqualStrings("Red", red.name);
    try testing.expectApproxEqAbs(@as(f32, 0.8), red.base_color[0], 1e-5);
    // A tight highlight of half strength: smoother than plain, not a mirror.
    try testing.expectApproxEqAbs(@as(f32, 0.545), red.roughness, 1e-2);
    // v runs down the picture: the corner at the foot is its last row.
    for (sign.model.primitives[0].mesh.vertices) |vertex| try testing.expectApproxEqAbs(3 - vertex.py, vertex.v, 1e-5);

    var alone = Beside{ .arena = scratch.allocator() };
    var plain = try convert("sign.obj", fixtures.square_obj, alone.files());
    defer plain.deinit();
    try testing.expectEqual(@as(usize, 2), plain.model.triangleCount());
    try testing.expect(plain.warned("square.mtl wasn't found"));

    // One that never named a materials file is missing nothing.
    var bare = try convert("bare.obj", "v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3\n", alone.files());
    defer bare.deinit();
    try testing.expectEqual(@as(usize, 0), bare.result.warnings.len);
}

test "fbx: a clip Blender writes twice, for its strip and for its action, comes in once" {
    const text = try fixtures.poleWith(allocator, &.{
        .{ .name = "Bend" },
        .{ .name = "Armature|Bend" },
        // Another motion of the same name is another clip.
        .{ .name = "Other|Bend", .degrees = 45 },
        // The same motion under another name may be meant.
        .{ .name = "Armature|Bow" },
    });
    defer allocator.free(text);
    var pole = try convert("pole.fbx", text, null);
    defer pole.deinit();
    const clips = pole.model.animations;
    try testing.expectEqual(@as(usize, 3), clips.len);
    for (clips, [_][]const u8{ "Bend", "Other|Bend", "Bow" }) |clip, name| try testing.expectEqualStrings(name, clip.name);
}

// ─── Names ──────────────────────────────────────────────────────────────────

test "fbx: clips are named the way a game would play them" {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const cases = [_]struct { sources: []const []const u8, names: []const []const u8 }{
        .{ .sources = &.{ "Armature|Walk", "Armature|Run" }, .names = &.{ "Walk", "Run" } },
        .{ .sources = &.{"Armature|mixamo.com|Layer0"}, .names = &.{"dance"} },
        .{ .sources = &.{"Take 001"}, .names = &.{"dance"} },
        .{ .sources = &.{ "Take 001", "Idle" }, .names = &.{ "Take 001", "Idle" } },
        .{ .sources = &.{ "Bob|Walk", "Ann|Walk" }, .names = &.{ "Bob|Walk", "Ann|Walk" } },
        .{ .sources = &.{ "Walk", "Walk", "" }, .names = &.{ "Walk", "Walk_2", "clip_3" } },
    };
    for (cases) |case| {
        const names = try anim.clipNames(arena, case.sources, "dance");
        for (case.names, names) |want, have| try testing.expectEqualStrings(want, have);
    }
}

// ─── A stranger's file ──────────────────────────────────────────────────────

test "fbx: cut short anywhere, a file is refused or read, never read past its end" {
    const pole = try fixtures.pole(allocator);
    defer allocator.free(pole);
    const crate = try fixtures.box(allocator, .{ .morph = true, .painted = .{ 1, 0, 0 }, .texture = "wood.png", .extras = true });
    defer allocator.free(crate);
    for ([_][]const u8{ "pole.fbx", "crate.fbx", "sign.obj" }, [_][]const u8{ pole, crate, fixtures.square_obj }) |name, whole| {
        var length: usize = 0;
        while (length < whole.len) : (length += 7) {
            const cut = try allocator.dupe(u8, whole[0..length]);
            defer allocator.free(cut);
            try expectHeld(name, cut);
        }
    }
}

/// Whatever the bytes, `convert` answers: a refusal with a reason, or a
/// `.glb` the engine reads.
fn expectHeld(name: []const u8, bytes: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var diag = gltf.Diag{};
    const request = model_convert.Request{ .name = name, .format = model_convert.formatOf(name).?, .bytes = bytes };
    const result = fbx.convert(arena.allocator(), &request, &diag) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.InvalidModel => return testing.expect(diag.message().len > 0),
    };
    var model = gltf.parse(allocator, result.glb, null, &diag) catch |err| {
        std.debug.print("{s}: what was written is refused: {s}\n", .{ name, diag.message() });
        return err;
    };
    model.deinit();
}

test "fbx: bytes changed at random are refused or read, never a crash" {
    const pole = try fixtures.pole(allocator);
    defer allocator.free(pole);
    const crate = try fixtures.box(allocator, .{ .morph = true, .painted = .{ 1, 0, 0 }, .texture = "wood.png" });
    defer allocator.free(crate);
    var random_state = std.Random.DefaultPrng.init(0x2160_FB58);
    const random = random_state.random();
    const pieces = [_][]const u8{ "-1", "99999999", "1e308", "nan", "0", "*0 {", "}", ",", "\"", "-2147483648" };
    for (0..400) |round| {
        const name = if (round % 3 == 0) "pole.fbx" else if (round % 3 == 1) "crate.fbx" else "sign.obj";
        const whole: []const u8 = if (round % 3 == 0) pole else if (round % 3 == 1) crate else fixtures.square_obj;
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(allocator);
        try bytes.appendSlice(allocator, whole);
        for (0..1 + random.uintLessThan(usize, 4)) |_| {
            const at = random.uintLessThan(usize, bytes.items.len);
            if (random.boolean()) {
                bytes.items[at] = random.int(u8);
            } else {
                const piece = pieces[random.uintLessThan(usize, pieces.len)];
                const end = @min(bytes.items.len, at + piece.len);
                @memcpy(bytes.items[at..end], piece[0 .. end - at]);
            }
        }
        expectHeld(name, bytes.items) catch |err| {
            std.debug.print("round {d} of {s}\n", .{ round, name });
            return err;
        };
    }
}

test "fbx: what isn't a model is refused with a reason a person can use" {
    for ([_]struct { name: []const u8, bytes: []const u8, why: []const u8 }{
        .{ .name = "a.fbx", .bytes = "", .why = "empty" },
        .{ .name = "a.fbx", .bytes = "stub", .why = "" },
        .{ .name = "a.obj", .bytes = "v 0 0 0\n", .why = "no mesh" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var diag = gltf.Diag{};
        const request = model_convert.Request{ .name = case.name, .format = model_convert.formatOf(case.name).?, .bytes = case.bytes };
        try testing.expectError(error.InvalidModel, fbx.convert(arena.allocator(), &request, &diag));
        testing.expect(std.mem.indexOf(u8, diag.message(), case.why) != null) catch |err| {
            std.debug.print("\"{s}\": {s}\n", .{ case.bytes, diag.message() });
            return err;
        };
    }
}
