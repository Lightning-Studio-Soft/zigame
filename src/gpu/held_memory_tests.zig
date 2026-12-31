//! What the card holds, by file and by use: every texture and buffer the
//! renderer made is in the list once, and the sizes are the ones it counts
//! itself.
const std = @import("std");
const wgpu = @import("wgpu");
const headless = @import("headless.zig");
const hud_dvui = @import("hud_dvui.zig");
const held_memory = @import("held_memory.zig");
const streamed_yard = @import("texture_stream_render_tests.zig");
const texture_stream = @import("texture_stream.zig");
const fixtures = @import("../assets/fixtures.zig");
const cooked = @import("../assets/cooked.zig");
const mip_chain = @import("../assets/mip_chain.zig");
const texture_mod = @import("../assets/texture.zig");
const color_vision = @import("../runtime/color_vision.zig");
const report = @import("../harness/memory_report.zig");
const components = @import("../components/mod.zig");
const download_check = @import("../project/download_check.zig");
const world_renderer = @import("world_renderer.zig");
const measured_scene = @import("measured_scene_fixture.zig");
const Scene = measured_scene.Scene;
const ColorTarget = world_renderer.ColorTarget;
const WorldRenderer = world_renderer.WorldRenderer;
const Yard = streamed_yard.Yard;

const testing = std.testing;
const allocator = std.testing.allocator;
const Held = report.Held;

const width = 320;
const height = 180;

fn find(held: []const Held, kind: report.Kind, name: []const u8) !*const Held {
    for (held) |*one| if (one.kind == kind and std.mem.eql(u8, one.name, name)) return one;
    std.debug.print("no {t} row called \"{s}\" among:\n", .{ kind, name });
    for (held) |*one| std.debug.print("  {t} \"{s}\" {d}\n", .{ one.kind, one.name, one.room.card });
    return error.NoSuchRow;
}

/// How a game is drawn, and what is held for it.
const Case = struct {
    /// The project's settings from here on. Null: as they were.
    rendering: ?[]const u8 = null,
    /// Who is drawn for, in turn.
    turns: []const enum { measured, window },
    /// Whether its scene has half the picture's width and height.
    half: bool = true,
    /// Rows it has, and rows it has not.
    has: []const []const u8,
    has_not: []const []const u8 = &.{},
};

const rebuilt_rows = [_][]const u8{ "the scene at its own resolution", "the frames a picture is rebuilt from", "the picture at its full size", "where glass and particles changed the picture", "how fast each pixel moves", "where everything was a frame ago" };

const cases = [_]Case{
    .{ .turns = &.{.measured}, .half = false, .has = &.{"how fast each pixel moves"}, .has_not = &.{ rebuilt_rows[0], rebuilt_rows[1], rebuilt_rows[2], rebuilt_rows[3], "what the window goes on from" } },
    .{ .rendering = "{\"resolution\":{\"scale\":0.5}}", .turns = &.{.measured}, .has = &rebuilt_rows },
    // A run measured in the editor, between two of the pane's own frames.
    .{ .turns = &.{ .window, .measured }, .has = &(rebuilt_rows ++ [_][]const u8{"what the window goes on from"}) },
    .{ .turns = &.{.window}, .has = &rebuilt_rows, .has_not = &.{"what the window goes on from"} },
    .{ .rendering = "{\"resolution\":{\"scale\":0.5,\"upscaler\":\"spatial\"}}", .turns = &.{.window}, .has = &.{ rebuilt_rows[0], rebuilt_rows[2], rebuilt_rows[4], rebuilt_rows[5] }, .has_not = &.{rebuilt_rows[1]} },
    // Without the block again, and nothing as large as a picture is kept for it.
    .{ .rendering = "{\"resolution\":null}", .turns = &.{.window}, .half = false, .has = &.{"how fast each pixel moves"}, .has_not = &.{ rebuilt_rows[0], rebuilt_rows[1], rebuilt_rows[2] } },
};

