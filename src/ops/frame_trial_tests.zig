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
    _ = try fixture.spawn("Puddle", "{\"Transform\":{},\"Decal\":{\"lit\":true}}");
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
    // A model's shadow is the lamp's and not its own, and what is drawn of it a
    // second time is the puddle's.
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

test "a frame trial lays a surface flat and takes what wears it off, also what its parent has it wear" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const world = &session.world;
    const road = try fixture.spawn("Road", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"plane\"},\"Material\":{\"height_texture\":\"assets/noise.png\",\"depth\":0.1},\"SurfaceWear\":{\"dirt\":0.4}}");
    const street = try fixture.spawn("Street", "{\"Transform\":{},\"SurfaceWear\":{\"snow\":1}}");
    const house = try fixture.spawn("House", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\"}}");
    try world.setParent(house, street);
    const land = try fixture.spawn("Land", "{\"Transform\":{},\"Terrain\":{},\"Material\":{\"height_texture\":\"assets/noise.png\",\"depth\":0.2},\"SurfaceWear\":{\"moss\":0.3}}");
    const crate = try fixture.spawn("Crate", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\"},\"Material\":{}}");
    const before = session.stateDigest();

    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const stage = frame_trial.Stage{ .session = session, .renderer = fixture.card.renderer(), .width = 64, .height = 64 };
    var suspects = [_]frame_trial.Suspect{
        .{ .kind = .depth, .members = &.{road} },
        .{ .kind = .wear, .members = &.{road} },
        .{ .kind = .wear, .members = &.{ road, house } },
        .{ .kind = .depth, .members = &.{land} },
        .{ .kind = .wear, .members = &.{land} },
        .{ .kind = .depth, .members = &.{crate} },
        .{ .kind = .wear, .members = &.{crate} },
        .{ .kind = .wear, .members = &.{} },
        .{ .kind = .model, .members = &.{road} },
    };
    try frame_trial.measure(scratch.allocator(), &stage, &suspects);
    const depth_ms = msOf(fixture_mod.depth_ns);
    const wear_ms = msOf(fixture_mod.wear_ns);
    for ([_]f64{ depth_ms, wear_ms, 2 * wear_ms, depth_ms, wear_ms, 0, 0, 0, depth_ms + wear_ms + msOf(fixture_mod.model_ns) }, &suspects) |ms, *suspect| {
        errdefer std.debug.print("{t} of {d}\n", .{ suspect.kind, suspect.members.len });
        try testing.expectApproxEqAbs(ms, suspect.ms, 0.001);
    }
    // Three rounds of the eight that take something away, and four times
    // between them the whole picture, each drawn twice: one with nobody in it
    // takes none.
    try testing.expectEqual(3 * (8 + 4) * 2, fixture.card.pictures);

    try testing.expectEqual(before, session.stateDigest());
    try testing.expectEqual(0.1, world.getComponent(road, components.MaterialComponent).?.depth);
    try testing.expectEqual(0.4, world.getComponent(road, components.SurfaceWear).?.dirt);
    try testing.expectEqual(0.2, world.getComponent(land, components.MaterialComponent).?.depth);
    try testing.expectEqual(0.3, world.getComponent(land, components.SurfaceWear).?.moss);
    try testing.expectEqual(1, world.getComponent(street, components.SurfaceWear).?.snow);
    for ([_]u32{ house, crate }) |bare| try testing.expect(world.getComponent(bare, components.SurfaceWear) == null);
}

test "a frame trial leaves the heights where it takes the pictures off, and the pictures where the depth" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const file = "{\"base_color_texture\":\"assets/noise.png\",\"height_texture\":\"assets/heights.png\",\"detail_normal_texture\":\"assets/grain.png\",\"depth\":0.1}";
    try fixture.write("assets/materials/road.json", file);
    const names = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"assets/materials/road.json\"}}";
    const wears = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"plane\"},\"Material\":" ++ file ++ "}";
    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const stage = frame_trial.Stage{ .session = fixture.session, .renderer = fixture.card.renderer(), .width = 64, .height = 64 };
    const world = &fixture.session.world;
    const had = world.entitiesWith(components.MaterialComponent).len;
    for ([_][]const u8{ names, wears }) |json| {
        const road = try fixture.spawn("Road", json);
        fixture.card.watch = road;
        for ([_]frame_trial.Kind{ .depth, .texture }) |kind| {
            errdefer std.debug.print("{t} of {s}\n", .{ kind, json });
            var suspects = [_]frame_trial.Suspect{.{ .kind = kind, .members = &.{road} }};
            try frame_trial.measure(scratch.allocator(), &stage, &suspects);
            // As it was last drawn: without what was asked about.
            const drawn = &fixture.card.watched.?;
            try testing.expectEqualStrings("assets/heights.png", drawn.getHeightTexture());
            try testing.expectEqual(@as(f32, if (kind == .depth) 0 else 0.1), drawn.depth);
            for ([_][]const u8{ "assets/noise.png", "assets/grain.png" }, [_][]const u8{ drawn.getBaseColorTexture(), drawn.getDetailNormalTexture() }) |whole, seen| {
                try testing.expectEqualStrings(if (kind == .depth) whole else "", seen);
            }
        }
        // The one that names a file has no Material left behind, the other its own.
        const own = world.getComponent(road, components.MaterialComponent);
        try testing.expectEqual(json.ptr == wears, own != null);
        if (own) |material| {
            try testing.expectEqual(0.1, material.depth);
            try testing.expectEqualStrings("assets/noise.png", material.getBaseColorTexture());
        }
    }
    try testing.expectEqual(had + 1, world.entitiesWith(components.MaterialComponent).len);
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

