//! The pictures of the 3D models on a game's screens, on a graphics card: `model_views.zig`
//! and `solid_alpha.zig`.
const std = @import("std");
const adapter_class = @import("adapter_class.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const components = @import("../components/mod.zig");
const gpu_errors = @import("gpu_errors.zig");
const headless = @import("headless.zig");
const hud_dvui = @import("hud_dvui.zig");
const kit_mod = @import("../ops/screen_test_kit.zig");
const layout = @import("../ui/layout.zig");
const math = @import("../math/vec.zig");
const model_layout = @import("../ui/model_layout.zig");
const model_views = @import("model_views.zig");
const passes = @import("passes.zig");
const pipeline_share = @import("pipeline_share.zig");
const png = @import("../image/png.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const world_renderer = @import("world_renderer.zig");
const reference_picture = @import("reference_picture.zig");
const streaming = @import("texture_stream_render_tests.zig");
const texture_stream = @import("texture_stream.zig");
const Patience = @import("../harness/patience.zig").Patience;
const World = @import("../ecs/world.zig").World;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Entity = sparse_set.Entity;
const Look = model_layout.Look;
const Node = layout.Node;

const width: u32 = 1920;
const height: u32 = 1080;
/// How big the widgets of these tests are, in pixels.
const side = 64;

/// A game with a model in its folder and what draws it, and the pictures of its screens.
const Bench = struct {
    tmp: std.testing.TmpDir,
    device: *headless.HeadlessDevice,
    owner: world_renderer.WorldRenderer,
    views: model_views.ModelViews,
    world: World,

    fn init() !*Bench {
        const device = try headless.sharedDevice();
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(std.testing.io, "assets");
        const bytes = try anim_fixtures.walkerGlb(allocator);
        defer allocator.free(bytes);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/walker.glb", .data = bytes });
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const self = try allocator.create(Bench);
        self.* = .{
            .tmp = tmp,
            .device = device,
            .owner = .init(allocator, device.device, device.queue),
            .views = .init(allocator, device.device, device.queue),
            .world = .init(allocator),
        };
        self.owner.setAssetRoot(buffer[0..length]);
        self.owner.setInstance(device.instance);
        return self;
    }

    fn deinit(self: *Bench) void {
        self.views.deinit();
        self.owner.deinit();
        self.world.deinit();
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    fn game(self: *Bench) model_views.Game {
        return .{ .world = &self.world, .renderer = &self.owner };
    }

    fn prepare(self: *Bench, nodes: []Node) void {
        self.views.prepare(self.game(), nodes, width, height);
    }

    /// A box of the game by this name, painted.
    fn crate(self: *Bench, name: []const u8, material: components.MaterialComponent) !Entity {
        const entity = try self.world.createEntity();
        try self.world.setName(entity, name);
        try self.world.setComponent(entity, components.Transform, .{});
        var mesh = components.MeshRenderer{};
        mesh.setMesh("cube");
        try self.world.setComponent(entity, components.MeshRenderer, mesh);
        try self.world.setComponent(entity, components.MaterialComponent, material);
        return entity;
    }

    /// The picture `node` was given.
    fn shot(self: *Bench, node: Node) !Shot {
        const target = self.views.at(node.picture) orelse return error.NoPicture;
        return .{ .wide = target.width, .high = target.height, .pixels = try headless.readback(allocator, self.device.instance, self.device.device, self.device.queue, target) };
    }
};

const Shot = struct {
    pixels: []u8,
    wide: usize,
    high: usize,

    fn deinit(self: *Shot) void {
        allocator.free(self.pixels);
    }

    /// The pixel so far across and so far down, 0 to 1.
    fn at(self: *const Shot, across: f32, down: f32) [4]u8 {
        const x: usize = @intFromFloat(across * @as(f32, @floatFromInt(self.wide - 1)));
        const y: usize = @intFromFloat(down * @as(f32, @floatFromInt(self.high - 1)));
        return self.pixels[(y * self.wide + x) * 4 ..][0..4].*;
    }

    /// How much of it something is on, 0 to 1.
    fn covered(self: *const Shot) f32 {
        var many: usize = 0;
        var index: usize = 3;
        while (index < self.pixels.len) : (index += 4) {
            if (self.pixels[index] != 0) many += 1;
        }
        return @as(f32, @floatFromInt(many)) / @as(f32, @floatFromInt(self.wide * self.high));
    }
};

/// A widget that shows `look`, `x` pixels from the left.
fn widget(look: *const Look, x: f32) Node {
    return .{ .kind = .model, .name = "Doll", .rect = .{ .x = x, .y = 0, .w = side, .h = side }, .model = look };
}

/// How many of these have a picture.
fn pictured(nodes: []const Node) usize {
    var many: usize = 0;
    for (nodes) |node| {
        if (node.picture != 0) many += 1;
    }
    return many;
}

test "gpu.model_views: a model has nothing round it, and is as solid as it is in the game" {
    const bench = try Bench.init();
    defer bench.deinit();
    // What a texture says of alpha means nothing on a solid material, and is what its pixels hold.
    const pixels: [16][4]u8 = @splat(.{ 255, 40, 40, 60 });
    const file = try png.encodeRgba(allocator, 4, 4, std.mem.asBytes(&pixels));
    defer allocator.free(file);
    try bench.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/red.png", .data = file });
    var red = components.MaterialComponent{};
    red.setBaseColorTexture("assets/red.png");
    _ = try bench.crate("Crate", red);
    _ = try bench.crate("Bottle", .{ .base_color = .{ 0.1, 1, 0.1, 1 }, .alpha = 0.5 });
    const looks = [_]Look{ .{ .entity = "Crate" }, .{ .entity = "Bottle" } };
    var nodes = [_]Node{ widget(&looks[0], 0), widget(&looks[1], 100) };
    bench.prepare(&nodes);
    try expectEqual(@as(usize, 2), pictured(&nodes));

    var crate = try bench.shot(nodes[0]);
    defer crate.deinit();
    // Twice as fine as it is painted.
    try expectEqual(@as(usize, side * 2), crate.wide);
    try expectEqual(@as(usize, side * 2), crate.high);
    for ([_][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } }) |corner| try expectEqual([4]u8{ 0, 0, 0, 0 }, crate.at(corner[0], corner[1]));
    const solid = crate.at(0.5, 0.5);
    errdefer std.debug.print("the crate's middle is {any}\n", .{solid});
    try expectEqual(@as(u8, 255), solid[3]);
    try expect(solid[0] > solid[1] and solid[0] > solid[2]);
    // It fills what it was given, with a little room round it.
    try expect(crate.covered() > 0.3 and crate.covered() < 0.95);

    var bottle = try bench.shot(nodes[1]);
    defer bottle.deinit();
    const glass = bottle.at(0.5, 0.5);
    errdefer std.debug.print("the bottle's middle is {any}\n", .{glass});
    try expect(glass[3] > 90 and glass[3] < 240);
    try expectEqual(@as(u8, 0), bottle.at(0, 0)[3]);
}

test "gpu.model_views: it is drawn again when it would look different, and only then" {
    const bench = try Bench.init();
    defer bench.deinit();
    const looks = [_]Look{.{ .model = "cube" }};
    var nodes = [_]Node{widget(&looks[0], 0)};
    bench.prepare(&nodes);
    try expectEqual(@as(u64, 1), bench.views.drawn);
    var front = try bench.shot(nodes[0]);
    defer front.deinit();
    // Time goes by, its panel moves, and the game goes on: it is the same picture.
    nodes[0].seconds = 3;
    nodes[0].rect.x = 700;
    _ = try bench.crate("Crate", .{});
    for (0..3) |_| bench.prepare(&nodes);
    try expectEqual(@as(u64, 1), bench.views.drawn);
    try expect(nodes[0].picture != 0);

    // Turned by an eighth it shows an edge, and is as wide as it is across.
    nodes[0].turned = 45;
    bench.prepare(&nodes);
    try expectEqual(@as(u64, 2), bench.views.drawn);
    var edge = try bench.shot(nodes[0]);
    defer edge.deinit();
    try expect(edge.covered() > front.covered() * 1.15);
    // Bigger on the screen it is a finer picture.
    nodes[0].rect.w = 200;
    nodes[0].rect.h = 100;
    bench.prepare(&nodes);
    try expectEqual(@as(u32, 400), bench.views.at(nodes[0].picture).?.width);
    try expectEqual(@as(u32, 200), bench.views.at(nodes[0].picture).?.height);

    // One that plays a clip goes on with its time.
    const walks = Look{ .model = "assets/walker.glb", .clip = "Run" };
    var walking = [_]Node{widget(&walks, 0)};
    const before = bench.views.drawn;
    for (0..3) |frame| {
        walking[0].seconds = @as(f64, @floatFromInt(frame)) / 60;
        bench.prepare(&walking);
    }
    try expectEqual(before + 3, bench.views.drawn);
}

test "gpu.model_views: one of whose work the graphics card refused a piece is drawn again, and then rests" {
    defer gpu_errors.resetForTest();
    const looks = [_]Look{.{ .model = "cube" }};
    const bench = try Bench.init();
    defer bench.deinit();
    var nodes = [_]Node{widget(&looks[0], 0)};
    gpu_errors.refuseForTest(0, 0);
    bench.prepare(&nodes);
    const pieces = gpu_errors.submitsForTest();
    var good = try bench.shot(nodes[0]);
    defer good.deinit();
    try expect(good.covered() > 0.1);
    for (0..pieces) |piece| {
        errdefer std.debug.print("\nrefused: {d} of {d}\n", .{ piece, pieces });
        const other = try Bench.init();
        defer other.deinit();
        gpu_errors.refuseForTest(@intCast(piece), 1);
        other.prepare(&nodes);
        gpu_errors.refuseForTest(0, 0);
        other.prepare(&nodes);
        var again = try other.shot(nodes[0]);
        defer again.deinit();
        try reference_picture.expectSame(good.pixels, again.pixels);
        try expectEqual(@as(u64, 2), other.views.drawn);
        other.prepare(&nodes);
        try expectEqual(@as(u64, 2), other.views.drawn);
    }
}

test "gpu.model_views: a model is loaded once, by the game, and the game has its models back" {
    const bench = try Bench.init();
    defer bench.deinit();
    const looks = [_]Look{ .{ .model = "assets/walker.glb" }, .{ .model = "assets/walker.glb", .zoom = 3 } };
    var nodes = [_]Node{ widget(&looks[0], 0), widget(&looks[1], 100) };
    bench.prepare(&nodes);
    try expectEqual(@as(usize, 2), pictured(&nodes));
    try expectEqual(@as(u32, 1), bench.owner.assets.loads);
    try expect(bench.owner.assets.mesh("assets/walker.glb") != null);
    try expectEqual(@as(u32, 1), bench.owner.assets.loads);
    try expectEqual(@as(u32, 0), bench.views.small.?.assets.loads);
}

test "gpu.model_views: without the game's renderer the models are read from its folder" {
    const bench = try Bench.init();
    defer bench.deinit();
    const look = Look{ .model = "assets/walker.glb" };
    var nodes = [_]Node{widget(&look, 0)};
    bench.views.prepare(.{ .world = &bench.world, .root = bench.owner.assets.root }, &nodes, width, height);
    try expectEqual(@as(usize, 1), pictured(&nodes));
    try expectEqual(@as(u32, 0), bench.owner.assets.loads);
    // Somebody lends them from now on: they are the ones that are shown.
    bench.prepare(&nodes);
    try expectEqual(@as(usize, 1), pictured(&nodes));
    try expectEqual(@as(u32, 1), bench.owner.assets.loads);
}

test "gpu.model_views: a screen without one in sight makes nothing at all" {
    const bench = try Bench.init();
    defer bench.deinit();
    const look = Look{ .model = "cube" };
    const empty = Look{};
    var nodes = [_]Node{ .{ .kind = .panel, .rect = .{ .w = 300, .h = 300 } }, widget(&look, 5000), widget(&look, 0), widget(&look, 0), widget(&look, 0), widget(&empty, 0) };
    // Scrolled away, faded out, and with no room left for it.
    nodes[2].clip = .{ .x = 500, .y = 500, .w = 100, .h = 100 };
    nodes[3].drawn.seen = 0;
    nodes[4].rect.w = 0;
    for (0..3) |_| bench.prepare(&nodes);
    try expectEqual(@as(usize, 0), pictured(&nodes));
    try expectEqual(@as(usize, 0), bench.views.held);
    try expect(bench.views.small == null);
}

test "gpu.model_views: two widgets that show the very same share a picture, and one that is turned has its own" {
    const bench = try Bench.init();
    defer bench.deinit();
    const looks = [_]Look{ .{ .model = "cube" }, .{ .model = "cube" }, .{ .model = "cube", .yaw = 30 } };
    var nodes = [_]Node{ widget(&looks[0], 0), widget(&looks[1], 100), widget(&looks[2], 200) };
    for (0..3) |_| {
        bench.prepare(&nodes);
        try expect(nodes[0].picture != 0 and nodes[2].picture != 0);
        try expectEqual(nodes[0].picture, nodes[1].picture);
        try expect(nodes[0].picture != nodes[2].picture);
        try expectEqual(@as(usize, 2), bench.views.held);
        // Each goes on with its own: nothing is drawn again.
        try expectEqual(@as(u64, 2), bench.views.drawn);
    }
}

test "gpu.model_views: a frame draws a few of them, those nobody has seen yet first, and a picture that is taken has them all" {
    const bench = try Bench.init();
    defer bench.deinit();
    var looks: [10]Look = undefined;
    var nodes: [10]Node = undefined;
    for (&looks, &nodes, 0..) |*look, *node, index| {
        look.* = .{ .model = "cube", .zoom = 1 + 0.1 * @as(f32, @floatFromInt(index)) };
        node.* = widget(look, 0);
    }
    bench.prepare(&nodes);
    try expectEqual(@as(usize, model_views.most_a_frame), pictured(&nodes));
    // All of them turn all the time. After the second frame there is one of each.
    for (0..9) |frame| {
        for (&nodes) |*node| node.turned += 5;
        bench.prepare(&nodes);
        try expectEqual(@as(usize, 10), pictured(&nodes));
        try expectEqual(@as(u64, model_views.most_a_frame * (frame + 2)), bench.views.drawn);
        // And none is left behind: the ones that waited longest go first.
        for (bench.views.slots) |slot| if (slot) |picture| try expect(bench.views.clock - picture.drawn_at <= 1);
    }
    const before = bench.views.drawn;
    bench.owner.readback = true;
    for (&nodes) |*node| node.turned += 5;
    bench.prepare(&nodes);
    try expectEqual(before + 10, bench.views.drawn);
}

test "gpu.model_views: what the pictures take of the card is told as theirs, and not as the scene's" {
    const bench = try Bench.init();
    defer bench.deinit();
    const device = bench.device;
    const clock = try passes.PassTimers.init(allocator, device.device, device.queue) orelse return error.SkipZigTest;
    defer clock.deinit();
    const sun = try bench.world.createNamedEntity("Sun");
    try bench.world.setComponent(sun, components.Transform, .{});
    try bench.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .shadow_cascades = 2 });
    _ = try bench.crate("Crate", .{});
    var eye = world_renderer.EntityCamera.lookingAt(.{ 0, 0, 5, 1 }, .{ 0, 0, 0, 1 });
    const look = Look{ .model = "cube" };
    var nodes = [_]Node{widget(&look, 0)};

    // The game before the pictures, as in a frame, and once more after them.
    clock.beginFrame();
    for (0..2) |turn| {
        const pixels = try headless.renderToPixels(allocator, &bench.owner, device.instance, &bench.world, eye.camera(), 64, 64, 0, null);
        allocator.free(pixels);
        if (turn == 0) bench.prepare(&nodes);
    }
    clock.endFrame();
    clock.finish();
    const frame = clock.latest() orelse return error.NoPassTimes;

    var of_scene: u32 = 0;
    var of_models: u32 = 0;
    for (frame.slice()) |*pass| {
        if (std.mem.eql(u8, pass.name.slice(), "main")) of_scene += pass.count;
        if (std.mem.eql(u8, pass.name.slice(), model_views.pass_name)) of_models += pass.count;
    }
    // The game was drawn twice, and what comes after a model has its own name again.
    try expectEqual(@as(u32, 2), of_scene);
    try expect(of_models > 1);
    // A model's light is on the stage it stands on, and nobody of the game.
    try expectEqual(1, frame.owners().len);
    try expectEqual(sun, frame.owners()[0].owner);
}

