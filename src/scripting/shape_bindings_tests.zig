//! `zigame.animation`'s shapes from Lua: a face driven by name, a hundred shapes in
//! a call, what is read back, and every mistake in words with nothing changed.
const std = @import("std");
const core = @import("../core.zig");
const support = @import("test_support.zig");
const digest = @import("../harness/digest.zig");
const stack_depth = @import("../harness/stack_depth.zig");
const face_fixture = @import("../assets/face_fixture.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const BlendShapes = core.components.BlendShapes;
const shown_shapes = core.animation.shown_shapes;

/// A scripted head of 200 shapes, and the models scripts ask.
const Stage = struct {
    harness: support.Harness = undefined,
    library: core.animation.Library = undefined,
    head: support.Entity = undefined,

    fn start(self: *Stage, script: []const u8) !void {
        try self.harness.start(.{});
        errdefer self.harness.deinit();
        const bytes = try face_fixture.glb(allocator, .{ .detail = 8 });
        defer allocator.free(bytes);
        try self.harness.tmp.dir.createDirPath(std.testing.io, "assets");
        try self.harness.write("assets/face.glb", bytes);
        try self.harness.write("scripts/face.lua", script);
        self.library = .init(allocator);
        self.library.setRoot(self.harness.root());
        self.harness.runtime.animation_library = &self.library;
        self.head = try self.harness.spawnScript("Head", "scripts/face.lua");
        var mesh = core.components.MeshRenderer{};
        mesh.setMesh("assets/face.glb");
        try self.harness.world.setComponent(self.head, core.components.MeshRenderer, mesh);
    }

    fn deinit(self: *Stage) void {
        self.harness.deinit();
        self.library.deinit();
    }

    fn tick(self: *Stage) !void {
        self.harness.runtime.update(1.0 / 60.0);
        try self.harness.expectNoErrors();
    }

    fn worn(self: *Stage) *const BlendShapes {
        return self.harness.world.getComponent(self.head, BlendShapes).?;
    }
};

test "a script wears shapes by name and by number, reads them back, and lists what there is" {
    var stage: Stage = .{};
    try stage.start(
        \\function on_update(self)
        \\  local animation = zigame.animation
        \\  local names = animation.shapes(self)
        \\  assert(#names == 200 and names[1] == "Shape001" and names[200] == "Shape200")
        \\  assert(animation.shape(self, "Shape105") == 0)
        \\  animation.set_shape(self, "Shape105", 0.5)
        \\  animation.set_shape(self, 150, 0.25)
        \\  assert(animation.shape(self, "Shape105") == 0.5 and animation.shape(self, 150) == 0.25)
        \\  animation.set_shapes(self, { Shape105 = 0, Shape001 = 1, ["Shape200"] = -0.5 })
        \\  assert(animation.shape(self, "Shape105") == 0 and animation.shape(self, "150") == 0.25)
        \\end
    );
    defer stage.deinit();
    try stage.tick();
    const rows = stage.worn().list();
    try expectEqual(@as(usize, 3), rows.len);
    for (rows, [_][]const u8{ "150", "Shape001", "Shape200" }, [_]f32{ 0.25, 1, -0.5 }) |*row, name, weight| {
        try std.testing.expectEqualStrings(name, row.getShape());
        try expectEqual(weight, row.weight);
    }
}

test "a hundred shapes change every tick in one call, on two machines alike" {
    const script =
        \\local worn = {}
        \\local names
        \\local at = 0
        \\function on_update(self)
        \\  names = names or zigame.animation.shapes(self)
        \\  at = at + 1
        \\  for index = 1, 100 do worn[names[index * 2]] = math.abs(math.sin(at * 0.1 + index)) end
        \\  zigame.animation.set_shapes(self, worn, { only = true })
        \\end
    ;
    var stages: [2]Stage = .{ .{}, .{} };
    for (&stages, 0..) |*stage, index| {
        errdefer for (stages[0..index]) |*made| made.deinit();
        try stage.start(script);
    }
    defer for (&stages) |*stage| stage.deinit();
    for (0..5) |_| {
        for (&stages) |*stage| try stage.tick();
        try expectEqual(@as(usize, 100), stages[0].worn().list().len);
        try expectEqual(digest.worldDigest(&stages[0].harness.world, &stages[0].harness.registry), digest.worldDigest(&stages[1].harness.world, &stages[1].harness.registry));
    }
}

test "a hundred shapes in a call take little of the stack" {
    const scripts = [_][]const u8{
        "function on_update(self) end",
        \\local worn = {}
        \\for index = 1, 100 do worn[string.format("Shape%03d", index * 2)] = index / 100 end
        \\function on_update(self)
        \\  zigame.animation.set_shapes(self, worn, { only = true })
        \\  zigame.animation.set_view_shapes(self, worn)
        \\  zigame.animation.set_shape(self, "Shape001", 1)
        \\end
    };
    var taken: [scripts.len]usize = undefined;
    for (scripts, &taken) |script, *bytes| {
        var stage: Stage = .{};
        try stage.start(script);
        defer stage.deinit();
        try stage.tick();
        bytes.* = try stack_depth.of(4 * 1024 * 1024, &stage, Stage.tick);
    }
    std.debug.print("\n[shapes] a script's tick takes {d} bytes of the stack, one that sets a hundred shapes {d}\n", .{ taken[0], taken[1] });
    try expect(taken[1] < taken[0] + 192 * 1024);
}

test "shapes that follow the camera differ on two machines of a match, and the match does not" {
    // The same script and the same players; each looks from its own side.
    const script =
        \\local at = 0
        \\function on_update(self)
        \\  at = at + 1
        \\  zigame.animation.set_shape(self, "Shape105", (at % 10) / 10)
        \\  local eye = zigame.camera.screen_to_ray(640, 360).origin
        \\  local x, _, z = self:position()
        \\  zigame.animation.set_view_shapes(self, { Shape150 = math.abs(eye.x - x) / 10, Shape151 = 0.1 })
        \\  zigame.animation.set_view_shape(self, "Shape152", math.abs(eye.z - z) / 10)
        \\  assert(zigame.animation.shape(self, "Shape150") == 0)
        \\end
    ;
    var stages: [2]Stage = .{ .{}, .{} };
    for (&stages, [_]f32{ 1, 5 }, 0..) |*stage, side, index| {
        errdefer for (stages[0..index]) |*made| made.deinit();
        try stage.start(script);
        const world = &stage.harness.world;
        try world.setComponent(stage.head, core.Transform, .{});
        const camera = try world.createNamedEntity("Camera");
        // Where each one's camera is, is its own as well: no part of what is compared.
        try world.setComponent(camera, core.Transform, .{ .position = .{ side, 1, side, 0 } });
        try world.setComponent(camera, core.components.CameraComponent, .{ .active = true });
    }
    defer for (&stages) |*stage| stage.deinit();
    for (0..30) |_| {
        for (&stages) |*stage| try stage.tick();
        const own = [2]*const BlendShapes{ shown_shapes.of(&stages[0].harness.world, stages[0].head).?, shown_shapes.of(&stages[1].harness.world, stages[1].head).? };
        try expect(own[0].weight("Shape150") != own[1].weight("Shape150"));
        try expect(own[0].weight("Shape152") != own[1].weight("Shape152"));
        // The head is the same down to its digest, camera or not.
        try expectEqual(
            digest.entityDigest(&stages[0].harness.world, &stages[0].harness.registry, stages[0].head),
            digest.entityDigest(&stages[1].harness.world, &stages[1].harness.registry, stages[1].head),
        );
    }
}

test "a mistake with a shape is an error that says what there is, and changes nothing" {
    const cases = [_][2][]const u8{
        .{ "set_shape(self, 'shape105', 1)", "zigame.animation.set_shape: the model has no shape called \"shape105\" (did you mean \"Shape" },
        .{ "set_shape(self, 200, 1)", "no shape 200: the most a part of the model has is 200, counted from 0" },
        .{ "set_shape(self, 1.5, 1)", "a shape's number is a whole one, counted from 0" },
        .{ "set_shape(self, 'Shape001', 0/0)", "a shape's weight must be a number" },
        .{ "set_shapes(self, 'Shape001')", "expected a table like { Smile = 0.4, JawOpen = 0.1 }, got string" },
        // One that is right does not land where another is wrong.
        .{ "set_shapes(self, { Shape002 = 1, Nobody = 1 })", "the model has no shape called \"Nobody\"" },
        .{ "set_shapes(self, { Shape002 = 'much' })", "the weight of \"Shape002\" must be a number, got string" },
        .{ "set_shapes(self, { Shape002 = 1 }, { ease = 1 })", "has only and replace, and no \"ease\"" },
        .{ "set_view_shape(self, 'Nobody', 1)", "zigame.animation.set_view_shape: the model has no shape called \"Nobody\"" },
    };
    for (cases) |case| {
        errdefer std.debug.print("\n{s}\n", .{case[0]});
        var stage: Stage = .{};
        const script = try std.fmt.allocPrint(allocator,
            \\function on_start(self) zigame.animation.set_shape(self, "Shape009", 1) end
            \\function on_update(self) zigame.animation.{s} end
        , .{case[0]});
        defer allocator.free(script);
        try stage.start(script);
        defer stage.deinit();
        stage.harness.runtime.update(1.0 / 60.0);
        const said = stage.harness.firstError() orelse return error.NoError;
        if (std.mem.indexOf(u8, said.message, case[1]) == null) {
            std.debug.print("\nsaid: {s}\n", .{said.message});
            return error.OtherWords;
        }
        try expectEqual(@as(usize, 1), stage.worn().list().len);
        try expect(shown_shapes.of(&stage.harness.world, stage.head) == null);
    }
}
