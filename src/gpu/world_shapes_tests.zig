//! Tests for `world_shapes.zig`, on a picture: a shape past the 64th shows
//! whoever has it worn, by its name, its number, a clip or the file; two heads of
//! one model wear their own; and one that carries the mesh away is not left out.
//! Needs a GPU.
const std = @import("std");
const animation = @import("../animation/animation.zig");
const components = @import("../components/mod.zig");
const face_fixture = @import("../assets/face_fixture.zig");
const headless = @import("headless.zig");
const math = @import("../math/vec.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const Transform = @import("../math/transform.zig").Transform;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const width = 160;
const height = 160;
/// One past the 64th, one past the 130th, and the last of all.
const wanted = [_]usize{ 65, 130, 199 };

const Head = struct {
    worn: ?components.BlendShapes = null,
    shown: ?components.BlendShapes = null,
    morph: ?components.Morph = null,
    /// How far into the clip `Speak`.
    speaking: ?f32 = null,
    place: Transform = .{},
};

const Stage = struct {
    tmp: std.testing.TmpDir,
    root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    root_len: usize = 0,
    world: World,
    renderer: world_renderer.WorldRenderer,
    morphed: usize = 0,

    fn init(self: *Stage, model: face_fixture.Options) !void {
        const device = try headless.sharedDevice();
        self.* = .{ .tmp = std.testing.tmpDir(.{}), .world = World.init(allocator), .renderer = .init(allocator, device.device, device.queue) };
        errdefer self.deinit();
        self.root_len = try self.tmp.dir.realPath(std.testing.io, &self.root_buffer);
        try self.tmp.dir.createDirPath(std.testing.io, "assets");
        const bytes = try face_fixture.glb(allocator, model);
        defer allocator.free(bytes);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/face.glb", .data = bytes });
        self.renderer.setAssetRoot(self.root_buffer[0..self.root_len]);
    }

    fn deinit(self: *Stage) void {
        self.renderer.deinit();
        self.world.deinit();
        self.tmp.cleanup();
    }

    fn add(self: *Stage, head: Head) !Entity {
        const entity = try self.world.createEntity();
        try self.world.setComponent(entity, Transform, head.place);
        var mesh = components.MeshRenderer{ .cast_shadows = false };
        mesh.setMesh("assets/face.glb");
        try self.world.setComponent(entity, components.MeshRenderer, mesh);
        if (head.worn) |worn| try self.world.setComponent(entity, components.BlendShapes, worn);
        if (head.shown) |shown| try self.world.setComponent(entity, animation.shown_shapes.ShownShapes, .{ .worn = shown });
        if (head.morph) |morph| try self.world.setComponent(entity, components.Morph, morph);
        if (head.speaking) |time| {
            var speaks = components.Animator{ .time = time, .playing = false, .loop = false };
            speaks.setClip("Speak");
            try self.world.setComponent(entity, components.Animator, speaks);
        }
        return entity;
    }

    fn drawFrom(self: *Stage, eye: math.Vec, at: math.Vec) ![]u8 {
        const device = try headless.sharedDevice();
        const view = world_renderer.EntityCamera.lookingAt(eye, at);
        const pixels = try headless.renderToPixels(allocator, &self.renderer, device.instance, &self.world, view.camera(), width, height, 0, null);
        self.morphed = self.renderer.morph_buffers.count();
        return pixels;
    }

    /// From where shape `index` looks at.
    fn drawShape(self: *Stage, index: usize, count: usize) ![]u8 {
        const towards = face_fixture.direction(index, count);
        // Across it, so that a bump stands out against what is behind.
        const side = if (@abs(towards[1]) > 0.9) [3]f32{ 1, 0, 0 } else [3]f32{ towards[2], 0, -towards[0] };
        const length = @sqrt(side[0] * side[0] + side[2] * side[2]);
        const middle = math.vec3(face_fixture.middle[0], face_fixture.middle[1], face_fixture.middle[2]);
        return self.drawFrom(middle + math.vec3(side[0] / length * 2, 0, side[2] / length * 2), middle);
    }
};

/// How many pixels of the two pictures differ by more than a few steps.
fn apart(first: []const u8, second: []const u8) usize {
    var count: usize = 0;
    var index: usize = 0;
    while (index < first.len) : (index += 4) {
        for (first[index..][0..3], second[index..][0..3]) |left, right| {
            if (@abs(@as(i32, left) - right) > 12) {
                count += 1;
                break;
            }
        }
    }
    return count;
}

fn wears(name: []const u8, weight: f32) !components.BlendShapes {
    var worn = components.BlendShapes{};
    try worn.set(name, weight);
    return worn;
}

test "a shape past the 64th shows: by its name, by its number, by a clip and by the file, all the same face" {
    for (wanted) |shape| {
        errdefer std.debug.print("\n[shapes] shape {d}\n", .{shape});
        var name_buffer: [16]u8 = undefined;
        const name = face_fixture.nameOf(&name_buffer, shape);
        var number_buffer: [8]u8 = undefined;
        const number = try std.fmt.bufPrint(&number_buffer, "{d}", .{shape});
        var named = components.Morph{};
        named.setNamed(name);
        const Case = struct { what: []const u8, head: Head, model: face_fixture.Options = .{} };
        const cases = [_]Case{
            .{ .what = "at rest", .head = .{} },
            .{ .what = "by name", .head = .{ .worn = try wears(name, 1) } },
            .{ .what = "by number", .head = .{ .worn = try wears(number, 1) } },
            .{ .what = "by number in a file without names", .head = .{ .worn = try wears(number, 1) }, .model = .{ .unnamed = true } },
            .{ .what = "named in a Morph", .head = .{ .morph = named } },
            .{ .what = "for the picture alone", .head = .{ .shown = try wears(name, 1) } },
            .{ .what = "by a clip", .head = .{ .speaking = 1 }, .model = .{ .speaks = shape } },
            .{ .what = "by the file", .head = .{}, .model = .{ .worn = shape } },
        };
        var pictures: [cases.len][]u8 = undefined;
        var made: usize = 0;
        defer for (pictures[0..made]) |pixels| allocator.free(pixels);
        for (cases, &pictures, 0..) |case, *picture, index| {
            errdefer std.debug.print("{s}\n", .{case.what});
            var stage: Stage = undefined;
            // The bones have clips of their own; what is asked here is the shapes.
            var model = case.model;
            model.skinned = false;
            try stage.init(model);
            defer stage.deinit();
            _ = try stage.add(case.head);
            picture.* = try stage.drawShape(shape, model.shapes);
            made += 1;
            try expectEqual(@as(usize, if (index == 0) 0 else 1), stage.morphed);
            // A bump stands out against the background, and it is one and the same.
            const moved = apart(pictures[0], picture.*);
            errdefer std.debug.print("{d} pixels moved\n", .{moved});
            if (index == 1) try expect(moved > 100);
            if (index > 1) try expectEqual(@as(usize, 0), apart(pictures[1], picture.*));
        }
    }
}

test "a game made with 1.0 wears no shape past the 64th by its clips, its file or its Morph, and by a BlendShapes it does" {
    var name_buffer: [16]u8 = undefined;
    const name = face_fixture.nameOf(&name_buffer, 130);
    var named = components.Morph{};
    named.setNamed(name);
    for ([_]Head{ .{ .morph = named }, .{ .speaking = 1 }, .{} }) |head| {
        var stage: Stage = undefined;
        try stage.init(.{ .skinned = false, .worn = if (head.morph == null and head.speaking == null) 130 else null, .speaks = 130 });
        defer stage.deinit();
        stage.world.wears_every_shape = false;
        const entity = try stage.add(head);
        const before = try stage.drawShape(130, 200);
        defer allocator.free(before);
        try expectEqual(@as(usize, 0), stage.morphed);
        try stage.world.setComponent(entity, components.BlendShapes, try wears(name, 1));
        const after = try stage.drawShape(130, 200);
        defer allocator.free(after);
        try expectEqual(@as(usize, 1), stage.morphed);
        try expect(apart(before, after) > 100);
    }
}

test "two of one model wear two faces, and a shape two parts share moves both" {
    var stage: Stage = undefined;
    try stage.init(.{ .skinned = false, .band = true });
    defer stage.deinit();
    const left = Transform{ .position = math.vec3(-0.8, 0, 0) };
    const right = Transform{ .position = math.vec3(0.8, 0, 0) };
    var name_buffer: [16]u8 = undefined;
    const first = try stage.add(.{ .place = left, .worn = try wears(face_fixture.nameOf(&name_buffer, 100), 1) });
    _ = try stage.add(.{ .place = right, .worn = try wears(face_fixture.nameOf(&name_buffer, 101), 1) });
    allocator.free(try stage.drawFrom(math.vec3(0, 1, 4), math.vec3(0, 1, 0)));
    // A copy for each of the two heads, and none for the bands, which have neither.
    try expectEqual(@as(usize, 2), stage.morphed);
    // The last shape is the band's too.
    try stage.world.setComponent(first, components.BlendShapes, try wears(face_fixture.nameOf(&name_buffer, 199), 1));
    allocator.free(try stage.drawFrom(math.vec3(0, 1, 4), math.vec3(0, 1, 0)));
    try expectEqual(@as(usize, 3), stage.morphed);
    // One that moves nothing in either has no copy at all.
    try stage.world.setComponent(first, components.BlendShapes, try wears("BandOnly", 1));
    allocator.free(try stage.drawFrom(math.vec3(0, 1, 4), math.vec3(0, 1, 0)));
    try expectEqual(@as(usize, 1), stage.morphed);
}

test "a shape past the 64th that carries the mesh out of its box is seen where it went" {
    for ([_]bool{ false, true }) |skinned| {
        errdefer std.debug.print("\n[shapes] skinned {}\n", .{skinned});
        var stage: Stage = undefined;
        try stage.init(.{ .skinned = skinned, .far = 150 });
        defer stage.deinit();
        const eye = math.vec3(face_fixture.carried, 1, 3);
        const at = math.vec3(face_fixture.carried, 1, 0);
        const entity = try stage.add(.{});
        if (skinned) {
            var turn = components.Animator{ .playing = false };
            turn.setClip("Turn");
            try stage.world.setComponent(entity, components.Animator, turn);
        }
        const empty = try stage.drawFrom(eye, at);
        defer allocator.free(empty);
        var name_buffer: [16]u8 = undefined;
        try stage.world.setComponent(entity, components.BlendShapes, try wears(face_fixture.nameOf(&name_buffer, 150), 1));
        const there = try stage.drawFrom(eye, at);
        defer allocator.free(there);
        try expect(apart(empty, there) > 1000);
    }
}

test "what is worn for the picture lies over what the game has worn" {
    var name_buffer: [16]u8 = undefined;
    const name = face_fixture.nameOf(&name_buffer, 120);
    var pictures: [3][]u8 = undefined;
    for (&pictures, [_]Head{
        .{ .worn = try wears(name, 1) },
        .{ .worn = try wears(name, 0.25), .shown = try wears(name, 0.75) },
        .{ .worn = try wears(name, 0.25) },
    }) |*picture, head| {
        var stage: Stage = undefined;
        try stage.init(.{ .skinned = false });
        defer stage.deinit();
        _ = try stage.add(head);
        picture.* = try stage.drawShape(120, 200);
    }
    defer for (pictures) |pixels| allocator.free(pixels);
    try expectEqual(@as(usize, 0), apart(pictures[0], pictures[1]));
    try expect(apart(pictures[0], pictures[2]) > 40);
}