test "gpu.model_views: one that nobody has seen for two seconds is let go" {
    const bench = try Bench.init();
    defer bench.deinit();
    const look = Look{ .model = "cube" };
    var nodes = [_]Node{widget(&look, 0)};
    bench.prepare(&nodes);
    for (0..120) |_| bench.prepare(&.{});
    try expectEqual(@as(usize, 1), bench.views.held);
    // Back in time it is still there, and is not drawn again.
    bench.prepare(&nodes);
    try expectEqual(@as(u64, 1), bench.views.drawn);
    for (0..121) |_| bench.prepare(&.{});
    try expectEqual(@as(usize, 0), bench.views.held);
    try expectEqual(null, bench.views.at(1));
}

test "gpu.model_views: a model on its way is waited for by no frame, and an older picture stays until the new one is there" {
    const bench = try Bench.init();
    defer bench.deinit();
    bench.owner.setAssetLoading(.background);
    const look = Look{ .model = "assets/walker.glb" };
    var nodes = [_]Node{widget(&look, 0)};
    bench.prepare(&nodes);
    try expectEqual(@as(usize, 0), pictured(&nodes));
    try land(bench);
    bench.prepare(&nodes);
    try expectEqual(@as(usize, 1), pictured(&nodes));
    try expectEqual(@as(u64, 1), bench.views.drawn);

    // Its file is saved again: there is something to see until the new one has been read, and
    // then it is that.
    bench.owner.invalidateAsset("assets/walker.glb");
    bench.prepare(&nodes);
    try expectEqual(@as(usize, 1), pictured(&nodes));
    try land(bench);
    const before = bench.views.drawn;
    bench.prepare(&nodes);
    try expectEqual(@as(usize, 1), pictured(&nodes));
    try expectEqual(before + 1, bench.views.drawn);
}

