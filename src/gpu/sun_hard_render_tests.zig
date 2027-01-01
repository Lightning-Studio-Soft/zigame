//! **The shaders of a hard sun alone** (`sun_asks.hardOnly`), which a card whose
//! driver compiles slowly draws with: that they give the picture of those for
//! both suns, and what a person sees when the sun turns soft in play. Drawn on
//! whatever card the tests have, by saying that it is such a one. All but the
//! first need an adapter and skip without.
const std = @import("std");
const wgpu = @import("wgpu");
const adapter_class = @import("adapter_class.zig");
const crowd_draw = @import("crowd_draw.zig");
const forward = @import("forward_pipeline.zig");
const gpu_errors = @import("gpu_errors.zig");
const headless = @import("headless.zig");
const lit_stage = @import("sun_meets_render_tests.zig");
const pipeline_share = @import("pipeline_share.zig");
const shadow_contact = @import("shadow_contact.zig");
const sun_asks = @import("sun_asks.zig");
const sun_asks_tests = @import("sun_asks_tests.zig");
const surface_pipeline = @import("surface_pipeline.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const Patience = @import("../harness/patience.zig").Patience;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Kind = lit_stage.Kind;
const Light = lit_stage.Light;
const Stage = lit_stage.Stage;
const Sun = lit_stage.Sun;

/// Two of them wear or stand on what is there already.
const Thing = union(enum) {
    kind: Kind,
    /// A game's own shader that asks for its bed too.
    water,
    /// The plain ones with `Environment.contact_shadows`.
    contact,

    const all = things: {
        const kinds = std.enums.values(Kind);
        var out: [kinds.len + 2]Thing = undefined;
        for (kinds, out[0..kinds.len]) |kind, *thing| thing.* = .{ .kind = kind };
        out[kinds.len] = .water;
        out[kinds.len + 1] = .contact;
        break :things out;
    };

    fn name(self: Thing) []const u8 {
        return switch (self) {
            .kind => |kind| @tagName(kind),
            else => @tagName(self),
        };
    }
};

/// A board over the ground, a ball on it and beams above, seen by a card that compiles as slowly as Direct3D 12's or by one that doesn't.
fn stageOf(kinds: *lit_stage.Kinds, thing: Thing, slowly: bool) !*Stage {
    return stageOn(kinds, thing, if (slowly) .direct3d else .own);
}

/// What draws: this computer as it is, a graphics card through Direct3D 12, or Windows in software.
const Draws = enum { own, direct3d, windows_software };

fn stageOn(kinds: *lit_stage.Kinds, thing: Thing, draws: Draws) !*Stage {
    // Which card it is is known once there is one.
    _ = try headless.sharedDevice();
    const before = adapter_class.current();
    defer adapter_class.note(before);
    if (draws != .own) adapter_class.note(.{ .type = if (draws == .direct3d) wgpu.WGPUAdapterType_DiscreteGPU else wgpu.WGPUAdapterType_CPU, .backend = wgpu.WGPUBackendType_D3D12 });
    const stage = try Stage.create(.lookingAt(math.vec3(1.7, 2.2, 1.3), math.vec3(-0.8, 0, -0.6)), 160, 90);
    errdefer stage.destroy();
    // What its card can do else is as it was.
    stage.renderer.pipeline.sparing = draws != .own;
    // And Windows' own software driver goes on being one.
    if (before.isWindowsSoftware()) stage.renderer.pipeline.misreads_rays = true;
    try kinds.put(stage, switch (thing) {
        .kind => |kind| kind,
        .water => .custom,
        .contact => .plain,
    });
    switch (thing) {
        .water => {
            const floor = stage.world.entitiesWith(components.MaterialComponent)[0];
            stage.world.getComponentMut(floor, components.MaterialComponent).?.setShader("assets/water.wgsl");
        },
        .contact => stage.contact_shadows = 0.4,
        else => {},
    }
    _ = try stage.box(.{ -0.9, 0.7, -0.5 }, .{ 0.7, 0.04, 0.9 });
    _ = try stage.put("sphere", .{ .position = math.vec3(0, 0.25, -0.9), .scale = math.vec3(0.5, 0.5, 0.5) });
    // And beams high above, whose shadows have wide edges under a soft sun, on whatever stands there too.
    for (0..8) |index| _ = try stage.box(.{ @as(f32, @floatFromInt(index)) * 1.1 - 4.4, 2.6, 0 }, .{ 0.4, 0.1, 14 });
    return stage;
}

/// Its plain surfaces too are drawn by shaders for both suns, as all else is on a card that compiles quickly.
fn givePlainBoth(stage: *Stage) void {
    const lit = &stage.renderer.pipeline.lit;
    for (&lit.table) |*made| if (made.*) |pipeline| {
        pipeline_share.releaseRenderPipeline(pipeline);
        made.* = null;
    };
    lit.modules.deinit();
    for ([_]bool{ false, true }) |skinned| lit.modules.place(.hard, skinned).* = forward.createLitModule(stage.device.device, .both, skinned);
}

fn open(kinds: *lit_stage.Kinds) !void {
    try kinds.init();
    errdefer kinds.deinit();
    try kinds.files.dir.writeFile(std.testing.io, .{ .sub_path = "assets/water.wgsl", .data =
        \\fn surface(in: Surface) -> vec4<f32> {
        \\    var bed = in;
        \\    bed.world_position.y -= 0.1;
        \\    return vec4<f32>(0.5 * (direct_light(in) + direct_light(bed)), in.alpha);
        \\}
    });
}

test "a hard sun's own shaders have none of a soft one's rays, and the hard reads once" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ forward.main_shader_src, "fs_main_hdr" },
        .{ forward.skin_main_shader_src, "fs_main" },
        .{ surface_pipeline.module_src[0], "fs_surface_hdr" },
        .{ crowd_draw.main_source, "fs_impostor" },
        .{ shadow_contact.source, "fs_contact" },
    }) |each| try sun_asks_tests.expectHardAlone(arena, .{ .both = each[0], .hard = sun_asks.hardOnly(arena, each[0]).?, .entry = each[1] }, 1);
    try expectEqual(null, sun_asks.hardOnly(arena, forward.sky_shader_src));
}

