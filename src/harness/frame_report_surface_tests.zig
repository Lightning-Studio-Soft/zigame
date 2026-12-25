//! What the frame report says of a surface that is more than its maps, of the
//! decals on it and of what comes in from the disk, on numbers made up for each
//! case (docs/TESTING.md → "Why is it slow?"). Games slowed by each of them on
//! purpose are in `ops/culprit_surface_tests.zig`.
const std = @import("std");
const report = @import("frame_report.zig");
const words = @import("frame_report_words.zig");
const parts = @import("parts.zig");
const perf = @import("perf.zig");
const advice_names = @import("advice_names_tests.zig");

const testing = std.testing;
const mb = 1024 * 1024;

fn expectFirst(kind: report.Kind, ms: f64, what: []const u8, next: []const u8, facts: *const report.Facts) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try report.judge(arena_state.allocator(), facts);
    const first = &found.findings[0];
    try testing.expectEqualStrings(what, first.what);
    try testing.expectEqualStrings(next, first.next);
    try advice_names.expectKnown(next);
    try testing.expectEqual(kind, first.kind);
    try testing.expectEqual(ms, first.ms);
}

/// Slow on the graphics card, in a run of the game.
fn slow(drawn: []const report.Drawn) report.Facts {
    return .{ .budget_ms = 4, .gpu_ms = 24, .drawn = drawn, .stretch = .{ .first = 0, .last = 59, .of = 60 } };
}

const road = report.Drawn{
    .who = .{ .entity = 4, .name = "Road" },
    .mesh = "plane",
    .material = "white",
    .texture = "assets/road.png",
    .triangles = 2,
    .pixels = 900_000,
    .ms = 12,
    .how = .without,
    .material_ms = 11,
    .texture_ms = 9,
};

test "frame report: the depth in a surface is named before the picture on it, with what makes it less" {
    var deep = road;
    deep.deep = true;
    deep.depth_ms = 7.5;
    const what = "The depth in the surface of Road takes 7.5 ms of the GPU a frame: each pixel follows its ray through the heights, step by step.";
    const fewer = ": its pixels then take fewer steps through the heights, and with `depth_shadow` 0 none for each light.";
    try expectFirst(.depth, 7.5, what, "Lower `depth` on the Material of Road" ++ fewer, &slow(&.{deep}));

    // Many of one look, which is in a file: the file is where to change it.
    deep.who.copies = 40;
    deep.material = "assets/materials/road.json";
    deep.of_file = true;
    try expectFirst(
        .depth,
        7.5,
        "The depth in the surface of the 40 copies of Road takes 7.5 ms of the GPU a frame: each pixel follows its ray through the heights, step by step.",
        "Lower `depth` in assets/materials/road.json" ++ fewer,
        &slow(&.{deep}),
    );

    // Less than half of the road's time: the picture is what it goes to.
    deep.depth_ms = 5;
    try expectFirst(
        .texture,
        9,
        "The texture assets/road.png on the 40 copies of Road takes 9.0 ms of the GPU a frame.",
        "Make assets/road.png smaller, or wear a plain colour where it does not show.",
        &slow(&.{deep}),
    );
}