/// What the game loads in the background has been loaded.
fn land(bench: *Bench) !void {
    var patience: Patience = .start(std.testing.io, "the walker to land");
    while (bench.owner.assets.pendingCount() > 0) {
        _ = patience.due();
        std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake) catch {};
        bench.owner.assets.pump();
    }
}

/// The picture `node` was given by `views`.
fn shotOf(views: *const model_views.ModelViews, node: Node) !Shot {
    const device = try headless.sharedDevice();
    const target = views.at(node.picture) orelse return error.NoPicture;
    return .{ .wide = target.width, .high = target.height, .pixels = try headless.readback(allocator, device.instance, device.device, device.queue, target) };
}

test "gpu.model_views: one with large pictures is waited for by no frame, keeps to the game's budget, and is sharp once they have come" {
    var yard = try streaming.Yard.init();
    defer yard.deinit();
    const renderer = &yard.renderer;
    errdefer streaming.say(&renderer.assets);
    const device = try headless.sharedDevice();
    var views = model_views.ModelViews.init(allocator, device.device, device.queue);
    defer views.deinit();
    const game = model_views.Game{ .world = &yard.world, .renderer = renderer };
    const look = Look{ .entity = "Near" };
    var nodes = [_]Node{widget(&look, 0)};
    nodes[0].rect.w = 256;
    nodes[0].rect.h = 256;

    // With every texel of every picture there.
    allocator.free(try yard.exact());
    views.prepare(game, &nodes, width, height);
    var exact = try shotOf(&views, nodes[0]);
    defer exact.deinit();

    var target = try world_renderer.ColorTarget.create(device.device, 400, 240);
    defer target.deinit();
    // Room for all of them, and for less than that.
    for ([_]u32{ 64, 5 }) |megabytes| {
        // Everything is kept from an earlier run. Nobody but the screen shows it now: the
        // camera looks the other way.
        yard.streamIn(megabytes);
        yard.stand(.{ 0, 1.6, 0 }, .{ 0, 0, -1 });
        allocator.free(try yard.shot());
        yard.stand(.{ 0, 1.6, 0 }, .{ 0, 0, 1 });
        renderer.setAssetLoading(.background);
        renderer.assets.setTextures(.kept);
        renderer.assets.clear();
        const before = views.drawn;
        var quiet: usize = 0;
        for (0..4000) |_| {
            try yard.frame(&target);
            const drawn = views.drawn;
            const stream = renderer.assets.stream;
            const brought = if (stream) |there| there.raised + there.lowered else 0;
            const frame = if (stream) |there| there.frame else 0;
            views.prepare(game, &nodes, width, height);
            // There is something to see from the first frame on.
            try expect(nodes[0].picture != 0);
            if (stream) |there| {
                // A frame that waits brings what it waits for itself.
                try expectEqual(brought, there.raised + there.lowered);
                // It is a part of the game's frame, and in the game's own budget.
                try expectEqual(frame, there.frame);
                try expectEqual(@as(u64, megabytes) << 20, there.rules.budget);
                const rests = renderer.assets.pendingCount() == 0 and there.flying.items.len == 0;
                quiet = if (rests and views.drawn == drawn) quiet + 1 else 0;
            }
            if (quiet == 40) break;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        } else return error.NeverSharp;
        try expect(views.drawn > before + 1);
        var live = try shotOf(&views, nodes[0]);
        defer live.deinit();
        errdefer std.debug.print("with room for {d} MB\n", .{megabytes});
        try reference_picture.expectSame(exact.pixels, live.pixels);
    }
}