fn expectAll(before: headless.Census, after: headless.Census, list: anytype) !void {
    const textures = after.textures - before.textures;
    const buffers = after.buffers - before.buffers;
    if (textures != list.textures or buffers != list.buffers) {
        std.debug.print(
            "the renderer has {d} textures and {d} buffers, and the list has {d} and {d}: a part that keeps one is not named in gpu/held_memory.zig (`parts`, or `grounds` for what is made for an entity)\n",
            .{ textures, buffers, list.textures, list.buffers },
        );
        for (list.held.items) |*held| std.debug.print("  {t} \"{s}\" {d} bytes\n", .{ held.kind, held.name, held.room.card });
        return error.NotInTheList;
    }
    testing.expectEqual(0, list.unknown) catch |err| {
        std.debug.print("{d} textures have a format that gpu/held_memory.zig doesn't know (`blockOf`): their bytes are a guess\n", .{list.unknown});
        return err;
    };
}

test "every texture and every buffer the renderer made is in the list, once" {
    const device = try headless.sharedDevice();
    // What a window shows its frames on is not the renderer's.
    var window: world_renderer.ColorTarget = try .create(device.device, width, height);
    defer window.deinit();
    const before = headless.census(device.instance);
    var scene: Scene = try .everything();
    defer scene.deinit();
    const renderer = scene.session.renderer.?;
    scene.renderer.world.views.shown = .hidden;
    // The crowd walks through the lights: their maps have what stands still a
    // second time, however little that is.
    scene.renderer.world.shadow_maps.worth_a_back = 1;
    for (0..6) |_| {
        try scene.session.ops().step(1);
        _ = try renderer.renderFrame(scene.session, width, height);
    }
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    for (&cases, 0..) |*case, number| {
        errdefer std.debug.print("in case {d}\n", .{number});
        if (case.rendering) |settings| try scene.session.ops().setRenderingSettings(settings);
        for (case.turns) |turn| for (0..3) |_| {
            try scene.session.ops().step(1);
            if (turn == .measured) {
                _ = try renderer.renderFrame(scene.session, width, height);
                continue;
            }
            const eye = world_renderer.gameCamera(&scene.session.world);
            try scene.renderer.world.renderWithSettings(&scene.session.world, eye.camera(), &window, scene.session.elapsed, scene.session.project.manifest().rendering orelse .{});
        };
        const drawn = &scene.renderer.world;
        try testing.expect(drawn.views.made.?.box_buffer != null);
        try testing.expect(drawn.pipeline.surfaced.made != null and drawn.decal_surface.?.instances != null);
        var morphs = drawn.morph_buffers.valueIterator();
        try testing.expect(morphs.next().?.rest != null);
        const list = try scene.renderer.heldMemory(arena.allocator(), &scene.session.world, &.{});
        try expectAll(before, headless.census(device.instance), &list);
        for ([_][]const u8{ "the ground of Hills", "the water of Lake", "the cloth of Flag", "the chunks of Moon", "the particles of Sparks", "the crowd of Swarm" }) |name| _ = try find(list.held.items, .models, name);
        for ([_][]const u8{ "the sun's shadows", "the lamps' shadows", "the shadows of what stands still, a second time", "what the kept shadows are drawn from", "screen effects", "reflections on wet and shiny things", "reflection probes", "the light that bounces", "what is behind glass", "the view of what a picture costs", "the picture as it is shown" }) |name| _ = try find(list.held.items, .picture, name);
        for ([_][]const u8{ "the particles of the effects", "the pictures of the effects", "what the effects draw into", "the live smoke and fire of the effects" }) |name| _ = try find(list.held.items, .picture, name);
        _ = try find(list.held.items, .textures, "assets/warm.cube");
        // Eight bytes for each pixel the scene is drawn with, and what is drawn
        // into them.
        const pixels: u64 = if (case.half) width / 2 * height / 2 else width * height;
        const under = try find(list.held.items, .picture, "the surfaces under lit decals");
        try testing.expectEqual(pixels * 8 + wgpu.wgpuBufferGetSize(drawn.decal_surface.?.instances), under.room.card);
        for (case.has) |name| _ = try find(list.held.items, .picture, name);
        for (case.has_not) |name| for (list.held.items) |*held| {
            errdefer std.debug.print("\"{s}\" has {d} bytes\n", .{ held.name, held.room.card });
            try testing.expect(!std.mem.eql(u8, held.name, name));
        };
        if (!case.half) continue;
        // A quarter of the pixels, in light and in depth, and one whole
        // picture of light, whoever drew it last.
        const scene_bytes = (try find(list.held.items, .picture, "the scene at its own resolution")).room.card;
        try testing.expectEqual(width / 2 * height / 2 * (8 + 4), scene_bytes);
        const whole_bytes = (try find(list.held.items, .picture, "the picture at its full size")).room.card;
        try testing.expectEqual(width * height * 8, whole_bytes);
        // The window's past is one row beside the measured picture's: two whole
        // pictures so far, and more for every drawn pixel.
        if (case.turns.len == 2) try testing.expect((try find(list.held.items, .picture, "what the window goes on from")).room.card > width * height * 8 * 2);
    }
}