test "frame report: what wears a surface is named, and the dearer of it and the depth" {
    var worn = road;
    worn.worn = true;
    worn.wear_ms = 6.5;
    const what = "The SurfaceWear on Road takes 6.5 ms of the GPU a frame: where it gathers is worked out for each pixel, however little there is of it.";
    const next = "Take the SurfaceWear off Road where it hardly shows, and paint what never changes into its textures.";
    try expectFirst(.wear, 6.5, what, next, &slow(&.{worn}));
    worn.deep = true;
    worn.depth_ms = 6.4;
    try expectFirst(.wear, 6.5, what, next, &slow(&.{worn}));
    worn.depth_ms = 6.6;
    worn.wear_ms = 6.4;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var found = try report.judge(arena_state.allocator(), &slow(&.{worn}));
    try testing.expectEqual(report.Kind.depth, found.findings[0].kind);
    try testing.expectEqual(4, found.findings[0].entity);
    // Each goes without the other, and has its own next step.
    try testing.expectEqual(report.Kind.wear, found.findings[1].kind);
    try testing.expectEqual(6.4, found.findings[1].ms);
    try testing.expectEqualStrings(next, found.findings[1].next);

    // Neither is half of it, and both are most of it.
    worn.depth_ms = 4;
    worn.wear_ms = 3.5;
    found = try report.judge(arena_state.allocator(), &slow(&.{worn}));
    try testing.expectEqual(report.Kind.depth, found.findings[0].kind);
    try testing.expectEqual(report.Kind.wear, found.findings[1].kind);
    // A little of one is no cost of its own.
    worn.depth_ms = 6;
    worn.wear_ms = 2;
    found = try report.judge(arena_state.allocator(), &slow(&.{worn}));
    try testing.expectEqual(report.Kind.depth, found.findings[0].kind);
    for (found.findings) |*finding| try testing.expect(finding.kind != .wear);
}

test "frame report: where the depth is most of what a material costs, it is named and not the material" {
    var deep = road;
    deep.texture_ms = 0;
    deep.deep = true;
    // Each was timed by itself: one a little over half of the road's time, one
    // a little under it.
    deep.material_ms = 6.1;
    deep.depth_ms = 5.9;
    try expectFirst(
        .depth,
        5.9,
        "The depth in the surface of Road takes 5.9 ms of the GPU a frame: each pixel follows its ray through the heights, step by step.",
        "Lower `depth` on the Material of Road: its pixels then take fewer steps through the heights, and with `depth_shadow` 0 none for each light.",
        &slow(&.{deep}),
    );
    deep.depth_ms = 3;
    try expectFirst(
        .material,
        6.1,
        "The material of Road takes 6.1 ms of the GPU a frame: with a plain one the picture is that much quicker.",
        "Give Road a plainer Material: fewer textures, no `depth`, no `transmission` or `clearcoat`.",
        &slow(&.{deep}),
    );
}

test "frame report: a shadow with nothing in it names nobody, and is to be turned off" {
    var facts = slow(&.{});
    var sun = report.Light{ .who = .{ .entity = 7, .name = "Sun" }, .kind = .sun, .ms = 5, .how = .without, .shadow_ms = 5, .shadow_pictures = 1 };
    facts.lights = &.{sun};
    try expectFirst(
        .light,
        5,
        "The light Sun takes 5.0 ms of the GPU a frame: its shadow is drawn again every frame, 1 picture with nothing in it.",
        "Turn `cast_shadows` off on Sun's Light: nothing near it casts a shadow.",
        &facts,
    );
    sun.who = .{ .entity = 7, .name = "Lamp", .copies = 3 };
    sun.kind = .point;
    sun.shadow_pictures = 18;
    facts.lights = &.{sun};
    try expectFirst(
        .light,
        5,
        "The 3 lights named Lamp take 5.0 ms of the GPU a frame: their shadows are drawn again every frame, 18 pictures with nothing in them.",
        "Turn `cast_shadows` off on the Lights named Lamp: nothing near them casts a shadow.",
        &facts,
    );
}

test "frame report: a plainer material is told to have no depth where it has some" {
    var deep = road;
    deep.texture_ms = 1;
    deep.deep = true;
    deep.depth_ms = 2;
    const what = "The material of Road takes 11.0 ms of the GPU a frame: with a plain one the picture is that much quicker.";
    try expectFirst(.material, 11, what, "Give Road a plainer Material: fewer textures, no `depth`, no `transmission` or `clearcoat`.", &slow(&.{deep}));
    deep.deep = false;
    try expectFirst(.material, 11, what, "Give Road a plainer Material: fewer textures, no `shader`, no `transmission` or `clearcoat`.", &slow(&.{deep}));
}