test "what light that bounces learns while a thing is gone is not held against the thing" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    _ = try fixture.spawn("Floor", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"white\"}}");
    const crate = try fixture.spawn("Crate", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"gold\"}}");
    fixture.card.learns = .{ .models = 2, .ns = 5 * std.time.ns_per_ms };
    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const stage = frame_trial.Stage{ .session = fixture.session, .renderer = fixture.card.renderer(), .width = 64, .height = 64 };
    var suspects = [_]frame_trial.Suspect{.{ .kind = .model, .members = &.{crate} }};
    try frame_trial.measure(scratch.allocator(), &stage, &suspects);
    try testing.expectApproxEqAbs(msOf(fixture_mod.model_ns), suspects[0].ms, 0.001);
}

test "what another program costs a pass is laid on nobody who has no part in it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const lamp = try fixture.spawn("Lamp", "{\"Transform\":{},\"Light\":{\"kind\":\"point\",\"cast_shadows\":true}}");
    const crate = try fixture.spawn("Crate", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"gold\"}}");
    // Whenever everything is there, and never when something is taken away: the
    // whole picture is drawn twice before each of them, and they are drawn twice.
    fixture.card.others_ns = &.{ 0, 30 * std.time.ns_per_ms, 30 * std.time.ns_per_ms, 0 };
    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const stage = frame_trial.Stage{ .session = fixture.session, .renderer = fixture.card.renderer(), .width = 64, .height = 64 };
    for ([_][]const u8{ "decal_surface", "velocity", "ssao" }) |pass| {
        errdefer std.debug.print("held up in {s}\n", .{pass});
        fixture.card.others_in = pass;
        fixture.card.pictures = 0;
        var suspects = [_]frame_trial.Suspect{ .{ .kind = .light, .members = &.{lamp} }, .{ .kind = .model, .members = &.{crate} } };
        try frame_trial.measure(scratch.allocator(), &stage, &suspects);
        try testing.expectApproxEqAbs(msOf(6 * fixture_mod.shadow_ns + fixture_mod.shine_ns), suspects[0].ms, 0.001);
        try testing.expectApproxEqAbs(msOf(fixture_mod.model_ns), suspects[1].ms, 0.001);
    }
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
    // Three rounds of the two and of the whole picture before each, all drawn
    // twice.
    try testing.expectEqual(3 * (2 + 2) * 2, fixture.card.pictures);

    // One picture of eleven is the card's own, and the other ten say ten
    // different things: ten rounds never see it without the crate.
    fixture.card.pictures = 0;
    fixture.card.others_ns = &.{ 0, 1_100_000, 3_900_000, 1_500_000, 4_700_000, 1_900_000, 2_300_000, 4_300_000, 2_700_000, 3_500_000, 3_100_000 };
    suspects[0].ms = 0;
    suspects[1].ms = 0;
    try frame_trial.measure(scratch.allocator(), &stage, &suspects);
    try testing.expectApproxEqAbs(msOf(fixture_mod.picture_ns), suspects[0].ms, 0.001);
    try testing.expectApproxEqAbs(msOf(fixture_mod.model_ns), suspects[1].ms, 0.001);
}

test "on a busy computer, where there is time for a few pictures only, nothing looks dear that is not" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const lamp = try fixture.spawn("Lamp", "{\"Transform\":{},\"Light\":{\"kind\":\"point\",\"cast_shadows\":true}}");
    var crates: [5]u32 = undefined;
    for (&crates, 1..) |*crate, number| {
        var name: [16]u8 = undefined;
        crate.* = try fixture.spawn(try std.fmt.bufPrint(&name, "Crate {d}", .{number}), "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"gold\"}}");
    }
    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const stage = frame_trial.Stage{ .session = fixture.session, .renderer = fixture.card.renderer(), .width = 64, .height = 64 };
    const dearest = [2]f64{ msOf(6 * 5 * fixture_mod.shadow_ns + fixture_mod.shine_ns), msOf(fixture_mod.model_ns) };
    // A hundred computers. On each, one picture of three waits a tenth of a
    // second or more for something else: that is time for the fewest rounds.
    var random: std.Random.DefaultPrng = .init(70);
    var others: [997]u64 = undefined;
    fixture.card.others_ns = &others;
    var wrong: usize = 0;
    for (0..100) |_| {
        for (&others) |*ns| ns.* = if (random.random().uintLessThan(u8, 3) == 0) random.random().intRangeAtMost(u64, 100, 250) * std.time.ns_per_ms else 0;
        var suspects: [6]frame_trial.Suspect = undefined;
        suspects[0] = .{ .kind = .light, .members = &.{lamp} };
        for (suspects[1..], &crates) |*suspect, *crate| suspect.* = .{ .kind = .model, .members = crate[0..1] };
        try frame_trial.measure(scratch.allocator(), &stage, &suspects);
        for (&suspects, 0..) |*suspect, place| {
            if (suspect.ms <= dearest[@min(place, 1)] + 0.001) continue;
            wrong += 1;
            break;
        }
    }
    try testing.expectEqual(0, wrong);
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