test "a texture of every coding counts what its levels take" {
    const shared = try headless.sharedDevice();
    const blocks = wgpu.wgpuDeviceHasFeature(shared.device, wgpu.WGPUFeatureName_TextureCompressionBC) != 0;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    for (std.enums.values(mip_chain.Coding)) |coding| {
        if (coding != .rgba8 and !blocks) continue;
        errdefer std.debug.print("{t}\n", .{coding});
        // One list each: a texture can get the place of the one before.
        var list: held_memory.List = .init(arena.allocator());
        const levels = mip_chain.levelCount(64, 32);
        const handle = texture_mod.createTexture(shared.device, 64, 32, levels, .linear, coding);
        defer wgpu.wgpuTextureRelease(handle);
        const texture: texture_mod.Texture = .{ .texture = handle, .view = null, .width = 64, .height = 32, .space = .linear, .mip_levels = levels, .coding = coding };
        try list.use("a texture", handle);
        try testing.expectEqual(texture.byteCount(), list.held.items[list.held.items.len - 1].room.card);
    }
}

test "a texture counts what its format takes, and the list says of which it doesn't know that" {
    const shared = try headless.sharedDevice();
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    // Four numbers of 32 bits a pixel, as the picture of the light that has bounced has them. They counted for one.
    for ([_]struct { wgpu.WGPUTextureFormat, u64, usize }{ .{ wgpu.WGPUTextureFormat_RGBA32Uint, 16, 0 }, .{ wgpu.WGPUTextureFormat_RGBA32Float, 16, 0 }, .{ wgpu.WGPUTextureFormat_RG32Uint, 8, 0 }, .{ wgpu.WGPUTextureFormat_R32Uint, 4, 0 }, .{ wgpu.WGPUTextureFormat_RGBA16Uint, 4, 1 } }) |case| {
        errdefer std.debug.print("format {d}\n", .{case[0]});
        const handle = wgpu.wgpuDeviceCreateTexture(shared.device, &.{
            .nextInChain = null,
            .label = .{ .data = "counted", .length = 7 },
            .usage = wgpu.WGPUTextureUsage_TextureBinding,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = 30, .height = 20, .depthOrArrayLayers = 2 },
            .format = case[0],
            .mipLevelCount = 1,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        });
        defer wgpu.wgpuTextureRelease(handle);
        var list: held_memory.List = .init(arena.allocator());
        try list.use("a texture", handle);
        try testing.expectEqual(30 * 20 * 2 * case[1], list.held.items[0].room.card);
        try testing.expectEqual(case[2], list.unknown);
    }
}

/// What the levels of an uncompressed picture take from its `first` on.
fn bytesFrom(side: u64, first: usize) u64 {
    var total: u64 = 0;
    var level = side >> @intCast(first);
    while (level > 0) : (level /= 2) total += level * level * 4;
    return total;
}

/// Every streamed texture of `yard` is told by what is here of it. Why some of
/// them are not whole.
fn expectLevelsTold(yard: *Yard) !std.EnumSet(report.Part.Why) {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var list: held_memory.List = .init(arena.allocator());
    try held_memory.collect(&list, &yard.renderer, &yard.world, &.{});
    var why: std.EnumSet(report.Part.Why) = .empty;
    for (yard.renderer.assets.stream.?.records.items) |record| {
        errdefer std.debug.print("{s}\n", .{record.key});
        const texture = record.texture.?;
        const row = try find(list.held.items, .textures, record.key);
        try testing.expectEqual(bytesFrom(texture.width, texture.top), row.room.card);
        const about = &row.about.texture;
        try testing.expectEqual([2]u32{ texture.width, texture.height }, .{ about.width, about.height });
        try testing.expectEqual(texture.side(), about.here()[0]);
        try testing.expectEqual(texture.top == 0, about.part == null);
        if (about.part) |part| why.insert(part.why);
    }
    // And all of them together are what the renderer counts itself.
    var total: u64 = 0;
    for (list.held.items) |*held| total += if (held.kind == .textures) held.room.card else 0;
    try testing.expectEqual(yard.renderer.gpuMemory().textures, total);
    return why;
}