test "frame report: a ground is told apart from the depth in it and from what wears it" {
    var land = report.Drawn{ .who = .{ .entity = 1, .name = "Land" }, .sort = .terrain, .triangles = 90_000, .ms = 12, .how = .share, .worn = true, .wear_ms = 8 };
    try expectFirst(
        .wear,
        8,
        "The SurfaceWear on Land takes 8.0 ms of the GPU a frame: where it gathers is worked out for each pixel, however little there is of it.",
        "Take the SurfaceWear off Land where it hardly shows, and paint what never changes into its textures.",
        &slow(&.{land}),
    );
    land.wear_ms = 3;
    try expectFirst(
        .ground,
        12,
        "The ground of Land takes about 12.0 ms of the GPU a frame: 90,000 triangles.",
        "Lower `resolution` on the Terrain of Land, or give it a plainer material.",
        &slow(&.{land}),
    );
}

test "frame report: as a game plays, whoever has more than maps on it is asked about in a run" {
    var facts = slow(&.{});
    facts.stretch = null;
    var shown = road;
    shown.how = .share;
    shown.material_ms = 0;
    shown.texture_ms = 0;
    const by_pixels = "It is the pixels Road covers, not its triangles: let fewer lights reach it, or show less of it at once.";
    const ask = "Ask for a run (`zigame perf <dir> --frames 120`, or `get_perf` with `frames`): it says how much of that is ";
    for ([_][2]bool{ .{ false, false }, .{ true, false }, .{ false, true }, .{ true, true } }, [_][]const u8{
        by_pixels,
        ask ++ "the `depth` in its Material.",
        ask ++ "its SurfaceWear.",
        ask ++ "the `depth` in its Material and its SurfaceWear.",
    }) |has, next| {
        shown.deep, shown.worn = has;
        facts.drawn = &.{shown};
        try expectFirst(.mesh, 12, "Road takes about 12.0 ms of the GPU a frame: 2 triangles of plane.", next, &facts);
    }
    // The run said how much: it is the pixels then.
    facts.stretch = .{ .first = 0, .last = 59, .of = 60 };
    try expectFirst(.mesh, 12, "Road takes about 12.0 ms of the GPU a frame: 2 triangles of plane.", by_pixels, &facts);
    // A ground of many triangles is asked about too.
    facts.stretch = null;
    facts.drawn = &.{.{ .who = .{ .entity = 1, .name = "Land" }, .sort = .terrain, .triangles = 90_000, .ms = 12, .how = .share, .deep = true }};
    try expectFirst(.ground, 12, "The ground of Land takes about 12.0 ms of the GPU a frame: 90,000 triangles.", ask ++ "the `depth` in its Material.", &facts);
}

test "frame report: a texture says how much of it is on the graphics card" {
    var facts = slow(&.{road});
    facts.textures = &.{.{ .path = "assets/road.png", .width = 8192, .height = 4096, .here = .{ 2048, 1024 }, .bytes = 2 * mb, .mipmaps = true }};
    const next = "Make assets/road.png smaller, or wear a plain colour where it does not show.";
    try expectFirst(.texture, 9, "The texture assets/road.png on Road takes 9.0 ms of the GPU a frame: 2048 x 1024 of its 8192 x 4096 pixels.", next, &facts);
    facts.textures = &.{.{ .path = "assets/road.png", .width = 8192, .height = 4096, .bytes = 32 * mb, .mipmaps = true }};
    try expectFirst(.texture, 9, "The texture assets/road.png on Road takes 9.0 ms of the GPU a frame: 8192 x 4096 pixels.", next, &facts);
}

