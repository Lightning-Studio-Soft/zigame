//! **The game window on every swapchain a surface may offer** — the Phase 15
//! Linux run's crash as a test (docs/RENDERING.md → "The swapchain").
//!
//! A packaged game on Linux under Xvfb with Mesa's Vulkan (llvmpipe) was
//! offered `[Bgra8UnormSrgb, Bgra8Unorm]`, logged "this surface offers no
//! RGBA8Unorm format", drew its RGBA8 world pipeline into the BGRA8 swapchain
//! anyway and aborted in wgpu validation (`panic in a function that cannot
//! unwind`). These tests drive the standalone's own frame — `drawFrame`: the
//! world, the HUD and the screens, then the present pass — into a texture of
//! each format standing in for the swapchain, on the headless device, inside a
//! wgpu error scope. ⚠ A scope does NOT turn a mismatched pass into a red
//! test: `wgpuCommandEncoderFinish` reports into it, but wgpu-native's
//! `wgpuQueueSubmit` of the rejected command buffer is fatal ("Error in
//! wgpuQueueSubmit: Validation Error", exit code 9) — which is why `drawFrame`
//! checks the frame's format before it draws. The platformer is drawn twice over: on its title screen (the
//! screens path) and playing past it (the world and its HUD).
const std = @import("std");
const wgpu = @import("wgpu");
const standalone = @import("standalone.zig");
const adapter_class = @import("../gpu/adapter_class.zig");
const first_use = @import("../gpu/first_use_render_tests.zig");
const headless = @import("../gpu/headless.zig");
const compute = @import("../gpu/compute.zig");
const components = @import("../components/mod.zig");
const pipeline_share = @import("../gpu/pipeline_share.zig");
const forward = @import("../gpu/forward_pipeline.zig");
const world_renderer = @import("../gpu/world_renderer.zig");
const surface_format = @import("../gpu/surface_format.zig");
const Live = @import("../net/live.zig").Live;
const NetSession = @import("../net/session.zig").NetSession;
const SimNetwork = @import("../net/sim_network.zig").SimNetwork;
const ops_mod = @import("../ops/ops.zig");
const World = @import("../ecs/world.zig").World;
const color_vision = @import("color_vision.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const ColorTarget = world_renderer.ColorTarget;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

const width: u32 = 480;
const height: u32 = 270;

/// The formats Mesa's Vulkan offered the Linux run's window, in its order.
const mesa_formats = [_]surface_format.Format{ surface_format.bgra8_unorm_srgb, surface_format.bgra8_unorm };

/// A throwaway platformer, started as `zigame run` starts it (title screen up).
const Game = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Game {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "platformer", "Tiny Hop", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        session.ui_width = width;
        session.ui_height = height;
        try session.startGame();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Game) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// Press Play on the title the way the window's loop would carry it.
    fn playPastTitle(self: *Game) !void {
        try self.session.ops().injectInput(.{ .kind = .action, .name = "ui_accept", .phase = .press, .frames = 1 });
        for (0..30) |_| {
            self.session.tick(Session.fixed_dt);
            _ = self.session.pump();
            if (self.session.play_state != .playing) self.session.resumeGameAfterLoad();
        }
        try expect(!self.session.screens.isShown("title"));
    }
};

/// A texture of `format` that plays the swapchain (the real one is
/// `RenderAttachment` only; `CopySrc` is what lets the test read it).
fn standIn(device: wgpu.WGPUDevice, format: wgpu.WGPUTextureFormat) !ColorTarget {
    const texture = wgpu.wgpuDeviceCreateTexture(device, &wgpu.WGPUTextureDescriptor{
        .nextInChain = null,
        .label = .{ .data = "swapchain_stand_in", .length = 18 },
        .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_CopySrc,
        .dimension = wgpu.WGPUTextureDimension_2D,
        .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
        .format = format,
        .mipLevelCount = 1,
        .sampleCount = 1,
        .viewFormatCount = 0,
        .viewFormats = null,
    }) orelse return error.TextureCreate;
    const view = wgpu.wgpuTextureCreateView(texture, null) orelse return error.TextureCreate;
    return .{ .texture = texture, .view = view, .width = width, .height = height };
}

