//! **What must not take the copies of a model off the fast path**
//! (`kept_models.zig`, docs/RENDERING.md → "Copies drawn one by one"): with a
//! streamed picture, and with a decal on them, they are drawn from what is kept
//! of them, and the picture is the one with every copy a draw of its own. What
//! does take them off it is told.
const std = @import("std");
const headless = @import("headless.zig");
const copies_apart = @import("copies_apart.zig");
const frame_costs = @import("frame_costs.zig");
const reference_picture = @import("reference_picture.zig");
const texture_stream = @import("texture_stream.zig");
const world_renderer = @import("world_renderer.zig");
const Yard = @import("texture_stream_render_tests.zig").Yard;
const say = @import("texture_stream_render_tests.zig").say;
const writePicture = @import("texture_stream_render_tests.zig").writePicture;
const components = @import("../components/mod.zig");
const dense_models = @import("../harness/dense_models.zig");
const component_meta = @import("../ecs/component_meta.zig");
const places = @import("../assets/places.zig");
const math = @import("../math/vec.zig");
const Entity = @import("../ecs/world.zig").Entity;
const Transform = @import("../math/transform.zig").Transform;

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const name = "assets/crate.glb";
const spots = "assets/crates.places";

/// `count` crates in rows before the camera, each turned and scaled another
/// way, with the picture of the wall, which is gone.
fn stack(yard: *Yard, count: usize) !Entity {
    const bytes = for (dense_models.models) |entry| {
        if (entry.family == .crate) break try dense_models.glb(allocator, entry, 16);
    } else unreachable;
    defer allocator.free(bytes);
    try yard.tmp.dir.writeFile(io, .{ .sub_path = name, .data = bytes });
    const transforms = try allocator.alloc(Transform, count);
    defer allocator.free(transforms);
    var prng = std.Random.DefaultPrng.init(5);
    const random = prng.random();
    for (transforms, 0..) |*transform, index| {
        const column: f32 = @floatFromInt(index % 7);
        const row: f32 = @floatFromInt(index / 7);
        transform.* = Transform.ident.withScale(0.5 + random.float(f32)).withRotation(math.vec3_up, random.float(f32) * 6)
            .translate(.{ column * 2.2 - 6.6, 0, -3.2 - row * 2.6, 0 });
    }
    const file = try places.encode(allocator, transforms);
    defer allocator.free(file);
    try yard.tmp.dir.writeFile(io, .{ .sub_path = spots, .data = file });

    yard.world.destroyEntity(yard.named("Near"));
    const crates = try yard.world.createNamedEntity("Crates");
    try yard.world.setComponent(crates, Transform, .ident);
    var set = components.ModelScatter{ .mesh = comptime component_meta.fixedString(256, name), .mesh_len = name.len };
    set.setPlaces(spots);
    try yard.world.setComponent(crates, components.ModelScatter, set);
    var look = components.MaterialComponent{ .roughness = 0.7 };
    look.setBaseColorTexture("assets/near.png");
    try yard.world.setComponent(crates, components.MaterialComponent, look);
    return crates;
}

const Asked = struct { level: u32, cover: f32 };

/// What the draws ask of the crates' picture.
fn asked(yard: *const Yard) Asked {
    const stream = yard.renderer.assets.stream.?;
    for (stream.records.items, stream.items.items) |record, *item| {
        if (std.mem.indexOf(u8, record.key, "near.png") != null) return .{ .level = item.need, .cover = item.cover };
    }
    unreachable;
}

const Live = struct {
    yard: *Yard,
    target: world_renderer.ColorTarget,

    fn init(yard: *Yard) !Live {
        const shared = try headless.sharedDevice();
        return .{ .yard = yard, .target = try .create(shared.device, yard.size[0], yard.size[1]) };
    }

    /// Frames until each draw has what it asks for and nothing of an earlier
    /// view is remembered, and the last of them.
    fn picture(self: *Live) ![]u8 {
        for (0..texture_stream.patience + 8) |_| try self.yard.frame(&self.target);
        const shared = try headless.sharedDevice();
        return headless.readback(allocator, shared.instance, shared.device, shared.queue, &self.target);
    }

    /// The same with each copy a draw of its own.
    fn oneByOne(self: *Live) ![]u8 {
        const growth = &self.yard.renderer.height_scatter.growth;
        const most = growth.most_picks;
        growth.most_picks = 1;
        defer growth.most_picks = most;
        const out = try self.picture();
        errdefer allocator.free(out);
        try expectEqual(copies_apart.Why.too_many, self.yard.renderer.height_scatter.models.apart.list.items[0].why);
        try expectEqual(0, growth.picks.items.len);
        return out;
    }

    fn expectFast(self: *const Live) !void {
        const scatter = &self.yard.renderer.height_scatter;
        for (scatter.models.apart.list.items) |*told| {
            std.debug.print("the copies are drawn one by one: {s}\n", .{@tagName(told.why)});
            return error.OneByOne;
        }
        try expect(scatter.growth.picks.items.len > 10);
    }
};

