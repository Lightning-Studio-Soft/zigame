//! Tests for finding and setting a key's field (`field_key.zig`).
const std = @import("std");
const testing = std.testing;
const components = @import("../components/mod.zig");
const field_key = @import("field_key.zig");
const file_mod = @import("timeline_file.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;

const KeyValue = field_key.KeyValue;

fn builtins() !ComponentRegistry {
    var registry = ComponentRegistry.init(testing.allocator);
    errdefer registry.deinit();
    try components.registerBuiltins(&registry);
    return registry;
}

fn lanes(values: anytype) KeyValue {
    var out: KeyValue.Lanes = .{ .count = values.len };
    inline for (values, 0..) |value, index| out.values[index] = value;
    return .{ .lanes = out };
}

test "a field is set by the name a scene has for it: a number, a turn in degrees, a choice, a row's" {
    var registry = try builtins();
    defer registry.deinit();
    var world = World.init(testing.allocator);
    defer world.deinit();
    const entity = try world.createNamedEntity("Guard");
    try world.setComponent(entity, Transform, .{});
    try world.setComponent(entity, components.CameraComponent, .{});
    var layers: components.AnimationLayers = .{};
    layers.layer_count = 2;
    layers.layers[1].name_len = 4;
    @memcpy(layers.layers[1].name[0..4], "wave");
    try world.setComponent(entity, components.AnimationLayers, layers);

    const Set = struct {
        fn set(reg: *const ComponentRegistry, in: *World, who: u32, component: []const u8, field: []const u8, value: KeyValue) !void {
            var diag: field_key.Diag = .{};
            const place = field_key.find(reg, component, field, &diag) orelse {
                std.debug.print("{s}\n", .{diag.message()});
                return error.TestUnexpectedResult;
            };
            const bytes = in.getComponentByMetaMut(who, place.meta).?;
            const slot = field_key.slotOf(reg, place, bytes).?;
            try testing.expect(field_key.differs(slot, value, null));
            field_key.write(bytes + (@intFromPtr(slot.ptr) - @intFromPtr(bytes)), slot.field, value, null);
            try testing.expect(!field_key.differs(slot, value, null));
        }
    };
    try Set.set(&registry, &world, entity, "Transform", "position", lanes(.{ 1, 2, 3 }));
    try Set.set(&registry, &world, entity, "Transform", "rotation", lanes(.{ 0, 90, 0 }));
    try Set.set(&registry, &world, entity, "Camera", "fov", .{ .number = 30 });
    try Set.set(&registry, &world, entity, "Camera", "active", .{ .flag = false });
    try Set.set(&registry, &world, entity, "Camera", "mode", .{ .text = "orthographic" });
    try Set.set(&registry, &world, entity, "AnimationLayers", "layers.wave.weight", .{ .number = 0.25 });
    try Set.set(&registry, &world, entity, "AnimationLayers", "layers.0.weight", .{ .number = 0.75 });

    const transform = world.getComponent(entity, Transform).?;
    try testing.expectEqual(@as(f32, 2), transform.position[1]);
    try testing.expectApproxEqAbs(@sqrt(@as(f32, 0.5)), transform.rotation[1], 1e-5);
    const camera = world.getComponent(entity, components.CameraComponent).?;
    try testing.expectEqual(@as(f32, 30), camera.fov);
    try testing.expect(!camera.active);
    try testing.expectEqual(components.ProjectionMode.orthographic, camera.mode);
    const after = world.getComponent(entity, components.AnimationLayers).?;
    try testing.expectEqual(@as(f32, 0.25), after.layers[1].weight);
    try testing.expectEqual(@as(f32, 0.75), after.layers[0].weight);
}

test "a field takes a value when setting it does something" {
    var registry = try builtins();
    defer registry.deinit();
    const somebody = struct {
        fn find(_: *const anyopaque, name: []const u8) ?u32 {
            return if (std.mem.eql(u8, name, "Guard")) 7 else null;
        }
    };
    const who: field_key.Who = .{ .ctx = &registry, .find = somebody.find };
    const long = "a text of so many letters that no name of anything has any room for it, whoever thought of it, and which goes on and on and on, ";
    const values = [_]KeyValue{
        .{ .number = 0.25 },
        .{ .number = 3 },
        .{ .number = -70000 },
        .{ .number = std.math.nan(f64) },
        .{ .flag = true },
        .{ .text = "spot" },
        .{ .text = "Guard" },
        .{ .text = "Nobody" },
        .{ .text = "" },
        .{ .text = long ++ long ++ long ++ long ++ long },
        lanes(.{ 1, 2, 3 }),
        lanes(.{ 0.5, 0.5, 0.5, 0.5 }),
        lanes(.{ 1, 2 }),
        lanes(.{ 1, std.math.inf(f32), 2 }),
    };
    const fields = [_][2][]const u8{
        .{ "Light", "kind" },            .{ "Light", "intensity" },    .{ "Light", "color" },
        .{ "Transform", "position" },    .{ "Transform", "rotation" }, .{ "Camera", "active" },
        .{ "Camera", "priority" },       .{ "Text", "text" },          .{ "Text", "offset" },
        .{ "BoneAttachment", "target" },
    };
    for (fields) |field| {
        const known = field_key.find(&registry, field[0], field[1], null).?.field.?;
        var taken: usize = 0;
        for (values) |value| {
            // Bytes that none of these values is.
            var bytes: [16384]u8 align(16) = @splat(0x7b);
            field_key.write(&bytes, known, value, who);
            const is_set = !std.mem.allEqual(u8, &bytes, 0x7b);
            taken += @intFromBool(is_set);
            if (is_set == field_key.isTaken(known, value, who)) continue;
            std.debug.print("{s}.{s}: set {}, taken {}: {any}\n", .{ field[0], field[1], is_set, !is_set, value });
            return error.TestUnexpectedResult;
        }
        try testing.expect(taken > 0 and taken < values.len);
    }
}

test "an ease that goes past the end of a field's range leaves the field at its end" {
    var registry = try builtins();
    defer registry.deinit();
    var camera: components.CameraComponent = .{};
    const place = field_key.find(&registry, "Camera", "fov", null).?;
    field_key.write(@ptrCast(&camera), place.field.?, .{ .number = -20 }, null);
    try testing.expectEqual(@as(f32, @floatCast(place.field.?.min)), camera.fov);
}

test "a name that means nothing is refused with what it could be" {
    var registry = try builtins();
    defer registry.deinit();
    const cases = [_][3][]const u8{
        .{ "Lamp", "intensity", "there is no component called \"Lamp\"" },
        .{ "Lihgt", "intensity", "there is no component called \"Lihgt\" (did you mean \"Light\"?)" },
        .{ "Transform", "place", "Transform has no field \"place\"" },
        .{ "Transform", "postion", "Transform has no field \"postion\" (did you mean \"position\"?)" },
        .{ "AnimationLayers", "layer", "AnimationLayers has no field \"layer\" (did you mean \"layers\"?)" },
        .{ "AnimationLayers", "layers", "AnimationLayers.layers is a list; a key sets one field of one row: AnimationLayers.layers.0.<field>, or the row's name for the 0" },
        .{ "AnimationLayers", "layers.wave", "AnimationLayers.layers.wave names no field; it is AnimationLayers.layers.<row>.<field>" },
        .{ "AnimationLayers", "layers.wave.size", "a row of AnimationLayers.layers has no field \"size\"" },
        .{ "AnimationLayers", "layers.wave.wieght", "a row of AnimationLayers.layers has no field \"wieght\" (did you mean \"weight\"?)" },
        .{ "AnimationLayers", "layer.wave.weight", "AnimationLayers has no list \"layer\" (did you mean \"layers\"?)" },
        .{ "Transform", "position.x", "Transform.position is set as a whole: leave out \".x\" and give all of it" },
        .{ "Timeline", "state", "no key sets a Timeline, which would be held and begin again and again: a row in \"timelines\" plays one inside this one" },
        .{ "Talk", "state", "no key sets a Talk, which would be held and begin again and again: a row in \"talks\" starts a conversation" },
        .{ "Quests", "quests.harbour.state", "no key sets a Quests, which would be held and begin again and again: an event starts a quest, by the quest's own \"on\" or a start_quest row" },
    };
    for (cases) |case| {
        var diag: field_key.Diag = .{};
        try testing.expectEqual(null, field_key.find(&registry, case[0], case[1], &diag));
        try testing.expectEqualStrings(case[2], diag.message());
    }
}

test "a value of the wrong kind or out of range is a problem said in words" {
    var registry = try builtins();
    defer registry.deinit();
    const Case = struct { []const u8, []const u8, KeyValue, ?[]const u8 };
    const cases = [_]Case{
        .{ "Transform", "position", lanes(.{ 1, 2, 3 }), null },
        .{ "Transform", "position", lanes(.{ 1, 2 }), "takes three numbers" },
        .{ "Transform", "position", .{ .number = 1 }, "takes three numbers" },
        .{ "Transform", "rotation", lanes(.{ 0, 90, 0 }), null },
        .{ "Transform", "rotation", .{ .number = 90 }, "takes three degrees or four numbers" },
        .{ "Camera", "active", .{ .number = 1 }, "takes true or false" },
        .{ "Camera", "mode", .{ .text = "flat" }, "has no \"flat\"; it is perspective, orthographic" },
        .{ "Camera", "fov", .{ .number = 400 }, "must be between 1 and 179 (got 400)" },
        // Three hundred digits: too long to say, and wrong all the same.
        .{ "Camera", "fov", .{ .number = 1e-300 }, "must be between 1 and 179" },
    };
    for (cases) |case| {
        const place = field_key.find(&registry, case[0], case[1], null).?;
        var buffer: [256]u8 = undefined;
        const said = field_key.problem(&buffer, place.field.?, case[2]);
        if (case[3]) |wanted| try testing.expectEqualStrings(wanted, said.?) else try testing.expectEqual(null, said);
    }
}