test "a hard sun's own shaders draw everything it shades to the byte as those for both suns do" {
    try drawnAlike(&Thing.all, 3, .{
        .{ .height = 35, .way = 215, .maps = 1 },
        .{ .height = 20, .way = 125, .maps = 3 },
        .{ .height = 35, .way = 215, .maps = 2, .quality = .low },
    }, .off);
}

test "and so they do where light bounces" {
    _ = try headless.sharedDevice();
    // Direct3D 12's old compiler takes about four minutes for each of them there.
    const things: []const Thing = if (adapter_class.current().compilesSlowly()) &.{ .{ .kind = .plain }, .{ .kind = .custom } } else &Thing.all;
    try drawnAlike(things, 1, .{.{ .height = 35, .way = 215, .maps = 2 }}, .low);
}

fn drawnAlike(things: []const Thing, comptime count: usize, suns: [count]Sun, bounced: @FieldType(Stage, "bounced")) !void {
    var kinds: lit_stage.Kinds = undefined;
    try open(&kinds);
    defer kinds.deinit();
    var all_right = true;
    for (things) |thing| {
        var pictures: [2 * count][]u8 = undefined;
        var drawn: usize = 0;
        defer for (pictures[0..drawn]) |picture| allocator.free(picture);
        {
            const stage = try stageOf(&kinds, thing, false);
            defer stage.destroy();
            givePlainBoth(stage);
            stage.bounced = bounced;
            for (suns) |sun| for ([_]bool{ true, false }) |meets| {
                pictures[drawn] = try stage.draw(sun, meets);
                drawn += 1;
            };
        }
        const stage = try stageOf(&kinds, thing, true);
        defer stage.destroy();
        stage.bounced = bounced;
        for (suns, 0..) |sun, row| for ([_]bool{ true, false }, 0..) |meets, column| {
            const picture = try stage.draw(sun, meets);
            defer allocator.free(picture);
            const wrong = Light.between(pictures[row * 2 + column], picture);
            if (wrong.sum == 0 and std.mem.eql(u8, pictures[row * 2 + column], picture)) continue;
            all_right = false;
            std.debug.print("{s} under {any}, meeting {}: {d} levels apart, {d} at most\n", .{ thing.name(), sun, meets, wrong.sum, wrong.most });
        };
        // And that is what they were drawn with.
        try expectEqual(bounced != .off, stage.renderer.pipeline.probes);
        try expect(stage.renderer.pipeline.hardSunOnly());
        try expect(stage.renderer.pipeline.lit.modules.place(.both, false).* == null);
    }
    try expect(all_right);
}