/// What one route put on the "screen".
const Shown = struct {
    /// The stand-in's bytes, in ITS channel order.
    pixels: []u8,
    /// Validation errors the frames raised (the scope's first, so 0 or 1).
    errors: usize,
    /// Both frames were drawn (`drawFrame` refuses a frame whose format the
    /// world renderer's pipelines are not built for).
    drawn: bool,
};

/// The standalone's frame for a surface whose `plan` the device chose, into a
/// stand-in of the format it would configure — through `standalone.Graphics`,
/// what `runWindowed` draws with. One warm-up frame first, so lazily built GPU
/// state (sky maps, glyphs) is in place for the frame that is read.
fn show(device: *headless.HeadlessDevice, game: *Game, plan: surface_format.Plan) !Shown {
    var graphics = standalone.Graphics.init(allocator, device.device, device.queue, plan, game.root, &game.session.world, .{});
    defer graphics.deinit();
    // The HUD and the screens are half of what is compared; a machine that
    // could not make the overlay would compare only the world.
    try expect(graphics.overlay != null);
    var surface = try standIn(device.device, plan.surface_format);
    defer surface.deinit();

    const scope = compute.ErrorScope.push(device.device, device.instance);
    const warmed = standalone.drawFrame(game.session, &graphics, surface);
    const drawn = standalone.drawFrame(game.session, &graphics, surface);
    const errors = scope.pop();
    const pixels = try headless.readback(allocator, device.instance, device.device, device.queue, &surface);
    return .{ .pixels = pixels, .errors = errors, .drawn = warmed and drawn };
}

/// The largest per-channel difference between `expected` (RGBA) and `shown`,
/// reading `shown` as BGRA when `bgra`.
fn worstDifference(expected: []const u8, shown: []const u8, bgra: bool) u8 {
    const order = if (bgra) [4]usize{ 2, 1, 0, 3 } else [4]usize{ 0, 1, 2, 3 };
    var worst: u8 = 0;
    var index: usize = 0;
    while (index < expected.len) : (index += 4) {
        for (0..4) |channel| {
            const want = expected[index + channel];
            const have = shown[index + order[channel]];
            worst = @max(worst, if (want > have) want - have else have - want);
        }
    }
    return worst;
}

/// How many different colours a frame holds — a black or a single-colour
/// frame is not a picture, and two of them "match" for the wrong reason.
fn distinctColours(pixels: []const u8) usize {
    var seen = std.AutoHashMap(u32, void).init(allocator);
    defer seen.deinit();
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) {
        seen.put(std.mem.readInt(u32, pixels[index..][0..4], .little), {}) catch return 0;
    }
    return seen.count();
}

/// The frame on the route every machine with `RGBA8Unorm` takes (Windows):
/// the world renderer straight into the swapchain. What every other route
/// must reproduce.
fn reference(device: *headless.HeadlessDevice, game: *Game) ![]u8 {
    const plan = surface_format.choose(&.{ surface_format.rgba8_unorm, surface_format.bgra8_unorm }, &surface_format.world_direct);
    try std.testing.expectEqual(surface_format.Route.direct, plan.route);
    const direct = try show(device, game, plan);
    errdefer allocator.free(direct.pixels);
    try expect(direct.drawn);
    try std.testing.expectEqual(@as(usize, 0), direct.errors);
    const colours = distinctColours(direct.pixels);
    std.debug.print("reference frame: {d} distinct colours\n", .{colours});
    try expect(colours > 50);
    return direct.pixels;
}

