//! **Detail levels on a real device** (docs/ASSETS.md → "Detail levels"): a
//! host that draws live gets fewer triangles with distance and the same
//! picture to within a few pixels' shading; a change shows no hole; the two
//! switches and a hand-made `Lod` win; a readback draws everything.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const detail_choice = @import("detail_choice.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const digest = @import("../harness/digest.zig");
const dense_models = @import("../harness/dense_models.zig");

const allocator = std.testing.allocator;
const size = 320;

/// A project with one statue in it, and a renderer that draws live.
const Rig = struct {
    tmp: std.testing.TmpDir,
    renderer: world_renderer.WorldRenderer,
    device: *headless.HeadlessDevice,
    world: World,
    statue: Entity,
    target: world_renderer.ColorTarget,

    fn init(sidecar: ?[]const u8) !Rig {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "assets");
        for (dense_models.models) |entry| {
            if (entry.family != .statue) continue;
            const bytes = try dense_models.glb(allocator, entry, 16);
            defer allocator.free(bytes);
            try tmp.dir.writeFile(io, .{ .sub_path = "assets/statue.glb", .data = bytes });
            break;
        }
        if (sidecar) |text| try tmp.dir.writeFile(io, .{ .sub_path = "assets/statue.glb.import.json", .data = text });
        try tmp.dir.createDirPath(io, "assets/shaders");
        try tmp.dir.writeFile(io, .{ .sub_path = "assets/shaders/lit.wgsl", .data = lit_wgsl });
        try tmp.dir.writeFile(io, .{ .sub_path = "assets/shaders/own_holes.wgsl", .data = own_holes_wgsl });
        const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
        defer allocator.free(root);

        const device = try headless.sharedDevice();
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        errdefer renderer.deinit();
        renderer.setAssetRoot(root);
        renderer.setAssetUse(.live);

        var world = World.init(allocator);
        errdefer world.deinit();
        const statue = try world.createNamedEntity("Statue");
        try world.setComponent(statue, Transform, Transform.ident);
        var mesh = components.MeshRenderer{};
        mesh.setMesh("assets/statue.glb");
        try world.setComponent(statue, components.MeshRenderer, mesh);
        const sun = try world.createNamedEntity("Sun");
        try world.setComponent(sun, Transform, Transform.ident);
        try world.setComponent(sun, components.LightComponent, .{ .kind = .directional });
        return .{ .tmp = tmp, .renderer = renderer, .device = device, .world = world, .statue = statue, .target = try .create(device.device, size, size) };
    }

    /// A face in a project of 1.0 in the statue's place, its middle where the camera looks.
    fn initFace(self: *Rig, bytes: []const u8, wears: bool) !void {
        self.* = try .init(null);
        errdefer self.deinit();
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/face.glb", .data = bytes });
        self.world.wears_every_shape = false;
        self.world.getComponentMut(self.statue, components.MeshRenderer).?.setMesh("assets/face.glb");
        try self.world.setComponent(self.statue, Transform, .{ .position = math.vec3(0, 0.2, 0) });
        if (wears) try self.world.setComponent(self.statue, components.Morph, .{ .weights = .{ 1, 0.7, 0, 1 }, .more_weights = .{ 0.5, 0, 1, 0 } });
    }

    fn deinit(self: *Rig) void {
        self.target.deinit();
        self.world.deinit();
        self.renderer.deinit();
        self.tmp.cleanup();
    }

    fn live(self: *Rig, distance: f32) ![]u8 {
        try self.renderer.render(&self.world, view(distance).camera(), &self.target, 0);
        return headless.readback(allocator, self.device.instance, self.device.device, self.device.queue, &self.target);
    }

    fn still(self: *Rig, distance: f32) ![]u8 {
        return headless.renderToPixels(allocator, &self.renderer, self.device.instance, &self.world, view(distance).camera(), size, size, 0, null);
    }

    fn triangles(self: *Rig, distance: f32) !u64 {
        // Away for longer than a frame: no fade from where it was.
        for (0..3) |_| self.renderer.detail.choices.begin();
        const pixels = try self.live(distance);
        allocator.free(pixels);
        return self.renderer.frameStats().triangles;
    }
};

fn view(distance: f32) world_renderer.EntityCamera {
    return .{ .pos = .{ 0, 1.2, distance, 0 }, .forward = .{ 0, 0, -1, 0 }, .up = .{ 0, 1, 0, 0 }, .fov_y = 0.5, .near = 0.1, .far = 2000 };
}

/// Pixels where two pictures differ by more than `most` in some channel, and
/// the largest difference.
fn apart(left: []const u8, right: []const u8, most: u8) struct { count: usize, worst: u8 } {
    var count: usize = 0;
    var worst: u8 = 0;
    var at: usize = 0;
    while (at < left.len) : (at += 4) {
        var here: u8 = 0;
        for (left[at..][0..3], right[at..][0..3]) |a, b| here = @max(here, @max(a, b) - @min(a, b));
        worst = @max(worst, here);
        count += @intFromBool(here > most);
    }
    return .{ .count = count, .worst = worst };
}