test "frame report: Decals are named with what they cover, and whether the light falls on them" {
    const pixels = 1280 * 720;
    var facts = slow(&.{});
    facts.width = 1280;
    facts.height = 720;
    facts.passes = &.{.{ .name = "decals", .ms = 20 }};
    const puddles = report.Decals{ .who = .{ .entity = 9, .name = "Puddle", .copies = 40 }, .lit = 40, .pixels = 3 * pixels, .ms = 18, .how = .share };
    const stains = report.Decals{ .who = .{ .entity = 60, .name = "Stain", .copies = 6 }, .lit = 2, .pixels = pixels / 10, .ms = 2, .how = .share };
    facts.decals = &.{ puddles, stains };
    try expectFirst(
        .decals,
        18,
        "The 40 Decals of Puddle take about 18.0 ms of the GPU a frame: they cover the picture 3.0 times over.",
        "Have fewer of the Decals of Puddle over each other, or turn their `lit` off where it hardly shows: every light is worked out again for each pixel of each one.",
        &facts,
    );
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const found = try report.judge(arena_state.allocator(), &facts);
    // Those of a name answer for the pass, and are its rows.
    for (found.findings) |*finding| try testing.expect(finding.kind != .pass);
    // Between them stands that the whole scene could be drawn with fewer pixels.
    try testing.expectEqual(report.Kind.resolution, found.findings[1].kind);
    try testing.expectEqualStrings("The 6 Decals of Stain take about 2.0 ms of the GPU a frame: they cover 10% of the picture.", found.findings[2].what);
    const rows = found.passes[0].rows;
    try testing.expectEqualStrings("Puddle x 40", rows[0].name);
    try testing.expectEqualStrings("lit", rows[0].note);
    try testing.expectEqualStrings("Stain x 6", rows[1].name);
    try testing.expectEqualStrings("2 of them lit", rows[1].note);

    var plain = puddles;
    plain.lit = 0;
    facts.decals = &.{plain};
    try expectFirst(
        .decals,
        18,
        "The 40 Decals of Puddle take about 18.0 ms of the GPU a frame: they cover the picture 3.0 times over.",
        "Have fewer of the Decals of Puddle over each other, or set their `fade_distance`, so that those far away are gone.",
        &facts,
    );
    plain = .{ .who = .{ .entity = 9, .name = "Scorch" }, .pixels = pixels * 2 / 5, .ms = 20, .how = .timed };
    facts.decals = &.{plain};
    const what = "The Decal Scorch takes 20.0 ms of the GPU a frame: it covers 40% of the picture.";
    try expectFirst(.decals, 20, what, "Make `size` smaller on the Decal Scorch: each pixel its box covers is worked out.", &facts);
    plain.lit = 1;
    facts.decals = &.{plain};
    try expectFirst(.decals, 20, what, "Turn `lit` off on the Decal Scorch, or make its `size` smaller: every light is worked out again for each pixel it covers.", &facts);

    // Nobody in the picture answers for them.
    facts.decals = &.{};
    try expectFirst(.pass, 20, "Drawing the decals takes 20.0 ms of the GPU a frame.", "Have fewer Decals, and smaller ones.", &facts);
}

test "frame report: what is drawn a second time under Decals is told as that, with who asked for it" {
    var facts = slow(&.{});
    facts.passes = &.{.{ .name = words.under_decals, .ms = 14 }};
    facts.under_decals = 2_400_000;
    const what = "Finding out what lies under the decals takes 14.0 ms of the GPU a frame: 2,400,000 triangles are drawn a second time for it.";
    const puddles = report.Decals{ .who = .{ .entity = 9, .name = "Puddle", .copies = 40 }, .lit = 3 };
    const wounds = report.Decals{ .who = .{ .entity = 60, .name = "Wound" }, .only_parent = 1 };
    const signs = report.Decals{ .who = .{ .entity = 70, .name = "Sign" }, .lit = 1, .only_parent = 1 };
    const plain = report.Decals{ .who = .{ .entity = 80, .name = "Stain", .copies = 9 } };
    facts.decals = &.{ signs, plain, wounds, puddles };
    try expectFirst(.decals, 14, what, "Turn `lit` off on the Decals of Puddle where it hardly shows: whatever lies under a lit Decal is drawn a second time.", &facts);
    facts.decals = &.{ plain, wounds };
    try expectFirst(.decals, 14, what, "Turn `only_parent` off on the Decal Wound where nothing else comes into the box: for it, whatever lies under a Decal is drawn a second time.", &facts);
    facts.decals = &.{plain};
    try expectFirst(.decals, 14, what, "Keep Decals off what has `depth` in its surface or `receive_decals` off, or give that fewer triangles: it is drawn a second time.", &facts);
    // As a part of a sentence, for a frame that stood out.
    try testing.expectEqualStrings("what lies under the decals", try words.passName(testing.allocator, words.under_decals));
    try testing.expectEqualStrings("the decals", try words.passName(testing.allocator, "decals"));
}