test "a BGRA-only swapchain (Mesa's Vulkan) shows the same frame as an RGBA one, title screen and play" {
    const device = try headless.sharedDevice();
    var game = try Game.init();
    defer game.deinit();
    for (0..2) |stage| {
        if (stage == 1) try game.playPastTitle();
        const expected = try reference(device, &game);
        defer allocator.free(expected);

        // What `runWindowed` asks for on that surface.
        const plan = surface_format.choose(&mesa_formats, &surface_format.world_direct);
        const shown = try show(device, &game, plan);
        defer allocator.free(shown.pixels);
        // Before the fix the frame went straight into the BGRA8 swapchain:
        // "the RenderPass uses textures with formats [Some(Bgra8Unorm)] but
        // the RenderPipeline with 'main' label uses attachments with formats
        // [Some(Rgba8Unorm)]" — an abort at `wgpuQueueSubmit`, which no error
        // scope can hold. `drawFrame` now refuses such a frame (false here);
        // the fix is that it is never handed one.
        try expect(shown.drawn);
        try std.testing.expectEqual(@as(usize, 0), shown.errors);
        try std.testing.expectEqual(surface_format.bgra8_unorm, plan.surface_format);
        // The same bytes with red and blue swapped: nothing lost, nothing
        // re-encoded, the HUD and the screens included.
        try std.testing.expectEqual(@as(u8, 0), worstDifference(expected, shown.pixels, true));
    }
}

test "an sRGB-only swapchain shows the frame display-referred, not gamma'd twice" {
    const device = try headless.sharedDevice();
    var game = try Game.init();
    defer game.deinit();
    const expected = try reference(device, &game);
    defer allocator.free(expected);

    const plan = surface_format.choose(&.{surface_format.bgra8_unorm_srgb}, &surface_format.world_direct);
    try expect(plan.decode_srgb);
    const shown = try show(device, &game, plan);
    defer allocator.free(shown.pixels);
    try expect(shown.drawn);
    try std.testing.expectEqual(@as(usize, 0), shown.errors);
    // An sRGB swapchain's bytes ARE the encoded values the display shows.
    const worst = worstDifference(expected, shown.pixels, true);
    std.debug.print("sRGB-only swapchain: worst channel difference {d}\n", .{worst});
    try expect(worst <= 1);
}

test "a player's change of the colours is over the whole window, on every swapchain, and gone when it is off" {
    const device = try headless.sharedDevice();
    var game = try Game.init();
    defer game.deinit();
    try game.playPastTitle();
    const plain = try reference(device, &game);
    defer allocator.free(plain);
    const settings = try game.session.ops().playerSettings(allocator, .{ .option = "colors", .value = "deutan" });
    settings.deinit();
    // The world, its HUD and its screens: every pixel of the finished frame,
    // moved by the same numbers.
    const expected = try allocator.dupe(u8, plain);
    defer allocator.free(expected);
    color_vision.throughPicture(&color_vision.correction(.deutan, 1), expected);
    try expect(worstDifference(plain, expected, false) > 20);
    const formats = [_][]const surface_format.Format{ &.{ surface_format.rgba8_unorm, surface_format.bgra8_unorm }, &mesa_formats };
    for (formats) |offered| {
        const plan = surface_format.choose(offered, &surface_format.world_direct);
        const shown = try show(device, &game, plan);
        defer allocator.free(shown.pixels);
        try expect(shown.drawn);
        try std.testing.expectEqual(@as(usize, 0), shown.errors);
        const worst = worstDifference(expected, shown.pixels, plan.surface_format == surface_format.bgra8_unorm);
        std.debug.print("changed colours on {s}: worst channel difference {d}\n", .{ surface_format.name(plan.surface_format), worst });
        try expect(worst <= 1);
    }
    const back = try game.session.ops().playerSettings(allocator, .{ .option = "colors", .value = "off" });
    back.deinit();
    const again = try reference(device, &game);
    defer allocator.free(again);
    try std.testing.expectEqualSlices(u8, plain, again);
}