test "a streamed texture is told by the levels of it that are here, and by what keeps the rest away" {
    const shared = try headless.sharedDevice();
    var yard = try Yard.init();
    defer yard.deinit();
    errdefer streamed_yard.say(&yard.renderer.assets);
    var target = try ColorTarget.create(shared.device, yard.size[0], yard.size[1]);
    defer target.deinit();

    // Whole, its four pictures take 5.6 MB.
    yard.streamIn(64);
    try yard.frames(&target);
    try testing.expectEqual(@as(usize, 0), (try expectLevelsTold(&yard)).count());
    yard.streamIn(4);
    try yard.frames(&target);
    try testing.expect((try expectLevelsTold(&yard)).eql(.initOne(.budget)));
    // Right in front of the wall, whose two pictures have no room.
    yard.camera.pos = .{ -0.6, 1.4, -1.7, 0 };
    yard.streamIn(1);
    allocator.free(try yard.shot());
    try testing.expect((try expectLevelsTold(&yard)).contains(.blurred));
}

test "a download's budget counts a texture's file, however little of it the card holds" {
    var scene = try Scene.init();
    defer scene.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var folder = try std.Io.Dir.cwd().openDir(testing.io, scene.root, .{});
    defer folder.close(testing.io);
    try folder.createDirPath(testing.io, "assets");
    try streamed_yard.writePicture(folder, "wall", 1, false);
    const on_disk = (try folder.statFile(testing.io, "assets/wall.png", .{})).size;
    _ = try scene.spawn("Wall", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"white\"},\"Material\":{\"base_color_texture\":\"assets/wall.png\"}}");
    const session = scene.session;
    try session.ops().setPerfSettings("{\"download_budget_mb\":0.5}");

    // Its levels go to a file of the engine's own, as when a game was open once.
    {
        var first = WorldRenderer.init(allocator, scene.device.device, scene.device.queue);
        defer first.deinit();
        first.setAssetRoot(scene.root);
        first.assets.setTextures(.cook);
        var target = try ColorTarget.create(scene.device.device, width, height);
        defer target.deinit();
        const camera = world_renderer.gameCamera(&session.world);
        try first.render(&session.world, camera.camera(), &target, 0);
        try folder.access(testing.io, cooked.folder, .{});
    }
    const renderer = session.renderer.?;
    var on_card: [2]u64 = undefined;
    for ([_][]const u8{ "{\"textures\":{\"budget_mb\":2048}}", "{\"textures\":{\"budget_mb\":1}}" }, &on_card) |settings, *bytes| {
        try session.ops().setRenderingSettings(settings);
        // Each draw says what it needs before anything goes.
        for (0..2 * texture_stream.patience) |_| _ = try renderer.renderFrame(session, width, height);
        bytes.* = (try find(try renderer.describeMemory(arena, session, width, height), .textures, "assets/wall.png")).room.card;
        const reading = (try download_check.read(arena, &session.project)).?;
        // Twice as much as the budget, all but a little of it the one picture.
        try testing.expectEqualStrings("assets/wall.png", reading.files[0].path);
        try testing.expectEqual(on_disk, reading.files[0].bytes);
        try testing.expect(reading.over() and reading.bytes < on_disk + 64 * 1024);
        for (reading.files) |file| try testing.expect(!std.mem.startsWith(u8, file.path, ".zigame"));
    }
    // Whole, then without its largest level.
    try testing.expectEqual(bytesFrom(512, 0), on_card[0]);
    try testing.expectEqual(bytesFrom(512, 1), on_card[1]);
}