test "gpu.model_views: one that is drawn in every frame leaves the game what it asked for" {
    var yard = try streaming.Yard.init();
    defer yard.deinit();
    const renderer = &yard.renderer;
    errdefer streaming.say(&renderer.assets);
    const device = try headless.sharedDevice();
    var views = model_views.ModelViews.init(allocator, device.device, device.queue);
    defer views.deinit();
    const game = model_views.Game{ .world = &yard.world, .renderer = renderer };
    var look = Look{ .entity = "Near" };
    var nodes = [_]Node{widget(&look, 0)};
    var target = try world_renderer.ColorTarget.create(device.device, 400, 240);
    defer target.deinit();
    // Less room than all of them take, so each says what it needs.
    yard.streamIn(5);
    allocator.free(try yard.shot());
    renderer.setAssetLoading(.background);
    const stream = renderer.assets.stream.?;
    var told: usize = 0;
    for (0..30) |turn| {
        look.yaw = @floatFromInt(turn * 7);
        try yard.frame(&target);
        var kept: [8]@FieldType(texture_stream.Streamed, "kept") = undefined;
        for (stream.records.items, kept[0..stream.records.items.len]) |record, *slot| slot.* = record.kept;
        const drawn = views.drawn;
        views.prepare(game, &nodes, width, height);
        try expectEqual(drawn + 1, views.drawn);
        for (stream.records.items, kept[0..stream.records.items.len]) |record, slot| {
            try expect(std.meta.eql(slot, record.kept));
            if (slot[0].noted or slot[1].noted) told += 1;
        }
    }
    try expect(told > 0);
}