test "the old route, the world straight into a BGRA8 swapchain, is refused rather than handed to wgpu" {
    // What `zigame run` did before on a surface without `RGBA8Unorm`: it kept
    // the device's BGRA8Unorm and drew its RGBA8 pipelines into it. wgpu
    // rejects that pass at `wgpuCommandEncoderFinish`, and wgpu-native's
    // `wgpuQueueSubmit` of the rejected buffer then aborts the process — no
    // error scope holds it. So `drawFrame` checks the frame's format first,
    // and a wiring mistake is a logged, blank frame instead of a dead game.
    const device = try headless.sharedDevice();
    var game = try Game.init();
    defer game.deinit();
    const old_route = surface_format.Plan{ .surface_format = surface_format.bgra8_unorm, .route = .direct };
    const shown = try show(device, &game, old_route);
    defer allocator.free(shown.pixels);
    try expect(!shown.drawn);
    // Refused before anything reached wgpu.
    try std.testing.expectEqual(@as(usize, 0), shown.errors);
}

test "the game window builds the pipelines the renderer otherwise builds on first use before its first frame; a bare renderer (the browser's) does not" {
    // A skinned mesh or post-processing that first appears mid-game used to
    // compile its pipelines on that frame (4.5 and 20 ms, docs/RENDERING.md ->
    // "Smooth motion"). The native window builds them up front; the browser
    // game keeps its lazy start (every compile there is time before a frame).
    const device = try headless.sharedDevice();
    const plan = surface_format.choose(&.{ surface_format.rgba8_unorm, surface_format.bgra8_unorm }, &surface_format.world_direct);
    var empty = World.init(allocator);
    defer empty.deinit();
    // Direct3D 12 has them made behind the frames (`gpu/lit_ahead_tests.zig`).
    const adapter = adapter_class.current();
    defer adapter_class.note(adapter);
    adapter_class.note(.{ .type = adapter.type, .backend = wgpu.WGPUBackendType_Vulkan });
    var graphics = standalone.Graphics.init(allocator, device.device, device.queue, plan, ".", &empty, .{});
    defer graphics.deinit();
    // Whatever a draw can be, its pipeline is there: a skinned mesh whose
    // glTF material is double sided was not.
    const pipeline = &graphics.renderer.pipeline;
    var missing: u32 = 0;
    for (0..64) |bits| {
        const draw = forward.DrawCommand{
            .vertex_buffer = null,
            .vertex_count = 0,
            .index_buffer = null,
            .index_count = 0,
            .instance_buffer = null,
            .instance_offset = 0,
            .instance_count = 0,
            .toon = bits & 1 != 0,
            .holes = bits & 2 != 0,
            .translucent = bits & 4 != 0,
            .double_sided = bits & 8 != 0,
            // Never dereferenced: only "is it skinned".
            .skin_vertex_buffer = if (bits & 16 != 0) @as(wgpu.WGPUBuffer, @ptrFromInt(0x1000)) else null,
        };
        if (pipeline.lit.get(pipeline.litVariant(draw, bits & 32 != 0)) == null) missing += 1;
    }
    try std.testing.expectEqual(@as(u32, 0), missing);
    try expect(graphics.renderer.post.fxaa_pipeline != null);

    var bare = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer bare.deinit();
    try expect(bare.pipeline.lit.get(.{ .toon = true, .skinned = true }) == null);
    try expect(bare.pipeline.lit.get(.{ .toon = true, .hdr = true }) == null);
    try expect(bare.pipeline.lit.get(.{ .toon = false }) == null);
    try expect(bare.pipeline.lit.get(.{ .toon = true, .holes = false }) == null);
    try expect(bare.post.fxaa_pipeline == null);
}