/// The way of an eye that has turned by `angle`, looking a little down.
fn turnedBy(angle: f32) [4]f32 {
    return .{ @sin(angle), -0.3, -@cos(angle), 0 };
}

const views = [_]struct { eye: [3]f32, forward: [3]f32 }{
    .{ .eye = .{ 0, 1.6, 0 }, .forward = .{ 0, -0.2, -0.98 } },
    // Right before one, along the rows, and from far above.
    .{ .eye = .{ 0.2, 0.7, -2.2 }, .forward = .{ 0, 0, -1 } },
    .{ .eye = .{ -12, 1.5, -9 }, .forward = .{ 1, 0, 0 } },
    .{ .eye = .{ -9, 30, 25 }, .forward = .{ 0.25, -0.65, -0.72 } },
};

test "ModelScatter: copies with a streamed picture stay on the fast path, and it has the levels they show" {
    var yard = try Yard.init();
    defer yard.deinit();
    errdefer say(&yard.renderer.assets);
    yard.renderer.setAssetUse(.measured);
    _ = try stack(&yard, 70);
    yard.streamIn(4);
    var live = try Live.init(&yard);
    defer live.target.deinit();
    var levels = std.EnumSet(enum { whole, fewer }).empty;
    for (views) |view| {
        yard.stand(view.eye, view.forward);
        const fast = try live.picture();
        defer allocator.free(fast);
        try live.expectFast();
        const by_all = asked(&yard);
        const reused = yard.renderer.height_scatter.models.reused;
        try yard.frame(&live.target);
        // A view that stands still asks on without choosing anew.
        try expect(yard.renderer.height_scatter.models.reused > reused);

        const slow = try live.oneByOne();
        defer allocator.free(slow);
        const by_each = asked(&yard);
        try expectEqual(by_each.level, by_all.level);
        try expect(by_all.cover > by_each.cover * 0.5 and by_all.cover < by_each.cover * 2);
        try reference_picture.expectSame(slow, fast);
        levels.insert(if (by_all.level == 0) .whole else .fewer);
    }
    // The views are apart enough to tell.
    try expectEqual(2, levels.count());
}

test "ModelScatter: copies in a shader of the game's own are kept while their picture comes, and it gets every level where memory is tight" {
    var yard = try Yard.init();
    defer yard.deinit();
    errdefer say(&yard.renderer.assets);
    yard.renderer.setAssetUse(.measured);
    const shared = try headless.sharedDevice();
    yard.renderer.setInstance(shared.instance);
    const crates = try stack(&yard, 70);
    const file = "assets/shaders/plain.wgsl";
    try yard.tmp.dir.createDirPath(io, "assets/shaders");
    try yard.tmp.dir.writeFile(io, .{ .sub_path = file, .data = "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(in.base_color.rgb, 1.0); }\n" });
    yard.world.getComponentMut(crates, components.MaterialComponent).?.setShader(file);
    // Far off, where a shader the engine knew would show few of the levels.
    const eye = [3]f32{ -9, 30, 25 };
    yard.stand(eye, .{ 0.25, -0.65, -0.72 });
    // Right behind the eye, each showing a part of a picture of its own, and more
    // of them than there is room for beside the crates'.
    inline for (0..5) |index| {
        const picture = std.fmt.comptimePrint("behind{d}", .{index});
        try writePicture(yard.tmp.dir, picture, 20 + index, false);
        const aside: f32 = @floatFromInt(index);
        try Yard.hang(&yard.world, picture, "cube", "assets/" ++ picture ++ ".png", "", .{ 0.1, 0.1 }, .{ .position = math.vec3(eye[0] + aside * 1.5 - 3, eye[1] + 1.5, eye[2] + 2), .scale = math.vec3(1.4, 1.4, 0.2) });
    }
    yard.streamIn(4);
    var live = try Live.init(&yard);
    defer live.target.deinit();
    const models = &yard.renderer.height_scatter.models;
    // Longer than a picture that nobody asks for keeps its levels.
    for (0..texture_stream.lasting + texture_stream.patience) |_| {
        try yard.frame(&live.target);
        try live.expectFast();
        try expectEqual(70, models.written);
    }
    try expectEqual(0, asked(&yard).level);
    try expectEqual(0, yard.color("near").stream.?.texture.?.top);
    // Room was tight: what is behind the eye goes without.
    const numbers = yard.renderer.assets.stream.?.numbers();
    try expect(numbers.wanted > numbers.room);
    const fast = try live.picture();
    defer allocator.free(fast);
    const slow = try live.oneByOne();
    defer allocator.free(slow);
    try reference_picture.expectSame(slow, fast);
}