test "gpu.model_views: one whose surface is still being made ready is there without it, and with it a moment later" {
    const bench = try Bench.init();
    defer bench.deinit();
    const crate = try bench.crate("Crate", .{ .base_color = .{ 1, 0.05, 0.05, 1 } });
    try bench.world.setComponent(crate, components.SurfaceWear, .{ .snow = 1, .snow_color = .{ 0.05, 1, 0.05, 1 } });
    // From above, where the snow lies.
    const look = Look{ .entity = "Crate", .pitch = 60 };
    var nodes = [_]Node{widget(&look, 0)};
    // A picture that is taken has all of it.
    bench.prepare(&nodes);
    var whole = try bench.shot(nodes[0]);
    defer whole.deinit();

    // Another window, which goes on while its pipelines are made.
    bench.owner.setAssetLoading(.background);
    var views = model_views.ModelViews.init(allocator, bench.device.device, bench.device.queue);
    defer views.deinit();
    views.prepare(bench.game(), &nodes, width, height);
    var first = try shotOf(&views, nodes[0]);
    defer first.deinit();
    var patience: Patience = .start(std.testing.io, "the crate's snow");
    var quiet: usize = 0;
    while (quiet < 3) {
        _ = patience.due();
        std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake) catch {};
        const drawn = views.drawn;
        views.prepare(bench.game(), &nodes, width, height);
        quiet = if (views.drawn == drawn) quiet + 1 else 0;
    }
    var last = try shotOf(&views, nodes[0]);
    defer last.deinit();
    const bare = first.at(0.5, 0.5);
    const snowed = last.at(0.5, 0.5);
    errdefer std.debug.print("the crate's top is {any}, then {any}\n", .{ bare, snowed });
    // On Direct3D 12 nothing is there that could stand in, and the window waits
    // for the crate's own (`gpu/lit_ahead.zig`).
    if (adapter_class.current().compilesSlowly()) try expect(bare[1] > bare[0]) else try expect(bare[0] > bare[1]);
    try expect(snowed[1] > snowed[0]);
    try reference_picture.expectSame(whole.pixels, last.pixels);
}