/// A level with a crate under snow, and a dirty one that nobody sees yet.
fn level(double_sided: bool) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\{{ "zigame_scene": 1, "entities": [
        \\  {{ "id": 0, "name": "Camera", "parent": null, "components": {{
        \\    "Transform": {{ "position": [0, 0, 4] }}, "Camera": {{ "active": true }} }} }},
        \\  {{ "id": 1, "name": "Crate", "parent": null, "components": {{
        \\    "Transform": {{ "position": [-1, 0, 0] }},
        \\    "MeshRenderer": {{ "mesh": "cube", "material": "#888888" }},
        \\    "Material": {{ "double_sided": {} }},
        \\    "SurfaceWear": {{ "snow": 0.5 }} }} }},
        \\  {{ "id": 2, "name": "Hidden", "parent": null, "components": {{
        \\    "Transform": {{ "position": [1, 0, 0] }},
        \\    "MeshRenderer": {{ "mesh": "cube", "material": "#888888", "visible": false }},
        \\    "Material": {{ "double_sided": {}, "tiling": "scattered" }},
        \\    "SurfaceWear": {{ "dirt": 0.5 }} }} }} ] }}
    , .{ double_sided, double_sided });
}

test "the game window makes what a scene is drawn through before that scene's first frame, and the next scene's before its own" {
    // On this card, and as on one whose driver takes seconds for a pipeline
    // (`gpu/lit_ahead.zig`): what the scene hides may come later there, but
    // no frame goes without it.
    for ([_]bool{ false, true }) |slow| try wholeFromTheFirst(slow);
}

fn wholeFromTheFirst(slow: bool) !void {
    const device = try headless.sharedDevice();
    var game = try Game.init();
    defer game.deinit();
    const plan = surface_format.choose(&.{ surface_format.rgba8_unorm, surface_format.bgra8_unorm }, &surface_format.world_direct);
    var graphics = standalone.Graphics.init(allocator, device.device, device.queue, plan, game.root, &game.session.world, .{});
    defer graphics.deinit();
    const made = &graphics.renderer.pipeline;
    if (slow) made.sparing = true;
    // As `runWindowed` has it.
    graphics.renderer.setAssetLoading(standalone.window_asset_loading);
    var surface = try standIn(device.device, plan.surface_format);
    defer surface.deinit();
    try expect(standalone.drawFrame(game.session, &graphics, surface));

    for ([_]bool{ false, true }) |double_sided| {
        const text = try level(double_sided);
        defer allocator.free(text);
        try game.session.project.writeFile("scenes/cellar.json", text);
        try game.session.ops().loadScene("scenes/cellar.json");
        const before = made.surfaced.built;
        try expect(standalone.drawFrame(game.session, &graphics, surface));
        // The snow is there in the first frame of all.
        try std.testing.expectEqual(0, made.builder.lacked);
        try expect(made.surfaced.built >= before + 2);

        const world = &game.session.world;
        for (world.entitiesWith(components.MeshRenderer)) |entity| world.getComponentMut(entity, components.MeshRenderer).?.visible = true;
        const asked = pipeline_share.asked;
        try expect(standalone.drawFrame(game.session, &graphics, surface));
        // A slow one is made in this frame, if no worker has it yet.
        if (!made.sparing) try std.testing.expectEqual(asked, pipeline_share.asked);
        try std.testing.expectEqual(0, made.builder.lacked);
        try expect(!made.builder.busy());
    }
}