test "what a texture's next levels are uploaded to is on the list beside it" {
    const shared = try headless.sharedDevice();
    var target = try ColorTarget.create(shared.device, 400, 240);
    defer target.deinit();
    const before = headless.census(shared.instance);
    var yard = try Yard.init();
    defer yard.deinit();
    errdefer streamed_yard.say(&yard.renderer.assets);
    // Their levels are in files, as after an earlier run.
    yard.streamIn(64);
    allocator.free(try yard.shot());
    yard.renderer.setAssetLoading(.background);
    yard.renderer.assets.setTextures(.kept);
    yard.renderer.assets.clear();

    const Uploading = struct {
        fn of(assets: anytype) ?*const texture_stream.Streamed {
            const stream = assets.stream orelse return null;
            // One level a frame, so that a texture is there half way.
            stream.allowance = .{ .bytes = 1, .nanoseconds = null };
            for (stream.records.items) |record| if (record.arriving() != null) return record;
            return null;
        }
    };
    const record = for (0..4000) |_| {
        try yard.frame(&target);
        if (Uploading.of(&yard.renderer.assets)) |found| break found;
        try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    } else return error.NeverUploaded;
    // What was let go is gone once the card is done with it.
    for (0..2) |_| _ = wgpu.wgpuDevicePoll(shared.device, @intFromBool(true), null);

    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var list: held_memory.List = .init(arena.allocator());
    try held_memory.collect(&list, &yard.renderer, &yard.world, &.{});
    const after = headless.census(shared.instance);
    try testing.expectEqual([2]usize{ after.textures - before.textures, after.buffers - before.buffers }, .{ list.textures, list.buffers });
    const texture = record.texture.?;
    const row = try find(list.held.items, .textures, record.key);
    try testing.expectEqual(bytesFrom(texture.width, texture.top) + bytesFrom(texture.width, record.raise.?.to), row.room.card);
    try testing.expectEqual(report.Part.Why.coming, row.about.texture.part.?.why);
}

test "the maps of many lamps and the contact shadows are in the list too" {
    const device = try headless.sharedDevice();
    const before = headless.census(device.instance);
    var scene = try Scene.init();
    defer scene.deinit();
    _ = try scene.spawn("Crate", "{\"Transform\":{\"position\":[0,1,0]},\"MeshRenderer\":{\"mesh\":\"cube\"}}");
    _ = try scene.spawn("Lamp", "{\"Transform\":{\"position\":[0,3,0]},\"Light\":{\"kind\":\"point\",\"cast_shadows\":true}}");
    _ = try scene.spawn("Air", "{\"Environment\":{\"shadow_lights\":16,\"contact_shadows\":0.3}}");
    const renderer = scene.session.renderer.?;
    for (0..3) |_| _ = try renderer.renderFrame(scene.session, width, height);
    try testing.expect(scene.renderer.world.shadow_maps.atlas_active);
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const list = try scene.renderer.heldMemory(arena.allocator(), &scene.session.world, &.{});
    try expectAll(before, headless.census(device.instance), &list);
    _ = try find(list.held.items, .picture, "the numbers of the contact shadows");
    _ = try find(list.held.items, .picture, "the picture before its contact shadows");
}

test "what a game's own shader reads, the photos a player took and water one sees into are in the list too" {
    const device = try headless.sharedDevice();
    const before = headless.census(device.instance);
    var scene = try Scene.init();
    defer scene.deinit();
    try scene.write("assets/look.wgsl", "fn screen(in: Screen) -> vec3f { return in.color; }");
    const world = &scene.session.world;
    var look: components.PostProcess = .{ .shader_stage = .before_tonemap };
    look.setShader("assets/look.wgsl");
    try world.setComponent(world.entitiesWith(components.CameraComponent)[0], components.PostProcess, look);
    _ = try scene.spawn("Lake", "{\"Transform\":{\"position\":[0,0.2,0]},\"Water\":{\"resolution\":8,\"clarity\":2}}");
    for (0..2) |_| _ = scene.session.photos.album.keep(.{ .pixels = try std.heap.page_allocator.alloc(u8, 64 * 36 * 4), .width = 64, .height = 36 });
    const drawn = &scene.renderer.world;
    // As a window does before each of its frames.
    drawn.assets.showPhotos(&scene.session.photos.album);
    const renderer = scene.session.renderer.?;
    for (0..3) |_| _ = try renderer.renderFrame(scene.session, width, height);
    try testing.expect(drawn.pipeline.water.made != null);
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const list = try scene.renderer.heldMemory(arena.allocator(), world, &.{});
    try expectAll(before, headless.census(device.instance), &list);
    // Eight bytes a pixel before the tone curve, four in a photo.
    const read = try find(list.held.items, .picture, "the picture before the game's own shader");
    try testing.expectEqual(width * height * 8 + wgpu.wgpuBufferGetSize(drawn.screen_shaders.buffer), read.room.card);
    try testing.expectEqual(2 * 64 * 36 * 4, (try find(list.held.items, .picture, "the photos the player took")).room.card);
}