test "frame report: what has a name of its own is not counted for the models it goes with" {
    for ([_][]const u8{ "main", "translucent", "scene_behind", "outlines", "sprites" }) |pass| {
        errdefer std.debug.print("{s} is a model's, and lit\n", .{pass});
        try testing.expect(!words.hasOwnName(pass) and words.isLit(pass));
    }
    for ([_][]const u8{ "sun_shadow", "point_shadow", "particles", "effects", "decals" }) |pass| {
        errdefer std.debug.print("{s} has a name of its own, and is lit\n", .{pass});
        try testing.expect(words.hasOwnName(pass) and words.isLit(pass));
    }
    for ([_][]const u8{ words.under_decals, "velocity", "reflections", "ssao", "bloom_down0" }) |pass| {
        errdefer std.debug.print("{s} has a name of its own, and takes as long in the dark\n", .{pass});
        try testing.expect(words.hasOwnName(pass) and !words.isLit(pass));
    }
}

test "frame report: textures that come in say how many, and what to do when there is no room for them" {
    var facts = report.Facts{ .budget_ms = 4, .draw_ms = 9 };
    const start = "Bringing in textures and models takes 9.0 ms of the CPU a frame";
    const smaller = "Make the largest textures and models smaller (`zigame perf --memory` names them): each is sent to the graphics card as the camera comes near.";
    var use = perf.TextureUse{ .streaming = true, .budget_bytes = 512 * mb, .streamed = 40, .fixed_bytes = 100 * mb, .wanted_bytes = 300 * mb };
    var part = [_]report.Part{.{ .kind = .loading, .ms = 9, .textures = use }};
    facts.parts = &part;
    try expectFirst(.loading, 9, start ++ ".", smaller, &facts);
    use.loading = 1;
    use.loading_bytes = 20 * mb;
    part[0].textures = use;
    try expectFirst(.loading, 9, start ++ ": 1 texture is on the way, 20 MB.", smaller, &facts);
    use.loading = 3;
    use.loading_bytes = 48 * mb;
    part[0].textures = use;
    try expectFirst(.loading, 9, start ++ ": 3 textures are on the way, 48 MB.", smaller, &facts);

    use.wanted_bytes = 700 * mb;
    part[0].textures = use;
    try expectFirst(
        .loading,
        9,
        start ++ ": the scene asks for 800 MB of textures and their budget is 512 MB, so they come and go.",
        "Raise `rendering.textures.budget_mb` in project.json (512 now) if the graphics card has the room, or make the textures smaller: what has no room is read again when the camera comes back to it.",
        &facts,
    );
    use.streaming = false;
    part[0].textures = use;
    try expectFirst(
        .loading,
        9,
        start ++ ": 3 textures are on the way, 48 MB.",
        "Turn `rendering.textures.streaming` on in project.json: a texture then comes in level by level, and no larger than the picture shows it.",
        &facts,
    );
    // A host that says nothing of its textures.
    part[0].textures = null;
    try expectFirst(.loading, 9, start ++ ".", smaller, &facts);
    try testing.expectEqual(.render, parts.Kind.loading.system());
}

test "the budget of textures is full once the draws ask for more than is left of it" {
    var use = perf.TextureUse{ .streaming = true, .streamed = 3, .budget_bytes = 100, .fixed_bytes = 40, .wanted_bytes = 60 };
    try testing.expect(!use.isFull());
    use.wanted_bytes = 61;
    try testing.expect(use.isFull());
    // Without streaming nothing goes, and with nothing streamed neither.
    use.streaming = false;
    try testing.expect(!use.isFull());
    use.streaming = true;
    use.streamed = 0;
    try testing.expect(!use.isFull());
}