test "gpu.model_views: a model that is not there has no picture, and one that comes to be there has" {
    const bench = try Bench.init();
    defer bench.deinit();
    const looks = [_]Look{ .{ .model = "assets/none.glb" }, .{ .entity = "Nobody" } };
    var nodes = [_]Node{ widget(&looks[0], 0), widget(&looks[1], 100) };
    for (0..3) |_| bench.prepare(&nodes);
    try expectEqual(@as(usize, 0), pictured(&nodes));
    try expectEqual(@as(u64, 0), bench.views.drawn);
    // Somebody by that name comes into the game.
    _ = try bench.crate("Nobody", .{});
    bench.prepare(&nodes);
    try expect(nodes[0].picture == 0 and nodes[1].picture != 0);
}

test "gpu.model_views: somebody of the game is drawn again when something happens to them, and rests while the game does" {
    const bench = try Bench.init();
    defer bench.deinit();
    const crate = try bench.crate("Crate", .{ .base_color = .{ 1, 0.05, 0.05, 1 } });
    const look = Look{ .entity = "Crate" };
    var nodes = [_]Node{widget(&look, 0)};
    for (0..5) |_| bench.prepare(&nodes);
    try expectEqual(@as(u64, 1), bench.views.drawn);
    try bench.world.setComponent(crate, components.MaterialComponent, .{ .base_color = .{ 0.05, 0.05, 1, 1 } });
    bench.prepare(&nodes);
    try expectEqual(@as(u64, 2), bench.views.drawn);
    var blue = try bench.shot(nodes[0]);
    defer blue.deinit();
    const middle = blue.at(0.5, 0.5);
    errdefer std.debug.print("the crate's middle is {any}\n", .{middle});
    try expect(middle[2] > middle[0]);
    // Gone is gone.
    bench.world.destroyEntity(crate);
    bench.prepare(&nodes);
    try expectEqual(@as(usize, 0), pictured(&nodes));
}