test "detail: a live host draws fewer triangles with distance, and what it draws looks the same" {
    var rig = try Rig.init(null);
    defer rig.deinit();
    const full = try rig.triangles(2);
    var last = full;
    for ([_]f32{ 2, 10, 25, 60, 150, 400 }) |distance| {
        const drawn = try rig.triangles(distance);
        const shown = try rig.live(distance);
        defer allocator.free(shown);
        const whole = try rig.still(distance);
        defer allocator.free(whole);
        try std.testing.expectEqual(full, rig.renderer.frameStats().triangles);
        const off = apart(shown, whole, 24);
        try std.testing.expect(drawn <= last);
        // Measured: 19 pixels of 102,400 at 25 m, fewer beyond; none off by more than 81 of 255.
        try std.testing.expect(off.count < 60 and off.worst < 128);
        last = drawn;
    }
    try std.testing.expect(last * 20 < full);
}

test "detail: a change is a cross-fade without a hole, and settles" {
    var rig = try Rig.init(null);
    defer rig.deinit();
    const near = try rig.triangles(20);
    // Back off slowly until the statue starts to change.
    var distance: f32 = 20;
    var changing = false;
    while (distance < 120 and !changing) : (distance *= 1.05) {
        const pixels = try rig.live(distance);
        allocator.free(pixels);
        changing = rig.renderer.frameStats().triangles > near;
    }
    try std.testing.expect(changing);
    for (0..detail_choice.fade_frames + 2) |_| {
        const pixels = try rig.live(distance);
        defer allocator.free(pixels);
        const whole = try rig.still(distance);
        defer allocator.free(whole);
        // A hole would show the sky through the statue: a large difference
        // in the middle of it.
        const off = apart(pixels, whole, 48);
        try std.testing.expect(off.count < 20);
    }
    const pixels = try rig.live(distance);
    allocator.free(pixels);
    try std.testing.expect(rig.renderer.frameStats().triangles < near);
}

/// Pixels that are not the empty corner's colour.
fn covered(pixels: []const u8) f32 {
    var count: f32 = 0;
    var at: usize = 0;
    while (at < pixels.len) : (at += 4) {
        if (!std.mem.eql(u8, pixels[at..][0..4], pixels[0..4])) count += 1;
    }
    return count;
}

test "detail: while one level fades into another, each draws its own share of the pixels" {
    try expectSharedPixels(null);
}

test "detail: the levels of a varnished model share the pixels too" {
    // A surface with layers has a fragment shader of its own.
    try expectSharedPixels(.{ .clearcoat = 1, .clearcoat_roughness = 0.2 });
}

/// The engine's light, which throws pixels away itself, after the fade has.
const lit_wgsl = "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(pbr_lighting(in), in.alpha); }\n";

/// A surface with holes of its own, none of them on the statue.
const own_holes_wgsl =
    \\fn surface(in: Surface) -> vec4<f32> {
    \\    if (in.world_position.y < -100.0) { discard; }
    \\    return vec4<f32>(pbr_lighting(in), in.alpha);
    \\}
    \\
;

test "detail: the levels of a model with a shader of its own share the pixels too" {
    for ([_][]const u8{ "assets/shaders/lit.wgsl", "assets/shaders/own_holes.wgsl" }) |shader| {
        var worn: components.MaterialComponent = .{};
        worn.setShader(shader);
        try expectSharedPixels(worn);
    }
}

/// The statue halfway from one level to the next, in a renderer warmed up as a
/// game's is: there a mesh that is not fading is drawn without a `discard`
/// (`LitVariant.holes`), and one that is must not be.
fn expectSharedPixels(material: ?components.MaterialComponent) !void {
    var rig = try Rig.init(null);
    defer rig.deinit();
    rig.renderer.warmUp();
    if (material) |worn| try rig.world.setComponent(rig.statue, components.MaterialComponent, worn);
    const near = try rig.triangles(20);
    var distance: f32 = 20;
    while (distance < 120 and rig.renderer.frameStats().triangles <= near) : (distance *= 1.05) {
        const pixels = try rig.live(distance);
        allocator.free(pixels);
    }
    for (0..detail_choice.fade_frames / 4) |_| {
        const pixels = try rig.live(distance);
        allocator.free(pixels);
    }
    const still = try rig.still(distance);
    defer allocator.free(still);
    const whole = covered(still);

    // The leaving level alone, then the coming one.
    var levels: std.ArrayList(*u32) = .empty;
    defer levels.deinit(allocator);
    var models = rig.renderer.assets.meshes.valueIterator();
    const mesh = &models.next().?.*.?.buffers[0];
    try levels.append(allocator, &mesh.index_count);
    for (mesh.levels[0..mesh.level_count]) |*level| try levels.append(allocator, &level.index_count);
    var shares: std.ArrayList(f32) = .empty;
    defer shares.deinit(allocator);
    {
        const pixels = try rig.live(distance);
        allocator.free(pixels);
    }
    var drawn: [2]usize = undefined;
    var found: usize = 0;
    for (rig.renderer.draws.items) |draw| {
        for (levels.items, 0..) |count, index| {
            if (count.* != draw.index_count) continue;
            try std.testing.expect(found < 2);
            drawn[found] = index;
            found += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), found);
    for (drawn) |one| {
        const other = levels.items[if (one == drawn[0]) drawn[1] else drawn[0]];
        const held = other.*;
        // One triangle of it: an index buffer cannot be bound empty.
        other.* = 3;
        defer other.* = held;
        // Changed in the cache behind its back, so nothing else would tell.
        rig.renderer.forgetKept();
        const pixels = try rig.live(distance);
        defer allocator.free(pixels);
        try shares.append(allocator, covered(pixels) / whole);
    }
    // One frame, a sixteenth, passed between the two.
    for (shares.items) |share| try std.testing.expect(share > 0.2 and share < 0.8);
    try std.testing.expectApproxEqAbs(@as(f32, 1), shares.items[0] + shares.items[1], 0.12);
}