/// Frames of a window until nothing is loaded or made behind them any more.
fn settle(stage: *Stage) !void {
    const builder = &stage.renderer.pipeline.builder;
    var patience: Patience = .start(std.testing.io, "the shaders made behind the frames");
    while (true) {
        try stage.frame();
        // As a window does. Without it the frames pile up on a card that is slower than the ones who order them, until it has no memory left.
        _ = wgpu.wgpuDevicePoll(stage.device.device, @intFromBool(true), null);
        if (stage.renderer.assets.pendingCount() == 0 and !builder.busy() and !builder.keepsBack() and builder.inHand() == 0 and stage.renderer.pipeline.ahead.expected.count() == 0) return stage.frame();
        _ = patience.due();
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
}

fn same(one: []const u8, other: []const u8) !void {
    if (std.mem.eql(u8, one, other)) return;
    const wrong = Light.between(one, other);
    std.debug.print("{d} levels apart, {d} at most\n", .{ wrong.sum, wrong.most });
    return error.AnotherPicture;
}

/// A shader that asks for another place keeps its hard edge on such a card (`ForwardPipeline.keepsHardSun`), and so does the ground (`height_ground.sunsOf`). All around it has its soft one.
fn eachOfTwo(pictures: [2][]u8, seen: []const u8) !void {
    var kept = [2]u32{ 0, 0 };
    for (0..seen.len / 4) |at| {
        const pixels = [_]u32{ std.mem.bytesToValue(u32, pictures[0][at * 4 ..][0..4]), std.mem.bytesToValue(u32, pictures[1][at * 4 ..][0..4]) };
        if (pixels[0] == pixels[1]) continue;
        const which = std.mem.findScalar(u32, &pixels, std.mem.bytesToValue(u32, seen[at * 4 ..][0..4])) orelse return error.AnotherPicture;
        kept[which] += 1;
    }
    errdefer std.debug.print("{any} pixels with a hard edge and with a soft one\n", .{kept});
    try expect(kept[0] > 500 and kept[1] > 50);
}

fn turnsSoft(thing: Thing, own: ?[]const u8, slowly: bool) !void {
    var kinds: lit_stage.Kinds = undefined;
    try open(&kinds);
    defer kinds.deinit();
    if (own) |text| try kinds.files.dir.writeFile(std.testing.io, .{ .sub_path = "assets/lit.wgsl", .data = text });
    const hard = Sun{ .height = 35, .way = 215, .maps = 3 };
    var soft = hard;
    soft.softness = 3;
    // Each as a card that compiles quickly has it at once. Where Windows draws in software water and the ground have their hard edge there as well.
    var right: [2][]u8 = undefined;
    var both_hard = false;
    {
        const stage = try stageOf(&kinds, thing, false);
        defer stage.destroy();
        both_hard = stage.renderer.pipeline.misreads_rays;
        right[0] = try stage.draw(hard, true);
        errdefer allocator.free(right[0]);
        right[1] = try stage.draw(soft, true);
    }
    defer for (right) |picture| allocator.free(picture);
    const apart = Light.between(right[0], right[1]);
    try expect(apart.most > 20);

    const stage = try stageOf(&kinds, thing, slowly);
    defer stage.destroy();
    stage.renderer.setAssetLoading(.background);
    try stage.shine(hard, true);
    try settle(stage);
    const before = try stage.shown();
    defer allocator.free(before);
    try same(right[0], before);

    // The frame in which it turns soft makes nothing and waits for nothing, and no shadow is missing: they have the edges of a hard sun.
    const asked = pipeline_share.asked;
    const waited = stage.renderer.pipeline.builder.waited_for;
    try stage.shine(soft, true);
    try stage.frame();
    try expectEqual(asked, pipeline_share.asked);
    try expectEqual(waited, stage.renderer.pipeline.builder.waited_for);
    const first = try stage.shown();
    defer allocator.free(first);
    const edges = Light.between(before, first);
    errdefer std.debug.print("the first picture of a soft sun: {d} levels from the last of a hard one, {d} at most\n", .{ edges.sum, edges.most });
    try expect(edges.sum * 20 < apart.sum);

    // Behind the frames all of them are made that this scene needs.
    try settle(stage);
    try expectEqual(asked, pipeline_share.asked);
    try expectEqual(waited, stage.renderer.pipeline.builder.waited_for);
    const after = try stage.shown();
    defer allocator.free(after);
    if (thing == .water and !both_hard) try eachOfTwo(right, after) else try same(right[1], after);

    // And they draw a hard one too.
    try stage.shine(hard, true);
    try stage.frame();
    try expectEqual(asked, pipeline_share.asked);
    const again = try stage.shown();
    defer allocator.free(again);
    try same(right[0], again);
}

test "where light bounces the ground keeps its hard edge where Windows draws in software, and is no darker for it" {
    var kinds: lit_stage.Kinds = undefined;
    try open(&kinds);
    defer kinds.deinit();
    const land = Thing{ .kind = .landscape };
    const hard = Sun{ .height = 35, .way = 215, .maps = 2 };
    var soft = hard;
    soft.softness = 3;
    var right: [2][]u8 = undefined;
    var alone: [2]Light = undefined;
    var misread = false;
    {
        const stage = try stageOf(&kinds, land, false);
        defer stage.destroy();
        misread = stage.renderer.pipeline.misreads_rays;
        for (&alone, [_]Sun{ hard, soft }) |*light, sun| {
            const without = try stage.draw(sun, true);
            defer allocator.free(without);
            light.* = .of(without);
        }
        stage.bounced = .low;
        right[0] = try stage.draw(hard, true);
        errdefer allocator.free(right[0]);
        right[1] = try stage.draw(soft, true);
    }
    defer for (right) |picture| allocator.free(picture);
    for (right, alone) |picture, without| {
        errdefer std.debug.print("{d} levels with the light that bounces, and {d} without it\n", .{ Light.of(picture).sum, without.sum });
        try expect(Light.of(picture).sum > without.sum);
    }

    const stage = try stageOn(&kinds, land, .windows_software);
    defer stage.destroy();
    // The same pictures before it: the light goes on from them.
    allocator.free(try stage.draw(soft, true));
    stage.bounced = .low;
    allocator.free(try stage.draw(hard, true));
    const seen = try stage.draw(soft, true);
    defer allocator.free(seen);
    if (misread) return same(right[1], seen);
    // The ground is most of the picture. The board, the ball and the beams on it have their soft edges.
    const from = [2]u64{ Light.between(right[0], seen).sum, Light.between(right[1], seen).sum };
    errdefer std.debug.print("{d} levels from the picture under a hard sun, and {d} from that under a soft one\n", .{ from[0], from[1] });
    try expect(from[0] > 0 and from[0] * 10 < from[1]);
}

fn allTurnSoft(things: []const Thing) !void {
    var all_right = true;
    for (things) |thing| turnsSoft(thing, null, true) catch |err| {
        if (err == error.SkipZigTest) return err;
        all_right = false;
        std.debug.print("{s}: {s}\n", .{ thing.name(), @errorName(err) });
    };
    try expect(all_right);
}

test "a sun that turns soft in play halts no frame and hides no shadow: surfaces and their layers" {
    try allTurnSoft(Thing.all[0..6]);
}

test "a sun that turns soft in play halts no frame and hides no shadow: the ground, bodies, crowds and games' own shaders" {
    try allTurnSoft(Thing.all[6..]);
}

test "a sun that turns soft in play: a shader that asks twice has its soft edges too" {
    try turnsSoft(.{ .kind = .custom }, asks_twice, true);
}

test "a sun that turns soft in play halts no frame and hides no shadow: plain surfaces on a card that compiles quickly" {
    try turnsSoft(.{ .kind = .plain }, null, false);
}

/// A mirror in a window, and in a still from it. Its probe came in the frame in which the sun turned soft, or once all was made for that sun.
fn mirrored(kinds: *lit_stage.Kinds, thing: Thing, at_once: bool) ![2][]u8 {
    const stage = try stageOf(kinds, thing, true);
    defer stage.destroy();
    const hard = Sun{ .height = 35, .way = 215, .maps = 3 };
    var soft = hard;
    soft.softness = 3;
    const mirror = try stage.box(.{ 0.2, 0.5, 0.2 }, .{ 0.9, 0.9, 0.9 });
    stage.world.getComponentMut(mirror, components.MaterialComponent).?.* = .{ .base_color = .{ 1, 1, 1, 1 }, .metallic = 1, .roughness = 0.05 };
    stage.renderer.setAssetLoading(.background);
    try stage.shine(hard, true);
    try settle(stage);
    try stage.shine(soft, true);
    if (!at_once) try settle(stage);
    const probe = try stage.world.createEntity();
    try stage.world.setComponent(probe, Transform, .{ .position = math.vec3(0.2, 1.4, 0.2) });
    try stage.world.setComponent(probe, components.ReflectionProbe, .{ .size = .{ 30, 30, 30, 0 }, .resolution = 128 });
    try stage.frame();
    try settle(stage);
    // A window takes one face of the probe a frame.
    for (0..8) |_| try stage.frame();
    // Once more with the soft edges, and no more.
    try expectEqual(@as(u64, if (at_once) 2 else 1), stage.renderer.probe_captures_total);
    const window = try stage.shown();
    errdefer allocator.free(window);
    return .{ window, try headless.renderToPixels(allocator, &stage.renderer, stage.device.instance, &stage.world, stage.view.camera(), 160, 90, 0, null) };
}

test "a mirror has a soft sun's shadows however soon after the sun turned soft its probe came" {
    var kinds: lit_stage.Kinds = undefined;
    try open(&kinds);
    defer kinds.deinit();
    // What is made as a lit variant, and what the builder makes.
    for ([_]Thing{ .{ .kind = .plain }, .{ .kind = .layered }, .{ .kind = .custom } }) |thing| {
        errdefer std.debug.print("{s}\n", .{thing.name()});
        const right = try mirrored(&kinds, thing, false);
        defer for (right) |picture| allocator.free(picture);
        const seen = try mirrored(&kinds, thing, true);
        defer for (seen) |picture| allocator.free(picture);
        for (right, seen) |one, other| try same(one, other);
    }
}

test "a game's shader that the compiler refuses with a soft sun's part goes on with a hard one's" {
    var kinds: lit_stage.Kinds = undefined;
    try open(&kinds);
    defer kinds.deinit();
    const hard = Sun{ .height = 35, .way = 215, .maps = 3 };
    var soft = hard;
    soft.softness = 3;
    var pictures: [2][]u8 = undefined;
    {
        const quick = try stageOf(&kinds, .{ .kind = .custom }, false);
        defer quick.destroy();
        pictures[0] = try quick.draw(hard, true);
        errdefer allocator.free(pictures[0]);
        pictures[1] = try quick.draw(soft, true);
    }
    defer for (pictures) |picture| allocator.free(picture);
    const stage = try stageOf(&kinds, .{ .kind = .custom }, true);
    defer stage.destroy();
    stage.renderer.setAssetLoading(.background);
    try stage.shine(hard, true);
    try settle(stage);
    const custom = &stage.renderer.custom_pipelines.get("assets/lit.wgsl").?.variant(false, false).*.?.pipelines;
    // In the place of a text that only this compiler refuses.
    custom.soft.?.allocator.free(custom.soft.?.source);
    custom.soft.?.source = try custom.soft.?.allocator.dupe(u8, "fn surface(in: Surface) -> vec4<f32> { return nonsense; }");
    gpu_errors.test_expects_errors = true;
    defer gpu_errors.test_expects_errors = false;
    try stage.shine(soft, true);
    try settle(stage);
    const dropped = gpu_errors.droppedSubmits();
    const asked = pipeline_share.asked;
    for (0..20) |_| try stage.frame();
    // The picture goes on, and nobody asks that compiler again.
    try expectEqual(dropped, gpu_errors.droppedSubmits());
    try expectEqual(asked, pipeline_share.asked);
    try expect(std.mem.indexOfScalar(bool, &custom.soft.?.refused, true) != null);
    const after = try stage.shown();
    defer allocator.free(after);
    // Its floor has the shadows it had, and what lies on it a soft sun's.
    try eachOfTwo(pictures, after);
}

/// What a thread that draws has compiled itself, and no worker for it.
const Own = struct {
    var names: [16][32]u8 = undefined;
    var count: usize = 0;

    fn note(label: []const u8) void {
        if (pipeline_share.ordered) return;
        if (count < names.len) {
            names[count] = @splat(0);
            @memcpy(names[count][0..@min(label.len, 32)], label[0..@min(label.len, 32)]);
        }
        count += 1;
    }
};

const Came = struct { thing: Thing, own: ?[]const u8 = null, wet: bool = false, draws: Draws = .direct3d };

/// A window under a hard sun and under a soft one, whose light that bounces is made behind its frames, through Direct3D 12: once all of it is there, no frame may have a shader to compile.
fn lightComesIn(cases: []const Came) !void {
    const shared = try headless.sharedDevice();
    // Nothing is there that an earlier test has made.
    pipeline_share.disable(shared.device);
    try pipeline_share.enable(shared.device, shared.instance);
    var kinds: lit_stage.Kinds = undefined;
    try open(&kinds);
    defer kinds.deinit();
    pipeline_share.before_compile = &Own.note;
    defer pipeline_share.before_compile = null;
    var all_right = true;
    for (cases) |case| for ([_]f32{ 0, 3 }) |softness| {
        // Where Windows draws in software each case is one of those already.
        if (case.draws == .windows_software and adapter_class.current().isWindowsSoftware()) continue;
        if (case.own) |text| try kinds.files.dir.writeFile(std.testing.io, .{ .sub_path = "assets/lit.wgsl", .data = text });
        const stage = try stageOn(&kinds, case.thing, case.draws);
        defer stage.destroy();
        if (case.wet) try stage.world.setComponent(stage.sky, components.Weather, .{ .begun = true, .wetness = 1 });
        stage.renderer.setAssetLoading(.background);
        stage.renderer.bounced.behind.patience = 0;
        // As a window has it before its first frame: else these come some time under a soft sun, with the light or without it.
        _ = stage.renderer.pipeline.sun_blocks.warmUp(true);
        stage.bounced = .low;
        try stage.shine(.{ .height = 35, .way = 215, .maps = 2, .softness = softness }, true);
        try stage.frame();
        // A graphics card has a soft sun's edges on the ground, with that light and without it, and from the first picture on.
        const ground = &stage.renderer.pipeline.ground;
        for (ground.keys[0..ground.built]) |key| try expectEqual(softness > 0 and !stage.renderer.pipeline.misreads_rays, key.soft_sun);
        var patience: Patience = .start(std.testing.io, "the light behind the frames");
        // The frame with which it comes in, and those in which it does.
        var with: usize = 0;
        while (with < 4) {
            Own.count = 0;
            try stage.frame();
            _ = wgpu.wgpuDevicePoll(stage.device.device, @intFromBool(true), null);
            with += @intFromBool(stage.renderer.pipeline.probes);
            if (with > 0 and Own.count > 0) {
                all_right = false;
                std.debug.print("{s}{s}, {t}, a sun {d} degrees wide: frame {d} with the light compiles {d} itself:", .{ case.thing.name(), if (case.wet) " in a weather" else "", case.draws, softness, with, Own.count });
                for (Own.names[0..@min(Own.count, Own.names.len)]) |*name| std.debug.print(" {s}", .{std.mem.sliceTo(name, 0)});
                std.debug.print("\n{s}\n", .{case.own orelse ""});
            }
            _ = patience.due();
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        // A shader that is refused has nothing to compile later either.
        try expectEqual(0, stage.renderer.custom_failures);
    };
    try expect(all_right);
}

const asks_once = "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(pbr_lighting(in), in.alpha); }\n";
const asks_twice = "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(0.5 * in.base_color * (direct_light(in) + direct_light(in)), in.alpha); }\n";

test "light_behind: the frame with which the light comes in compiles nothing: the ground" {
    try lightComesIn(&.{ .{ .thing = .{ .kind = .landscape } }, .{ .thing = .{ .kind = .landscape }, .draws = .windows_software } });
}

test "light_behind: the frame with which the light comes in compiles nothing: a game's own shaders" {
    try lightComesIn(&.{ .{ .thing = .{ .kind = .custom }, .own = asks_once }, .{ .thing = .{ .kind = .custom }, .own = asks_twice }, .{ .thing = .water }, .{ .thing = .{ .kind = .custom }, .own = asks_twice, .draws = .windows_software } });
}

test "light_behind: the frame with which the light comes in compiles nothing: a game's own shaders in a weather" {
    try lightComesIn(&.{ .{ .thing = .{ .kind = .custom }, .own = asks_once, .wet = true }, .{ .thing = .{ .kind = .custom }, .own = asks_twice, .wet = true }, .{ .thing = .{ .kind = .custom }, .own = asks_once, .wet = true, .draws = .windows_software } });
}

test "light_behind: the frame with which the light comes in compiles nothing: toon and worn surfaces" {
    try lightComesIn(&.{ .{ .thing = .{ .kind = .toon } }, .{ .thing = .{ .kind = .worn } }, .{ .thing = .contact } });
}