test "gpu.model_views: it is painted over its panel, which shows round it, and fades with its widget" {
    const bench = try Bench.init();
    defer bench.deinit();
    const overlay = hud_dvui.HudOverlay.create(allocator, bench.device.device, bench.device.queue, world_renderer.target_format, true) catch return error.SkipZigTest;
    defer overlay.destroy();
    const look = Look{ .model = "cube" };
    var nodes = [_]Node{
        .{ .kind = .panel, .rect = .{ .x = 0, .y = 0, .w = 256, .h = 256 }, .color = .{ 0, 0.5, 0, 1 } },
        .{ .kind = .model, .name = "Doll", .rect = .{ .x = 28, .y = 28, .w = 200, .h = 200 }, .model = &look },
    };
    var whole = try paint(bench, overlay, &nodes);
    defer whole.deinit();
    const panel = whole.at(0.03, 0.5);
    try expect(panel[1] > 60 and panel[0] < 20);
    // The widget's own corner is the panel's.
    try expectEqual(panel, whole.at(0.13, 0.13));
    const middle = whole.at(0.5, 0.5);
    try expect(middle[0] > 60);

    nodes[1].drawn.seen = 0.5;
    var faded = try paint(bench, overlay, &nodes);
    defer faded.deinit();
    errdefer std.debug.print("the panel {any}, the model {any}, half of it {any}\n", .{ panel, middle, faded.at(0.5, 0.5) });
    for (0..3) |channel| {
        const between = @divTrunc(@as(i32, panel[channel]) + middle[channel], 2);
        try expect(@abs(@as(i32, faded.at(0.5, 0.5)[channel]) - between) <= 3);
    }

    // Without a picture its place is empty, and nothing else changes.
    const none = Look{ .model = "assets/none.glb" };
    nodes[1].model = &none;
    var empty = try paint(bench, overlay, &nodes);
    defer empty.deinit();
    try expectEqual(panel, empty.at(0.5, 0.5));
}