test "a game that is closed while pipelines are still made is silent at once, and any other ends as it is" {
    const device = try headless.sharedDevice();
    var game = try Game.init();
    defer game.deinit();
    const plan = surface_format.choose(&.{surface_format.rgba8_unorm}, &surface_format.world_direct);
    var graphics = standalone.Graphics.init(allocator, device.device, device.queue, plan, game.root, &game.session.world, .{});
    defer graphics.deinit();
    const made = &graphics.renderer.pipeline;
    const sound = game.session.audio.?;
    try game.session.ops().playSound(.{ .clip = "assets/coin.wav" });
    const playing = sound.oneShotCount();
    try expect(playing > 0);
    try expect(!standalone.endsLater(game.session, &graphics.renderer, false));
    try std.testing.expectEqual(playing, sound.oneShotCount());
    // A busy graphics card alone is enough: the window goes, and its sound with it.
    try expect(standalone.endsLater(game.session, &graphics.renderer, true));
    try std.testing.expectEqual(0, sound.oneShotCount());
    try game.session.ops().playSound(.{ .clip = "assets/coin.wav" });
    try expect(sound.oneShotCount() > 0);

    // The workers are given something, and are never done with it.
    try first_use.hold(&made.builder);
    made.builder.begin(allocator, true);
    try expect(made.builder.sendAhead(.{ .base = made.base(), .module = null, .variant = .{ .toon = true } }));
    try expect(standalone.endsLater(game.session, &graphics.renderer, false));
    try std.testing.expectEqual(0, sound.oneShotCount());
}

test "a match hears of a game whose frame waits for the driver, and a game that is closed meanwhile has left it at once" {
    const device = try headless.sharedDevice();
    // Nothing is there that an earlier test has made.
    pipeline_share.disable(device.device);
    defer pipeline_share.enable(device.device, device.instance) catch {};
    const network = try SimNetwork.create(allocator, 2, .{}, 3);
    defer network.destroy();
    var game = try Game.init();
    defer game.deinit();
    const text = try level(false);
    defer allocator.free(text);
    try game.session.project.writeFile("scenes/cellar.json", text);
    try game.session.ops().loadScene("scenes/cellar.json");
    const plan = surface_format.choose(&.{surface_format.rgba8_unorm}, &surface_format.world_direct);
    var graphics = standalone.Graphics.init(allocator, device.device, device.queue, plan, game.root, &game.session.world, .{});
    defer graphics.deinit();
    const made = &graphics.renderer.pipeline;
    made.sparing = true;
    graphics.renderer.setAssetLoading(standalone.window_asset_loading);
    var surface = try standIn(device.device, plan.surface_format);
    defer surface.deinit();

    const host = try Live.host(allocator, std.testing.io, game.session, network.transport(0), null, .{ .model = .state_sync, .expected_players = 3 });
    game.session.net_live = host;
    var other = try NetSession.join(allocator, network.transport(1), host.net.game_id, .{ .hub = 0 });
    defer other.deinit();
    var now_ms: u64 = 1;
    for (0..30) |_| {
        _ = game.session.advance(1.0 / 60.0);
        try other.update(now_ms);
        network.advance(16);
        now_ms += 16;
    }
    try expect(other.isJoined());

    // The snow's pipeline takes longer than the window is silent for.
    const Slow = struct {
        fn hold(_: []const u8) void {
            std.Io.sleep(std.testing.io, .fromMilliseconds(30), .awake) catch {};
        }
    };
    pipeline_share.before_compile = &Slow.hold;
    defer pipeline_share.before_compile = null;
    standalone.Halted.follow(game.session);
    defer standalone.Halted.unfollow();
    const signs = host.net.peers.items[0].channel.stats.ack_only_packets;
    try expect(standalone.drawFrame(game.session, &graphics, surface));
    try expect(host.net.peers.items[0].channel.stats.ack_only_packets > signs);
    pipeline_share.before_compile = null;

    try first_use.hold(&made.builder);
    made.builder.begin(allocator, true);
    try expect(made.builder.sendAhead(.{ .base = made.base(), .module = null, .variant = .{ .toon = true } }));
    try expect(standalone.endsLater(game.session, &graphics.renderer, false));
    try expect(game.session.net_live == null);
    network.advance(16);
    try other.update(now_ms);
    var is_told = false;
    while (other.nextEvent()) |event| is_told = is_told or (event == .peer_left and event.peer_left.reason != .timeout);
    try expect(is_told);
}