test "what a soft sun's shadows in blocks are made with is in the list too" {
    const device = try headless.sharedDevice();
    const before = headless.census(device.instance);
    var scene = try Scene.init();
    defer scene.deinit();
    _ = try scene.spawn("Crate", "{\"Transform\":{\"position\":[0,1,0]},\"MeshRenderer\":{\"mesh\":\"cube\"}}");
    // Only the first sun that casts has a map of its own, and this scene has one already.
    const world = &scene.session.world;
    const sun = for (world.entitiesWith(components.LightComponent)) |entity| {
        const light = world.getComponentMut(entity, components.LightComponent).?;
        if (light.kind == .directional and light.cast_shadows) break light;
    } else return error.NoSun;
    sun.shadow_softness = 1;
    const renderer = scene.session.renderer.?;
    // Also in so small a picture.
    scene.renderer.world.pipeline.sun_blocks.worth = std.math.maxInt(u64);
    for (0..3) |_| _ = try renderer.renderFrame(scene.session, width, height);
    try testing.expect(scene.renderer.world.pipeline.sun_blocks.made_blocks > 0);
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const list = try scene.renderer.heldMemory(arena.allocator(), world, &.{});
    try expectAll(before, headless.census(device.instance), &list);
    _ = try find(list.held.items, .picture, "the sun's shadows in blocks");
}

test "the 3D models on a screen, what draws them and a player's own colours are in the list too" {
    const device = try headless.sharedDevice();
    var window: ColorTarget = try .create(device.device, width, height);
    defer window.deinit();
    // A video driver that has no HUD draws no screens either.
    const overlay = hud_dvui.HudOverlay.create(allocator, device.device, device.queue, world_renderer.target_format, true) catch return error.SkipZigTest;
    overlay.destroy();
    const before = headless.census(device.instance);
    var scene = try Scene.init();
    defer scene.deinit();
    const crate = try fixtures.cubeGlb(allocator);
    defer allocator.free(crate);
    try scene.write("assets/crate.glb", crate);
    try scene.write("ui/shop.json", "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Shop\",\"components\":{\"Screen\":{\"pauses_world\":false}}},{\"id\":1,\"name\":\"Prize\",\"parent\":0,\"components\":{\"ModelView\":{\"model\":\"assets/crate.glb\",\"spin\":30,\"size\":[400,400]}}}]}");
    _ = try scene.spawn("Interface", "{\"Screens\":{\"screens\":[{\"name\":\"shop\",\"path\":\"ui/shop.json\",\"show_on_start\":true}]}}");
    try scene.session.startGame();
    const renderer = scene.session.renderer.?;
    for (0..3) |_| {
        try scene.session.ops().step(1);
        _ = try renderer.renderFrame(scene.session, width, height);
    }
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const screens = scene.renderer.overlay.?;
    var list = try scene.renderer.heldMemory(arena.allocator(), &scene.session.world, &.{});
    try expectAll(before, headless.census(device.instance), &list);
    // As a window does with each of its frames once the player has chosen it.
    screens.changeColors(window.view, width, height, &color_vision.correction(.deutan, 0.8));
    list = try scene.renderer.heldMemory(arena.allocator(), &scene.session.world, &.{});
    try expectAll(before, headless.census(device.instance), &list);
    const colors = try find(list.held.items, .picture, "the picture in the player's own colours");
    try testing.expectEqual(width * height * 4 + wgpu.wgpuBufferGetSize(screens.colors.?.uniforms), colors.room.card);
    _ = try find(list.held.items, .picture, "the 3D models on the screens");
    _ = try find(list.held.items, .picture, "what draws the 3D models on the screens");
    // The model itself is the game's own, and there once.
    _ = try find(list.held.items, .models, "assets/crate.glb");
}

