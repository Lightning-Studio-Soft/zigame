//! Tests for `spawner_layout`: where copies start and how each one differs.
const std = @import("std");
const layout = @import("spawner_layout.zig");
const components = @import("mod.zig");
const clone_mod = @import("clone.zig");
const math = @import("../math/vec.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "spawner layout: the box layout is the old scatter, sum for sum, so old scenes keep their digest" {
    const here = math.vec3(5, 1, -2);
    const settings: layout.Settings = .{ .area = math.vec3(2, 0.5, 3), .offset = math.vec3(0, 1, 0) };
    for (0..40) |index| {
        // What the spawner did before layouts, written out.
        var old = here + settings.offset;
        const draw: u64 = index;
        old[0] += settings.area[0] * clone_mod.scatter(7, draw * 3 + 0);
        old[1] += settings.area[1] * clone_mod.scatter(7, draw * 3 + 1);
        old[2] += settings.area[2] * clone_mod.scatter(7, draw * 3 + 2);
        const now = layout.startPosition(here, settings, 7, @intCast(index));
        try expectEqual(old[0], now[0]);
        try expectEqual(old[1], now[1]);
        try expectEqual(old[2], now[2]);
    }
}

test "spawner layout: a grid works its cells out from the burst and centres them on x and z" {
    const settings: layout.Settings = .{ .layout = .grid, .burst = 500, .spacing = math.vec3(0.5, 1, 0.5) };
    const cells = layout.gridCells(settings);
    try expectEqual(@as(u32, 23), cells[0]);
    try expectEqual(@as(u32, 1), cells[1]);
    try expectEqual(@as(u32, 22), cells[2]);
    try expect(cells[0] * cells[1] * cells[2] >= 500);

    const first = layout.startPosition(math.vec3(0, 0, 0), settings, 1, 0);
    try expectEqual(@as(f32, -5.5), first[0]);
    try expectEqual(@as(f32, -5.25), first[2]);
    const second = layout.startPosition(math.vec3(0, 0, 0), settings, 1, 1);
    try expectEqual(@as(f32, -5.0), second[0]);
    // The last cell of the full grid is the mirror of the first.
    const last = layout.startPosition(math.vec3(0, 0, 0), settings, 1, 23 * 22 - 1);
    try expectEqual(@as(f32, 5.5), last[0]);
    try expectEqual(@as(f32, 5.25), last[2]);

    // Counts it is given are kept; layers stack up from the spawner.
    const stacked: layout.Settings = .{ .layout = .grid, .burst = 8, .grid = math.vec3(2, 2, 2) };
    const top = layout.startPosition(math.vec3(0, 0, 0), stacked, 1, 7);
    try expectEqual(@as(f32, 0.5), top[0]);
    try expectEqual(@as(f32, 1), top[1]);
    try expectEqual(@as(f32, 0.5), top[2]);
}

test "spawner layout: a ring puts every copy at the radius, evenly round" {
    const settings: layout.Settings = .{ .layout = .ring, .burst = 4, .radius = 3 };
    const expected = [_][2]f32{ .{ 3, 0 }, .{ 0, 3 }, .{ -3, 0 }, .{ 0, -3 } };
    for (expected, 0..) |point, index| {
        const position = layout.startPosition(math.vec3(1, 2, 3), settings, 1, @intCast(index));
        try expect(@abs(position[0] - (1 + point[0])) < 1e-5);
        try expectEqual(@as(f32, 2), position[1]);
        try expect(@abs(position[2] - (3 + point[1])) < 1e-5);
    }
}

test "spawner layout: a line runs from offset to to, both ends included" {
    const settings: layout.Settings = .{ .layout = .line, .burst = 5, .offset = math.vec3(-4, 0, 0), .to = math.vec3(4, 2, 0) };
    const start = layout.startPosition(math.vec3(0, 0, 0), settings, 1, 0);
    const middle = layout.startPosition(math.vec3(0, 0, 0), settings, 1, 2);
    const end = layout.startPosition(math.vec3(0, 0, 0), settings, 1, 4);
    try expectEqual(@as(f32, -4), start[0]);
    try expectEqual(@as(f32, 0), middle[0]);
    try expectEqual(@as(f32, 1), middle[1]);
    try expectEqual(@as(f32, 4), end[0]);
    try expectEqual(@as(f32, 2), end[1]);
}

test "spawner variation: the same seed and copy draw the same value, between min and max" {
    var row: layout.Variation = .{ .min = .{ 0.2, -1, 5, 0 }, .max = .{ 1, 1, 6, 0 } };
    row.setField("Material.base_color");
    var differs = false;
    for (0..200) |index| {
        const value = layout.draw(9, @intCast(index), 0, &row);
        try expectEqual(value, layout.draw(9, @intCast(index), 0, &row));
        inline for (0..3) |lane| try expect(value[lane] >= @min(row.min[lane], row.max[lane]) and value[lane] <= @max(row.min[lane], row.max[lane]));
        if (value[0] != layout.draw(10, @intCast(index), 0, &row)[0]) differs = true;
    }
    // Another seed is another set of copies.
    try expect(differs);
}

test "spawner variation: uniform draws once for every lane" {
    const row: layout.Variation = .{ .min = .{ 0.5, 0.5, 0.5, 0 }, .max = .{ 1.5, 1.5, 1.5, 0 }, .uniform = true };
    for (0..50) |index| {
        const value = layout.draw(3, @intCast(index), 1, &row);
        try expectEqual(value[0], value[1]);
        try expectEqual(value[0], value[2]);
    }
}

test "spawner variation: an unknown component or field is refused with the reason" {
    var registry = ComponentRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);

    var rows: [2]layout.Variation = .{ .{}, .{} };
    rows[0].setField("Material.base_color");
    rows[1].setField("velocity");
    var reason: layout.Reason = .{};
    try expect(layout.check(&registry, &rows, &reason));

    rows[1].setField("Materal.base_color");
    try expect(!layout.check(&registry, &rows, &reason));
    try expectEqualStrings("Spawner.variations[1].field \"Materal.base_color\": there is no component named Materal", reason.text());

    rows[1].setField("Transform.sclae");
    try expect(!layout.check(&registry, &rows, &reason));
    try expectEqualStrings("Spawner.variations[1].field \"Transform.sclae\": Transform has no field \"sclae\"", reason.text());

    rows[1].setField("Transform.rotation");
    try expect(!layout.check(&registry, &rows, &reason));
    try expect(std.mem.indexOf(u8, reason.text(), "rotation") != null);

    rows[1].setField("speed");
    try expect(!layout.check(&registry, &rows, &reason));
    try expect(std.mem.indexOf(u8, reason.text(), "Component.field") != null);
}

test "spawner variation: a drawn value lands in a float, an int and a colour field" {
    var registry = ComponentRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var reason: layout.Reason = .{};

    var material: components.MaterialComponent = .{};
    const colour = layout.resolveTarget(&registry, "Material.base_color", &reason).?.field;
    layout.write(@ptrCast(&material), colour.descriptor, .{ 0.25, 0.5, 0.75, 1 });
    try expectEqual(@as(f32, 0.5), material.base_color[1]);

    var body: components.RigidBody = .{};
    const bounce = layout.resolveTarget(&registry, "RigidBody.restitution", &reason).?.field;
    layout.write(@ptrCast(&body), bounce.descriptor, .{ 0.9, 0, 0, 0 });
    try expectEqual(@as(f32, 0.9), body.restitution);
}