test "ModelScatter: a decal on the copies leaves them on the fast path, and lies on them as on every other mesh" {
    var yard = try Yard.init();
    defer yard.deinit();
    yard.renderer.setAssetUse(.measured);
    _ = try stack(&yard, 70);
    const mark = try yard.world.createNamedEntity("Mark");
    try yard.world.setComponent(mark, Transform, .{ .position = math.vec3(0.5, 0.5, -5) });
    try yard.world.setComponent(mark, components.Decal, .{ .size = math.vec3(5, 3, 5), .color = .{ 0.2, 0.9, 1, 1 }, .normal_fade = 0 });
    var live = try Live.init(&yard);
    defer live.target.deinit();
    for (views[0..2]) |view| {
        yard.stand(view.eye, view.forward);
        yard.world.getComponentMut(mark, components.Decal).?.lit = false;
        const bare = try live.picture();
        defer allocator.free(bare);
        try live.expectFast();
        // One that is not lit asks nothing of what it lies on.
        try expectEqual(0, yard.renderer.decal_marks.list.items.len);
        yard.world.getComponentMut(mark, components.Decal).?.lit = true;
        const fast = try live.picture();
        defer allocator.free(fast);
        try live.expectFast();
        const known = yard.renderer.decal_marks.list.items.len;
        try expect(known > 1);
        try expect(!std.mem.eql(u8, bare, fast));
        const slow = try live.oneByOne();
        defer allocator.free(slow);
        try expectEqual(yard.renderer.decal_marks.list.items.len, known);
        try reference_picture.expectSame(slow, fast);
    }
}

test "ModelScatter: the shadows of the copies stand while the camera turns, and are the right ones" {
    try expectStandingShadows(.directional);
}

test "ModelScatter: a lamp that stands keeps the shadows of the copies while the camera turns" {
    try expectStandingShadows(.point);
}

fn expectStandingShadows(light: components.LightKind) !void {
    var yard = try Yard.init();
    defer yard.deinit();
    yard.renderer.setAssetUse(.measured);
    const crates = try stack(&yard, 70);
    if (light != .directional) {
        yard.world.destroyEntity(yard.named("Sun"));
        const lamp = try yard.world.createNamedEntity("Lamp");
        try yard.world.setComponent(lamp, Transform, Transform.ident.translate(.{ 1.1, 3, 0.4, 0 }));
        try yard.world.setComponent(lamp, components.LightComponent, .{ .kind = light, .intensity = 30, .range = 9 });
    }
    // The eye stands in the middle of them: with every turn others are seen, and others throw into the picture.
    yard.world.getComponentMut(crates, Transform).?.position = math.vec3(0, 0, 14);
    var live = try Live.init(&yard);
    defer live.target.deinit();
    const models = &yard.renderer.height_scatter.models;
    yard.stand(.{ 0, 1.6, 0 }, turnedBy(0)[0..3].*);
    allocator.free(try live.picture());
    try live.expectFast();
    // The first turn tells the shadow maps of the casters of every direction. A map draws what comes in at its
    // edge with any turn, so what is counted is what they are told, not what they draw.
    yard.camera.forward = turnedBy(0.3);
    for (0..2) |_| try yard.frame(&live.target);
    const told = &yard.renderer.kept.table.throwers.changes;
    const heard = told.count;
    try expect(heard > 0);
    const chosen = models.selected;
    for (2..21) |turn| {
        yard.camera.forward = turnedBy(@as(f32, @floatFromInt(turn)) * 0.3);
        for (0..2) |_| try yard.frame(&live.target);
        errdefer std.debug.print("turn {d}: the shadow maps were told of {d} changes\n", .{ turn, told.count - heard });
        try expectEqual(heard, told.count);
    }
    try expect(models.selected > chosen);

    // The shadows are those of copies that are drawn one by one, from here too.
    const kept = try live.picture();
    defer allocator.free(kept);
    try live.expectFast();
    try expectEqual(heard, told.count);
    const slow = try live.oneByOne();
    defer allocator.free(slow);
    try reference_picture.expectSame(slow, kept);

    // From far away none of them casts, and the maps are told.
    allocator.free(try live.picture());
    const before = told.count;
    yard.camera.pos[0] += 200;
    for (0..2) |_| try yard.frame(&live.target);
    try expect(told.count > before);
}