test "detail: the import setting, the entity's switch and a hand-made Lod each keep the full mesh" {
    var rig = try Rig.init(null);
    defer rig.deinit();
    const full = try rig.triangles(2);
    try std.testing.expect(try rig.triangles(100) < full);
    rig.world.getComponentMut(rig.statue, components.MeshRenderer).?.detail_levels = false;
    try std.testing.expectEqual(full, try rig.triangles(100));
    rig.world.getComponentMut(rig.statue, components.MeshRenderer).?.detail_levels = true;
    try rig.world.setComponent(rig.statue, components.Lod, .{ .distance1 = 1000 });
    try std.testing.expectEqual(full, try rig.triangles(100));

    var kept = try Rig.init("{\"detail_levels\": false}");
    defer kept.deinit();
    try std.testing.expectEqual(full, try kept.triangles(100));
}

test "detail: the simulation's digest is the same whatever is drawn" {
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var rig = try Rig.init(null);
    defer rig.deinit();
    const before = digest.worldDigest(&rig.world, &registry);
    _ = try rig.triangles(100);
    try std.testing.expectEqual(before, digest.worldDigest(&rig.world, &registry));
    rig.world.getComponentMut(rig.statue, components.MeshRenderer).?.detail_levels = false;
    _ = try rig.triangles(100);
    try std.testing.expectEqual(before, digest.worldDigest(&rig.world, &registry));
}

/// `glb` with the first `kept` shapes of every part, as 1.0 read it.
fn firstShapes(glb: []const u8, kept: usize) ![]u8 {
    const gltf = @import("../assets/gltf.zig");
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const json_len = std.mem.readInt(u32, glb[12..16], .little);
    var root = try std.json.parseFromSliceLeaky(std.json.Value, arena, glb[20..][0..json_len], .{});
    for (root.object.get("meshes").?.array.items) |*mesh| {
        for (mesh.object.get("primitives").?.array.items) |*part| {
            const targets = part.object.getPtr("targets") orelse continue;
            targets.array.items.len = @min(targets.array.items.len, kept);
        }
        if (mesh.object.getPtr("weights")) |weights| weights.array.items.len = @min(weights.array.items.len, kept);
        if (mesh.object.getPtr("extras")) |extras| if (extras.object.getPtr("targetNames")) |names| {
            names.array.items.len = @min(names.array.items.len, kept);
        };
    }
    return gltf.encodeGlb(allocator, try std.json.Stringify.valueAlloc(arena, root, .{}), glb[20 + json_len + 8 ..]);
}

test "detail: a face with more than 64 shapes in a project of 1.0 is no further from its full mesh than 1.0 had it" {
    const face_fixture = @import("../assets/face_fixture.zig");
    const all = try face_fixture.glb(allocator, .{ .detail = 48, .skinned = false });
    defer allocator.free(all);
    const first = try firstShapes(all, 64);
    defer allocator.free(first);
    for ([_]bool{ false, true }) |wears| {
        var rigs: [2]Rig = undefined;
        try rigs[0].initFace(first, wears);
        defer rigs[0].deinit();
        try rigs[1].initFace(all, wears);
        defer rigs[1].deinit();
        var fewest: u64 = std.math.maxInt(u64);
        for ([_]f32{ 3, 4.6, 7, 11, 18, 34, 67, 130 }) |distance| {
            var off: [2]usize = undefined;
            const whole = try rigs[1].still(distance);
            defer allocator.free(whole);
            for (&rigs, &off) |*rig, *count| {
                fewest = @min(fewest, try rig.triangles(distance));
                const shown = try rig.live(distance);
                defer allocator.free(shown);
                count.* = apart(shown, whole, 24).count;
            }
            errdefer std.debug.print("[detail] {d} m: {d} pixels off in 1.0, {d} now\n", .{ distance, off[0], off[1] });
            // Measured over 92 distances and faces: at most 81 of 102,400 pixels then, 8 now.
            try std.testing.expect(off[1] <= off[0] + 4 and off[1] < 20);
        }
        try std.testing.expect(fewest < 1000);
    }
}