test "a texture and a model are told by their file, with what the renderer counts for them" {
    var scene = try Scene.init();
    defer scene.deinit();
    const large = try measured_scene.checkered(256);
    defer allocator.free(large);
    try scene.write("assets/large.png", large);
    try scene.write("assets/large.png.import.json", "{\"mipmaps\": false, \"compress\": false}\n");
    const crate = try fixtures.cubeGlb(allocator);
    defer allocator.free(crate);
    try scene.write("assets/crate.glb", crate);
    _ = try scene.spawn("Wall", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"white\"},\"Material\":{\"base_color_texture\":\"assets/large.png\"}}");
    _ = try scene.spawn("Crate", "{\"Transform\":{\"position\":[1,1,0]},\"MeshRenderer\":{\"mesh\":\"assets/crate.glb\"}}");
    const renderer = scene.session.renderer.?;
    _ = try renderer.renderFrame(scene.session, width, height);

    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const held = try renderer.describeMemory(arena.allocator(), scene.session, width, height);
    const wall = try find(held, .textures, "assets/large.png");
    try testing.expectEqual(256 * 256 * 4, wall.room.card);
    try testing.expectEqual(256, wall.about.texture.width);
    try testing.expect(wall.about.texture.compress_off and !wall.about.texture.compressed);
    try testing.expect(wall.about.texture.drawn_px > 0);
    try testing.expectEqual(12, (try find(held, .models, "assets/crate.glb")).about.model.triangles);

    var textures: u64 = 0;
    var models: u64 = 0;
    for (held) |*one| switch (one.kind) {
        .textures => textures += one.room.card,
        .models => models += one.room.card,
        else => {},
    };
    const counted = scene.renderer.world.gpuMemory();
    try testing.expectEqual(counted.textures, textures);
    // The built-in shapes are the picture's here. The renderer's own count,
    // which the budget is held against, leaves out what an outline is drawn
    // from: 12 bytes for each corner of the box and of the plane.
    const outlines = (24 + 4) * @sizeOf([3]f32);
    try testing.expectEqual(counted.meshes + outlines, models + (try find(held, .picture, "the built-in shapes")).room.card);
}

test "the air and the full sky are in the list at every quality, and gone from it when they are off" {
    const device = try headless.sharedDevice();
    const before = headless.census(device.instance);
    var scene = try Scene.init();
    defer scene.deinit();
    const weather = try scene.weather();
    _ = try scene.spawn("Mirror", "{\"Transform\":{\"position\":[0,1,0]},\"ReflectionProbe\":{\"resolution\":32}}");
    const renderer = scene.session.renderer.?;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var fog_bytes: [3]u64 = undefined;
    const steps = [_]struct { bool, bool, usize }{ .{ true, true, 0 }, .{ true, true, 1 }, .{ true, true, 2 }, .{ true, false, 2 }, .{ false, true, 2 }, .{ false, false, 2 } };
    for (steps) |step| {
        const quality = ([_][]const u8{ "low", "medium", "high" })[step[2]];
        const environment = scene.session.world.getComponentMut(weather, components.Environment).?;
        environment.sky = .atmosphere;
        environment.air = step[0];
        environment.atmosphere_model = if (step[1]) .full else .simple;
        try scene.session.ops().setRenderingSettings(try std.fmt.allocPrint(arena.allocator(), "{{\"air_quality\":\"{s}\"}}", .{quality}));
        for (0..3) |_| _ = try renderer.renderFrame(scene.session, width, height);
        // The window's alone, where what was turned off is gone from the last
        // screenshot's and the mirror's as well; then with a new screenshot,
        // which has air of its own.
        for ([_]bool{ false, true }) |pictured| {
            if (pictured) allocator.free(try renderer.vtable.renderSession.?(renderer.ctx, allocator, scene.session, .game, width, height));
            const list = try scene.renderer.heldMemory(arena.allocator(), &scene.session.world, &.{});
            const after = headless.census(device.instance);
            try testing.expectEqual(after.textures - before.textures, list.textures);
            try testing.expectEqual(after.buffers - before.buffers, list.buffers);
            try testing.expectEqual(0, list.unknown);
            var fog: u64 = 0;
            var sky: u64 = 0;
            for (list.held.items) |*held| {
                if (std.mem.eql(u8, held.name, held_memory.air_row)) fog = held.room.card;
                if (std.mem.eql(u8, held.name, held_memory.full_sky_row)) sky = held.room.card;
            }
            std.debug.print("memory of the air at {s}, fog {}, full sky {}, a screenshot {}: {d} and {d} bytes\n", .{ quality, step[0], step[1], pictured, fog, sky });
            try testing.expectEqual(step[0], fog != 0);
            try testing.expectEqual(step[1], sky != 0);
            if (step[0] and step[1]) fog_bytes[step[2]] = fog;
        }
    }
    try testing.expect(fog_bytes[0] < fog_bytes[1] and fog_bytes[1] < fog_bytes[2]);
}