test "ModelScatter: where no shadow map is kept, no more copies cast while the camera turns" {
    // A map draws copies with holes and those of a lamp that moves in every frame: more of them would only cost.
    const Case = enum { kept, holes, lamp_turns, sun_and_lamp_turns, maps_drawn_anew };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("the case is {t}\n", .{case});
        var yard = try Yard.init();
        defer yard.deinit();
        yard.renderer.setAssetUse(.measured);
        const crates = try stack(&yard, 280);
        yard.world.getComponentMut(crates, Transform).?.position = math.vec3(0, 0, 54);
        if (case == .holes) yard.world.getComponentMut(crates, components.MaterialComponent).?.alpha_mode = .cutout;
        if (case == .maps_drawn_anew) yard.renderer.keep_shadow_maps = false;
        const lamp = if (case == .lamp_turns or case == .sun_and_lamp_turns) try yard.world.createNamedEntity("Lamp") else null;
        if (lamp) |entity| {
            if (case == .lamp_turns) yard.world.destroyEntity(yard.named("Sun"));
            try yard.world.setComponent(entity, Transform, .ident);
            try yard.world.setComponent(entity, components.LightComponent, .{ .kind = .spot, .intensity = 20, .range = 15 });
        }
        var live = try Live.init(&yard);
        defer live.target.deinit();
        yard.stand(.{ 0, 1.6, 0 }, turnedBy(0)[0..3].*);
        allocator.free(try live.picture());
        try live.expectFast();
        // An eye that also moves, by less than can be seen, has only those cast that throw into the picture.
        var cast: [2]u64 = @splat(0);
        for (&cast, [_]f32{ 0, 1e-4 }) |*count, step| for (0..14) |turn| {
            const angle = 0.45 * @as(f32, @floatFromInt(turn));
            yard.camera.forward = turnedBy(angle);
            yard.camera.pos[0] += step;
            if (lamp) |entity| yard.world.getComponentMut(entity, Transform).?.* = Transform.ident.withRotation(math.vec3_up, -angle).translate(.{ 0, 1.6, 0, 0 });
            try yard.frame(&live.target);
            for (yard.renderer.height_scatter.models.jobs.items) |*job| {
                if (job.draw.cast_shadows) count.* += job.draw.instance_count;
            }
        };
        errdefer std.debug.print("{d} copies cast in the turns, {d} where the eye moves too\n", .{ cast[0], cast[1] });
        try expect(cast[1] > 0);
        if (case == .kept) try expect(cast[0] * 4 > cast[1] * 5) else try expect(cast[0] * 50 <= cast[1] * 51);
    }
}

test "ModelScatter: copies that are drawn one by one are told, with the reason" {
    var yard = try Yard.init();
    defer yard.deinit();
    yard.renderer.setAssetUse(.measured);
    const crates = try stack(&yard, copies_apart.worth_saying);
    var live = try Live.init(&yard);
    defer live.target.deinit();
    allocator.free(try live.picture());
    try live.expectFast();
    try expectEqual(0, yard.renderer.height_scatter.models.apart.said.count());
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    // Kept, they are a row of their ModelScatter's.
    const kept = try frame_costs.collect(&yard.renderer, arena_state.allocator(), &yard.world, .{ .camera = yard.camera.camera(), .width = yard.size[0], .height = yard.size[1] });
    try expectEqual(0, kept.apart.len);
    var rows: usize = 0;
    for (kept.drawn) |*drawn| {
        try expect(drawn.sort != .scattered);
        if (drawn.sort != .copies) continue;
        rows += 1;
        try expectEqual(crates, drawn.who.entity.?);
        try std.testing.expectEqualStrings("Crates", drawn.who.name);
        try expect(drawn.triangles > 500);
    }
    try expectEqual(1, rows);

    yard.world.getComponentMut(crates, components.MaterialComponent).?.alpha = 0.5;
    allocator.free(try live.picture());
    const apart = &yard.renderer.height_scatter.models.apart;
    try expect(apart.said.contains(.see_through));
    const picture = try frame_costs.collect(&yard.renderer, arena_state.allocator(), &yard.world, .{ .camera = yard.camera.camera(), .width = yard.size[0], .height = yard.size[1] });
    try expectEqual(1, picture.apart.len);
    try std.testing.expectEqualStrings("Crates", picture.apart[0].who.name);
    try expectEqual(copies_apart.worth_saying, picture.apart[0].who.copies);
    try std.testing.expectEqualStrings("their material is see-through", picture.apart[0].why);
}
