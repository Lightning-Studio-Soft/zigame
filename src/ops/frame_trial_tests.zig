//! What a picture costs with and without a thing, on a card whose times are
//! exact (`frame_report_fixture.zig`): the difference is that thing's own, and
//! the world is as it was.
const std = @import("std");
const components = @import("../components/mod.zig");
const frame_trial = @import("frame_trial.zig");
const fixture_mod = @import("frame_report_fixture.zig");

const Fixture = fixture_mod.Fixture;
const testing = std.testing;
const allocator = std.testing.allocator;

fn msOf(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

test "a frame trial says what each thing costs, and puts the world back" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.write("assets/materials/wet.json", "{\"base_color_texture\":\"assets/noise.png\"}");
    const crate = try fixture.spawn("Crate", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"gold\"}}");
    const floor = try fixture.spawn("Floor", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"white\"},\"Material\":{\"base_color_texture\":\"assets/noise.png\",\"alpha\":0.5}}");
    const sign = try fixture.spawn("Sign", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"assets/noise.png\"}}");
    const lamp = try fixture.spawn("Lamp", "{\"Transform\":{},\"Light\":{\"kind\":\"point\",\"cast_shadows\":true}}");
    const world = &fixture.session.world;
    const before = fixture.session.stateDigest();

    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const stage = frame_trial.Stage{ .session = fixture.session, .renderer = fixture.card.renderer(), .width = 64, .height = 64 };
    var suspects = [_]frame_trial.Suspect{
        .{ .kind = .light, .members = &.{lamp} },
        .{ .kind = .model, .members = &.{crate} },
        .{ .kind = .model, .members = &.{ crate, sign } },
        .{ .kind = .material, .members = &.{floor} },
        .{ .kind = .texture, .members = &.{floor} },
        .{ .kind = .texture, .members = &.{sign} },
        .{ .kind = .texture, .members = &.{crate} },
    };
    try frame_trial.measure(scratch.allocator(), &stage, &suspects);

    // The lamp: six pictures of three casters, and the light it sheds.
    try testing.expectApproxEqAbs(msOf(6 * 3 * fixture_mod.shadow_ns + fixture_mod.shine_ns), suspects[0].ms, 0.001);
    // A model's shadow is the lamp's, not its own.
    try testing.expectApproxEqAbs(msOf(fixture_mod.model_ns), suspects[1].ms, 0.001);
    try testing.expectApproxEqAbs(msOf(2 * fixture_mod.model_ns + fixture_mod.picture_ns), suspects[2].ms, 0.001);
    try testing.expectApproxEqAbs(msOf(fixture_mod.picture_ns + fixture_mod.glass_ns), suspects[3].ms, 0.001);
    try testing.expectApproxEqAbs(msOf(fixture_mod.picture_ns), suspects[4].ms, 0.001);
    try testing.expectApproxEqAbs(msOf(fixture_mod.picture_ns), suspects[5].ms, 0.001);
    // Gold has no picture to take off.
    try testing.expectEqual(0, suspects[6].ms);

    try testing.expectEqual(before, fixture.session.stateDigest());
    try testing.expectEqualStrings("gold", world.getComponent(crate, components.MeshRenderer).?.getMaterial());
    try testing.expectEqualStrings("assets/noise.png", world.getComponent(sign, components.MeshRenderer).?.getMaterial());
    try testing.expectEqualStrings("assets/noise.png", world.getComponent(floor, components.MaterialComponent).?.getBaseColorTexture());
    try testing.expectEqual(0.5, world.getComponent(floor, components.MaterialComponent).?.alpha);
}

test "another program on the card makes most pictures slower and changes no answer" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const floor = try fixture.spawn("Floor", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"white\"},\"Material\":{\"base_color_texture\":\"assets/noise.png\"}}");
    const lamp = try fixture.spawn("Lamp", "{\"Transform\":{},\"Light\":{\"kind\":\"point\",\"cast_shadows\":true}}");
    // Four pictures of five take a millisecond or two longer.
    fixture.card.others_ns = &.{ 0, 1_900_000, 1_100_000, 2_300_000, 1_400_000 };
    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const stage = frame_trial.Stage{ .session = fixture.session, .renderer = fixture.card.renderer(), .width = 64, .height = 64 };
    var suspects = [_]frame_trial.Suspect{ .{ .kind = .texture, .members = &.{floor} }, .{ .kind = .light, .members = &.{lamp} } };
    try frame_trial.measure(scratch.allocator(), &stage, &suspects);
    try testing.expectApproxEqAbs(msOf(fixture_mod.picture_ns), suspects[0].ms, 0.001);
    try testing.expectApproxEqAbs(msOf(6 * fixture_mod.shadow_ns + fixture_mod.shine_ns), suspects[1].ms, 0.001);
}

test "a busy card is asked again until two pictures agree, a quiet one three times" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const floor = try fixture.spawn("Floor", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"white\"},\"Material\":{\"base_color_texture\":\"assets/noise.png\"}}");
    const crate = try fixture.spawn("Crate", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"gold\"}}");
    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const stage = frame_trial.Stage{ .session = fixture.session, .renderer = fixture.card.renderer(), .width = 64, .height = 64 };
    var suspects = [_]frame_trial.Suspect{ .{ .kind = .texture, .members = &.{floor} }, .{ .kind = .model, .members = &.{crate} } };
    try frame_trial.measure(scratch.allocator(), &stage, &suspects);
    // Three rounds of three pictures, each drawn twice.
    try testing.expectEqual(3 * 3 * 2, fixture.card.pictures);

    // One picture of eleven is the card's own, and the other ten say ten
    // different things: seven rounds never see it for the whole scene.
    fixture.card.pictures = 0;
    fixture.card.others_ns = &.{ 0, 1_100_000, 3_900_000, 1_500_000, 4_700_000, 1_900_000, 2_300_000, 4_300_000, 2_700_000, 3_500_000, 3_100_000 };
    suspects[0].ms = 0;
    suspects[1].ms = 0;
    try frame_trial.measure(scratch.allocator(), &stage, &suspects);
    try testing.expectApproxEqAbs(msOf(fixture_mod.picture_ns), suspects[0].ms, 0.001);
    try testing.expectApproxEqAbs(msOf(fixture_mod.model_ns), suspects[1].ms, 0.001);
}

test "a frame trial takes the picture off a material file, and leaves no Material behind" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.write("assets/materials/wet.json", "{\"base_color_texture\":\"assets/noise.png\",\"roughness\":0.2}");
    const wall = try fixture.spawn("Wall", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"assets/materials/wet.json\"}}");
    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const stage = frame_trial.Stage{ .session = fixture.session, .renderer = fixture.card.renderer(), .width = 64, .height = 64 };
    var suspects = [_]frame_trial.Suspect{.{ .kind = .texture, .members = &.{wall} }};
    fixture.card.watch = wall;
    try frame_trial.measure(scratch.allocator(), &stage, &suspects);
    // It was drawn with the file's own numbers and without its picture.
    try testing.expectEqual(0.2, fixture.card.watched.?.roughness);
    try testing.expectEqual(0, fixture.card.watched.?.base_color_texture_len);
    try testing.expect(fixture.session.world.getComponent(wall, components.MaterialComponent) == null);
}
