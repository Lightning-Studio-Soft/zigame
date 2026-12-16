//! Tests for `Door`: it really moves, it vanishes when it has nowhere to go,
//! and it says when it has finished.
const std = @import("std");
const door_mod = @import("door.zig");
const support = @import("behaviour_test_support.zig");
const components = @import("mod.zig");
const math = @import("../math/vec.zig");

const Door = door_mod.Door;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn door(fixture: *support.Fixture, name: []const u8, link: []const u8, move: math.Vec) !support.Entity {
    const entity = try fixture.spawnAt(name, math.vec3(0, 0, 0));
    var value = Door{ .move = move, .speed = 4 };
    @memcpy(value.link[0..link.len], link);
    value.link_len = @intCast(link.len);
    try fixture.world.setComponent(entity, Door, value);
    return entity;
}

test "opening slides it the whole way, and closing brings it back" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const gate = try door(&fixture, "Gate", "north", math.vec3(0, 4, 0));

    fixture.runSeconds(0.5);
    try expectEqual(@as(f32, 0), fixture.positionOf(gate)[1]);

    try expectEqual(@as(usize, 1), door_mod.setByLink(&fixture.world, "north", true));
    fixture.runSeconds(0.5);
    // 4 m at 4 m/s is half way in half a second.
    const half = fixture.positionOf(gate)[1];
    try expect(half > 1.8 and half < 2.2);
    fixture.runSeconds(0.6);
    try expectEqual(@as(f32, 4), fixture.positionOf(gate)[1]);
    try expect(fixture.recorder.sawTopic("opened"));

    _ = door_mod.setByLink(&fixture.world, "north", false);
    fixture.runSeconds(1.1);
    try expectEqual(@as(f32, 0), fixture.positionOf(gate)[1]);
    try expect(fixture.recorder.sawTopic("closed"));
}

test "a door with nowhere to go vanishes and stops being solid" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const field = try door(&fixture, "Force field", "west", math.vec3_zero);
    try fixture.world.setComponent(field, components.Collider, .{ .shape = .box });
    try fixture.world.setComponent(field, components.MeshRenderer, .{});

    fixture.run(2);
    try expect(fixture.world.getComponent(field, components.Collider).?.enabled);
    try expect(fixture.world.getComponent(field, components.MeshRenderer).?.visible);

    _ = door_mod.setByLink(&fixture.world, "west", true);
    fixture.run(2);
    try expect(!fixture.world.getComponent(field, components.Collider).?.enabled);
    try expect(!fixture.world.getComponent(field, components.MeshRenderer).?.visible);
}

test "a link opens every door that shares it, and nothing that does not" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const left = try door(&fixture, "Left", "twin", math.vec3(-2, 0, 0));
    const right = try door(&fixture, "Right", "twin", math.vec3(2, 0, 0));
    const other = try door(&fixture, "Other", "south", math.vec3(0, 2, 0));

    try expectEqual(@as(usize, 2), door_mod.setByLink(&fixture.world, "twin", true));
    fixture.runSeconds(1.0);
    try expect(fixture.world.getComponent(left, Door).?.open);
    try expect(fixture.world.getComponent(right, Door).?.open);
    try expect(!fixture.world.getComponent(other, Door).?.open);
    // An empty link addresses nothing at all.
    try expectEqual(@as(usize, 0), door_mod.setByLink(&fixture.world, "", true));
}

test "the descriptors cover the authored fields and none of the runtime ones" {
    try expectEqual(@as(usize, 5), door_mod.fields.len);
    for (door_mod.fields) |field| try expect(field.tooltip.len > 0);
    try expect(door_mod.meta.field("progress") == null);
    try expect(door_mod.meta.field("origin") == null);
}