test "the clouds are in the list at every quality, a window's and a screenshot's, and gone from it when they are off" {
    const device = try headless.sharedDevice();
    const before = headless.census(device.instance);
    var scene = try Scene.init();
    defer scene.deinit();
    const weather = try scene.weather();
    _ = try scene.spawn("Mirror", "{\"Transform\":{\"position\":[0,1,0]},\"ReflectionProbe\":{\"resolution\":32}}");
    const renderer = scene.session.renderer.?;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var taken: [4]u64 = @splat(0);
    for ([_][]const u8{ "low", "medium", "high", "high" }, 0..) |quality, step| {
        const some = step < 3;
        try scene.session.world.setComponent(weather, components.Clouds, .{ .coverage = if (some) 0.5 else 0, .high_clouds = 0 });
        try scene.session.ops().setRenderingSettings(try std.fmt.allocPrint(arena.allocator(), "{{\"cloud_quality\":\"{s}\"}}", .{quality}));
        for (0..3) |_| _ = try renderer.renderFrame(scene.session, width, height);
        for ([_]bool{ false, true }) |pictured| {
            if (pictured) allocator.free(try renderer.vtable.renderSession.?(renderer.ctx, allocator, scene.session, .game, width, height));
            const list = try scene.renderer.heldMemory(arena.allocator(), &scene.session.world, &.{});
            const after = headless.census(device.instance);
            try testing.expectEqual(after.textures - before.textures, list.textures);
            try testing.expectEqual(after.buffers - before.buffers, list.buffers);
            try testing.expectEqual(0, list.unknown);
            var clouds: u64 = 0;
            for (list.held.items) |*held| {
                if (std.mem.eql(u8, held.name, held_memory.cloud_row)) clouds = held.room.card;
            }
            std.debug.print("memory of the clouds at {s}, some {}, a screenshot {}: {d} bytes\n", .{ quality, some, pictured, clouds });
            try testing.expectEqual(some, clouds != 0);
            if (!pictured) taken[step] = clouds;
        }
    }
    try testing.expect(taken[0] < taken[1] and taken[1] < taken[2]);
}

test "rain is in the list with its map from above, a window's and a screenshot's, and gone from it when it ends" {
    const device = try headless.sharedDevice();
    const before = headless.census(device.instance);
    var scene = try Scene.init();
    defer scene.deinit();
    const sky = try scene.weather();
    const renderer = scene.session.renderer.?;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    for ([_]bool{ true, false }) |some| {
        try scene.session.world.setComponent(sky, components.Weather, .{ .begun = true, .now_fall = .{ if (some) 1 else 0, 0, 0, 0 } });
        for (0..3) |_| _ = try renderer.renderFrame(scene.session, width, height);
        var alone: u64 = 0;
        for ([_]bool{ false, true }) |pictured| {
            if (pictured) allocator.free(try renderer.vtable.renderSession.?(renderer.ctx, allocator, scene.session, .game, width, height));
            const list = try scene.renderer.heldMemory(arena.allocator(), &scene.session.world, &.{});
            const after = headless.census(device.instance);
            try testing.expectEqual(after.textures - before.textures, list.textures);
            try testing.expectEqual(after.buffers - before.buffers, list.buffers);
            try testing.expectEqual(0, list.unknown);
            var rain: u64 = 0;
            for (list.held.items) |*held| {
                if (std.mem.eql(u8, held.name, held_memory.downfall_row)) rain = held.room.card;
            }
            errdefer std.debug.print("rain {}, a screenshot {}: {d} bytes\n", .{ some, pictured, rain });
            try testing.expectEqual(some, rain != 0);
            // A screenshot has a map of its own.
            if (pictured and some) try testing.expect(rain > alone);
            alone = rain;
        }
    }
}