/// The two of them in one frame.
fn paint(bench: *Bench, overlay: *hud_dvui.HudOverlay, nodes: []Node) !Shot {
    overlay.asset_root = bench.owner.assets.root;
    overlay.models.prepare(bench.game(), nodes, 256, 256);
    var target = try world_renderer.ColorTarget.create(bench.device.device, 256, 256);
    defer target.deinit();
    overlay.drawScreens(nodes, target.view, 256, 256);
    return .{ .wide = 256, .high = 256, .pixels = try headless.readback(allocator, bench.device.instance, bench.device.device, bench.device.queue, &target) };
}

test "gpu.model_views: on a card that shares nothing between its renderers the game's models are drawn by both" {
    // As in the editor's preview, and in a browser.
    const device = try headless.sharedDevice();
    pipeline_share.disable(device.device);
    defer pipeline_share.enable(device.device, device.instance) catch {};
    const bench = try Bench.init();
    defer bench.deinit();
    const hero = try bench.crate("Hero", .{});
    var mesh = components.MeshRenderer{};
    mesh.setMesh("assets/walker.glb");
    try bench.world.setComponent(hero, components.MeshRenderer, mesh);
    const looks = [_]Look{ .{ .entity = "Hero", .clip = "Walk" }, .{ .model = "assets/walker.glb" } };
    var nodes = [_]Node{ widget(&looks[0], 0), widget(&looks[1], 100) };
    // The game first, then its screen, then the game again: a card that minds would say so,
    // and a test in which one does fails.
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1, 3), math.vec3(0, 0.6, 0));
    for (0..2) |_| {
        const pixels = try headless.renderToPixels(allocator, &bench.owner, device.instance, &bench.world, camera.camera(), 64, 64, 0, null);
        allocator.free(pixels);
        bench.prepare(&nodes);
        try expectEqual(@as(usize, 2), pictured(&nodes));
        nodes[0].turned += 20;
    }
}

const sheet_scene =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Camera","components":{"Transform":{"position":[0,2,6]},"Camera":{}}},
    \\{"id":1,"name":"Hero","components":{"Transform":{"position":[900,0,900]},"MeshRenderer":{"mesh":"cube"},"Material":{"base_color":[1,0.05,0.05,1]}}}]}
;
const sheet_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Sheet","components":{"Screen":{}}},
    \\{"id":1,"name":"Page","parent":0,"components":{"Panel":{"size":[1920,1080],"width_mode":"pixels","height_mode":"pixels","color":"#0000ff"}}},
    \\{"id":2,"name":"Doll","parent":0,"components":{"ModelView":{"entity":"Hero","size":[600,600]}}}]}
;

test "gpu.model_views: a screen of a game shows its hero, and a picture of the game has them on it" {
    const device = try headless.sharedDevice();
    var kit = try kit_mod.Kit.init(&.{ .{ .path = "scenes/main.json", .text = sheet_scene }, .{ .path = "ui/sheet.json", .text = sheet_json } });
    defer kit.deinit();
    var renderer = try headless.SessionRenderer.initOn(allocator, device, kit.root);
    defer renderer.deinit();
    if (renderer.overlay == null) return error.SkipZigTest;
    kit.session.setRenderer(renderer.renderer());
    try kit.show("sheet");
    try kit.step(2);
    const doll = try kit.session.ops().probePixels(.{ .x = 310, .y = 170, .width = 20, .height = 20, .render_width = 640, .render_height = 360 });
    const beside = try kit.session.ops().probePixels(.{ .x = 20, .y = 170, .width = 20, .height = 20, .render_width = 640, .render_height = 360 });
    errdefer std.debug.print("the hero {any}, beside them {any}\n", .{ doll, beside });
    try expect(doll.red_mean > beside.red_mean + 0.15);
    try expect(doll.blue_mean < beside.blue_mean - 0.15);
}
