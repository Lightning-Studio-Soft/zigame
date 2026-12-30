//! **The debug draw reaches the picture** (docs/TESTING.md → "Seeing a collider in a screenshot"), measured on a real
//! device through the door the agent uses: `ops.screenshot` with a
//! `debug_draw`, rendered by `headless.SessionRenderer`, read back from the
//! PNG it wrote. `debug_draw/builder_tests.zig` pins where every vertex goes;
//! this file pins that those vertices are what the picture shows — at the
//! collider and not at the mesh, in 3D and in 2D, contacts included — that
//! nothing asked is the frame before, and what the pass costs.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const ops_mod = @import("../ops/ops.zig");
const api = @import("../ops/api.zig");
const project_mod = @import("../project/project.zig");
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");
const debug_draw = @import("../debug_draw/debug_draw.zig");
const bench = @import("../harness/bench.zig");
const reference_picture = @import("reference_picture.zig");

const Session = ops_mod.Session;
const Vec = math.Vec;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

const shot_width: u32 = 320;
const shot_height: u32 = 240;

/// An `empty` project in a temporary folder, with a camera the tests aim
/// with, rendered by a `SessionRenderer` on the shared device.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    renderer: headless.SessionRenderer,

    fn init() !*Fixture {
        const device = try headless.sharedDevice();
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &path_buffer);
        const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try project_mod.Project.createWithOptions(allocator, root, "empty", "Debug", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        self.* = .{ .tmp = tmp, .root = root, .session = session, .renderer = try headless.SessionRenderer.initOn(allocator, device, root) };
        session.setRenderer(self.renderer.renderer());
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.session.setRenderer(null);
        self.renderer.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    fn spawn(self: *Fixture, name: []const u8, transform: Transform) !u32 {
        const world = &self.session.world;
        const entity = try world.createNamedEntity(name);
        try world.setComponent(entity, Transform, transform);
        return entity;
    }

    /// A camera at `position` looking down -Z (the scene's game camera), and a
    /// sun so a mesh is lit.
    fn frame(self: *Fixture, position: Vec, orthographic: bool) !void {
        const camera = try self.spawn("Camera", .{ .position = position });
        try self.session.world.setComponent(camera, components.CameraComponent, .{
            .mode = if (orthographic) .orthographic else .perspective,
            .ortho_size = 3,
            .fov = 50,
        });
        const sun = try self.spawn("Sun", Transform.ident.withRotation(math.vec3_right, math.toRadians(-45)));
        try self.session.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 3, .cast_shadows = false });
    }

    /// `ops.screenshot` with `debug`, read back as RGBA pixels.
    fn shot(self: *Fixture, debug: ?api.DebugDraw) !png.Image {
        const path = ".zigame/screenshots/debug-draw-test.png";
        try self.session.ops().screenshot(.{ .path = path, .width = shot_width, .height = shot_height, .debug_draw = debug });
        const bytes = try self.session.project.readFile(allocator, path, 64 << 20);
        defer allocator.free(bytes);
        return png.decode(allocator, bytes);
    }

    /// Where `point` lands in the shot, through the scene's own camera.
    fn pixelOf(self: *Fixture, point: Vec) [2]usize {
        var camera = world_renderer.gameCamera(&self.session.world);
        const aspect = @as(f32, @floatFromInt(shot_width)) / @as(f32, @floatFromInt(shot_height));
        const view = debug_draw.View.init(camera.viewMatrix(), camera.projectionMatrix(aspect), @floatFromInt(shot_width), @floatFromInt(shot_height));
        const at = view.project(point).?;
        return .{
            @intFromFloat(std.math.clamp(at[0], 2, @as(f32, @floatFromInt(shot_width - 3)))),
            @intFromFloat(std.math.clamp(at[1], 2, @as(f32, @floatFromInt(shot_height - 3)))),
        };
    }
};

/// The largest per-channel change between two frames in the 5 x 5 patch
/// around `pixel`, and the colour of the most-changed pixel in `after`.
const Change = struct { amount: u32, color: [3]u8 };

fn changeAround(before: png.Image, after: png.Image, pixel: [2]usize) Change {
    var best: Change = .{ .amount = 0, .color = .{ 0, 0, 0 } };
    var row = pixel[1] - 2;
    while (row <= pixel[1] + 2) : (row += 1) {
        var column = pixel[0] - 2;
        while (column <= pixel[0] + 2) : (column += 1) {
            const index = (row * before.width + column) * 4;
            var amount: u32 = 0;
            for (0..3) |channel| {
                const a: i32 = before.rgba[index + channel];
                const b: i32 = after.rgba[index + channel];
                amount = @max(amount, @abs(a - b));
            }
            if (amount > best.amount) best = .{ .amount = amount, .color = .{ after.rgba[index], after.rgba[index + 1], after.rgba[index + 2] } };
        }
    }
    return best;
}

/// A static crate whose collider was moved 2 m to the right of its mesh —
/// the "the collider is not where the mesh is" bug, as a scene.
fn misplacedCrate(fixture: *Fixture) !void {
    const crate = try fixture.spawn("Crate", .{});
    var mesh = components.MeshRenderer{ .cast_shadows = false };
    mesh.setMesh("cube");
    mesh.setMaterial("black");
    try fixture.session.world.setComponent(crate, components.MeshRenderer, mesh);
    try fixture.session.world.setComponent(crate, components.RigidBody, .{ .motion = .static });
    try fixture.session.world.setComponent(crate, components.Collider, .{ .shape = .box, .size = math.vec3(0.5, 0.5, 0.5), .offset = math.vec3(2, 0, 0) });
}

test "nothing asked is the frame a host that never heard of debug draw renders" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.frame(math.vec3(0, 0, 8), false);
    try misplacedCrate(fixture);

    var plain = try fixture.shot(null);
    defer plain.deinit(allocator);
    var none = try fixture.shot(.{});
    defer none.deinit(allocator);
    // Asked for a layer that has nothing in this scene: an empty batch, no pass.
    var empty = try fixture.shot(.{ .audio = true, .waypoints = true });
    defer empty.deinit(allocator);
    try reference_picture.expectSame(plain.rgba, none.rgba);
    try reference_picture.expectSame(plain.rgba, empty.rgba);

    // …and that frame is the one the renderer draws with no overlay at all.
    var camera = world_renderer.gameCamera(&fixture.session.world);
    const device = try headless.sharedDevice();
    const raw = try headless.renderSessionToPixels(allocator, &fixture.renderer.world, device.instance, fixture.session, camera.camera(), shot_width, shot_height, fixture.renderer.overlay);
    defer allocator.free(raw);
    try reference_picture.expectSame(raw, plain.rgba);
}

test "a box collider offset from its mesh shows its lines at the collider, not at the mesh" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.frame(math.vec3(1, 0, 8), false);
    try misplacedCrate(fixture);

    var off = try fixture.shot(null);
    defer off.deinit(allocator);
    var on = try fixture.shot(.{ .colliders = true });
    defer on.deinit(allocator);

    // The collider's front-right edge (x = 2.5) and its top edge (y = 0.5),
    // both at the front face (z = 0.5): a line is there, in the default layer's
    // green (dimmed: the body is static).
    for ([_]Vec{ math.vec3(2.5, 0, 0.5), math.vec3(2, 0.5, 0.5), math.vec3(1.5, -0.2, 0.5) }) |point| {
        const change = changeAround(off, on, fixture.pixelOf(point));
        try expect(change.amount > 40);
        try expect(change.color[1] > change.color[0] and change.color[1] > change.color[2]);
    }
    // The MESH's own edges (x = ±0.5) are untouched: the lines are where the
    // body is, which is exactly what makes the misplacement visible.
    for ([_]Vec{ math.vec3(0.5, 0, 0.5), math.vec3(-0.5, 0.2, 0.5), math.vec3(0, 0.5, 0.5) }) |point| {
        try expect(changeAround(off, on, fixture.pixelOf(point)).amount <= 16);
    }
    // Off again: the frame is the frame without it.
    var again = try fixture.shot(.{});
    defer again.deinit(allocator);
    try reference_picture.expectSame(off.rgba, again.rgba);
}

test "a collider with no body is drawn grey: the floor you can see and physics cannot" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.frame(math.vec3(0, 0, 8), false);
    // A Collider and no RigidBody: nothing in the simulation.
    const floor = try fixture.spawn("Floor", .{ .position = math.vec3(0, -1, 0) });
    try fixture.session.world.setComponent(floor, components.Collider, .{ .shape = .box, .size = math.vec3(2, 0.1, 1) });
    var off = try fixture.shot(null);
    defer off.deinit(allocator);
    var on = try fixture.shot(.{ .colliders = true });
    defer on.deinit(allocator);
    // Somewhere along its front-top edge a dash is drawn, in grey.
    var found = false;
    var along: f32 = -1.8;
    while (along < 1.8) : (along += 0.1) {
        const change = changeAround(off, on, fixture.pixelOf(math.vec3(along, -0.9, 1)));
        if (change.amount < 40) continue;
        const spread = @max(change.color[0], @max(change.color[1], change.color[2])) - @min(change.color[0], @min(change.color[1], change.color[2]));
        if (spread < 30) found = true;
    }
    try expect(found);
}

test "a 2D project's collider is drawn as the outline Box2D has, in the game's own view" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.session.ops().setPhysicsSettings("{\"mode\":\"2d\"}");
    try fixture.frame(math.vec3(0, 0, 10), true);
    const platform = try fixture.spawn("Platform", .{ .position = math.vec3(0.5, -1, 0) });
    try fixture.session.world.setComponent(platform, components.RigidBody, .{ .motion = .static });
    try fixture.session.world.setComponent(platform, components.Collider, .{ .shape = .box, .size = math.vec3(1.5, 0.25, 0.5) });
    var off = try fixture.shot(null);
    defer off.deinit(allocator);
    var on = try fixture.shot(.{ .colliders = true });
    defer on.deinit(allocator);
    // The rectangle's four sides.
    for ([_]Vec{ math.vec3(0.5, -0.75, 0), math.vec3(0.5, -1.25, 0), math.vec3(-1, -1, 0), math.vec3(2, -1, 0) }) |point| {
        try expect(changeAround(off, on, fixture.pixelOf(point)).amount > 40);
    }
    // Its middle stays the background: an outline, not a fill.
    try expect(changeAround(off, on, fixture.pixelOf(math.vec3(0.5, -1, 0))).amount <= 16);
}

test "contact points appear where a ball rests on the ground, in 3D and 2D" {
    for ([_][]const u8{ "3d", "2d" }) |mode| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        var settings: [32]u8 = undefined;
        try fixture.session.ops().setPhysicsSettings(try std.fmt.bufPrint(&settings, "{{\"mode\":\"{s}\"}}", .{mode}));
        try fixture.frame(math.vec3(0, 0.5, 6), std.mem.eql(u8, mode, "2d"));
        const ground = try fixture.spawn("Ground", .{ .position = math.vec3(0, -0.5, 0) });
        try fixture.session.world.setComponent(ground, components.RigidBody, .{ .motion = .static });
        try fixture.session.world.setComponent(ground, components.Collider, .{ .shape = .box, .size = math.vec3(5, 0.5, 5) });
        const ball = try fixture.spawn("Ball", .{ .position = math.vec3(0.8, 0.55, 0) });
        try fixture.session.world.setComponent(ball, components.RigidBody, .{ .restitution = 0 });
        try fixture.session.world.setComponent(ball, components.Collider, .{ .shape = .sphere, .radius = 0.5 });

        try fixture.session.ops().setPlayState(.playing);
        for (0..20) |_| fixture.session.tick(Session.fixed_dt);
        var off = try fixture.shot(null);
        defer off.deinit(allocator);
        var on = try fixture.shot(.{ .contacts = true });
        defer on.deinit(allocator);
        try fixture.session.ops().setPlayState(.stopped);

        // Under the ball, on the ground's top face: a red cross.
        const change = changeAround(off, on, fixture.pixelOf(math.vec3(0.8, 0, 0)));
        try expect(change.amount > 60);
        try expect(change.color[0] > 150);
        // Its normal goes UP out of the ground, in yellow, and nothing is drawn
        // below the floor.
        // (A quarter metre up is past the cross's arm and inside the 28-pixel normal.)
        const above = changeAround(off, on, fixture.pixelOf(math.vec3(0.8, 0.25, 0)));
        try expect(above.amount > 40);
        try expect(above.color[0] > 150 and above.color[1] > 120);
        try expect(changeAround(off, on, fixture.pixelOf(math.vec3(0.8, -0.4, 0))).amount <= 16);
    }
}

test "the debug draw is cheap next to the frame it draws over, and allocates nothing once warm" {
    const device = try headless.sharedDevice();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.frame(math.vec3(0, 3, 12), false);
    // A busy scene: a floor, a grid of crates and spheres, lights, a mover.
    const floor = try fixture.spawn("Floor", .{});
    try fixture.session.world.setComponent(floor, components.RigidBody, .{ .motion = .static });
    try fixture.session.world.setComponent(floor, components.Collider, .{ .shape = .plane });
    for (0..40) |index| {
        const x: f32 = @floatFromInt(index % 8);
        const z: f32 = @floatFromInt(index / 8);
        const thing = try fixture.spawn("Thing", .{ .position = math.vec3(x - 4, 0.5, -z) });
        try fixture.session.world.setComponent(thing, components.RigidBody, .{});
        try fixture.session.world.setComponent(thing, components.Collider, if (index % 2 == 0) components.Collider{ .shape = .box } else components.Collider{ .shape = .sphere });
    }
    const lamp = try fixture.spawn("Lamp", .{ .position = math.vec3(0, 3, 0) });
    try fixture.session.world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .range = 6 });

    var overlay = @import("debug_overlay.zig").DebugOverlay.init(allocator);
    defer overlay.deinit();
    var camera = world_renderer.gameCamera(&fixture.session.world);
    const width: u32 = 1280;
    const height: u32 = 720;
    const batch = overlay.prepare(fixture.session, debug_draw.Toggles.all, camera.camera(), width, height, 2).?;
    const vertices = batch.vertexCount();
    try expect(vertices > 1000);

    const renderer = &fixture.renderer.world;
    const frames: usize = 20;
    var baseline_ms: f64 = std.math.inf(f64);
    var debug_ms: f64 = std.math.inf(f64);
    for (0..3) |_| {
        baseline_ms = @min(baseline_ms, try timeFrames(renderer, device, fixture.session, camera, null, width, height, frames));
        debug_ms = @min(debug_ms, try timeFrames(renderer, device, fixture.session, camera, batch, width, height, frames));
    }
    // Building the batch every frame is part of the cost the editor pays.
    const clock = blocking_io.io();
    const start = std.Io.Timestamp.now(clock, .awake).toNanoseconds();
    for (0..frames) |_| _ = overlay.prepare(fixture.session, debug_draw.Toggles.all, camera.camera(), width, height, 2);
    const build_ms = @as(f64, @floatFromInt(@as(i64, @intCast(std.Io.Timestamp.now(clock, .awake).toNanoseconds() - start)))) / @as(f64, @floatFromInt(frames)) / std.time.ns_per_ms;
    const delta_ms = debug_ms - baseline_ms;
    std.debug.print("debug draw: {d} vertices; {d:.3} ms/frame baseline, {d:.3} with it (delta {d:.3}); build {d:.3} ms\n", .{ vertices, baseline_ms, debug_ms, delta_ms, build_ms });

    // Nothing moved, so the walkable ground was looked for and drawn once.
    const viewer = fixture.session.nav_asking.viewer.?;
    const looked_for = viewer.grounds.looked_for;
    _ = overlay.prepare(fixture.session, debug_draw.Toggles.all, camera.camera(), width, height, 2);
    try std.testing.expect(looked_for > 0);
    try std.testing.expectEqual(looked_for, viewer.grounds.looked_for);
    try std.testing.expectEqual(1, overlay.builder.ground.drawn);

    // The build allocates nothing once warm (what makes it safe per frame).
    var counting: CountingAllocator = .{ .inner = allocator };
    var warm = @import("debug_overlay.zig").DebugOverlay.init(counting.interface());
    defer warm.deinit();
    _ = warm.prepare(fixture.session, debug_draw.Toggles.all, camera.camera(), width, height, 2);
    const allocations = counting.allocations;
    _ = warm.prepare(fixture.session, debug_draw.Toggles.all, camera.camera(), width, height, 2);
    try std.testing.expectEqual(allocations, counting.allocations);

    // The wall clock is asserted only where it is evidence (docs/TESTING.md).
    if (bench.timingTrust() != .trusted or std.c.getenv("ZIGAME_BUSY") != null) return;
    try expect(delta_ms < 1.0);
    try expect(build_ms < 2.0);
}

fn timeFrames(
    renderer: *world_renderer.WorldRenderer,
    device: *headless.HeadlessDevice,
    session: *Session,
    camera: world_renderer.EntityCamera,
    batch: ?*const debug_draw.Batch,
    width: u32,
    height: u32,
    frames: usize,
) !f64 {
    const saved = renderer.overlay_batch;
    defer renderer.overlay_batch = saved;
    renderer.overlay_batch = batch;
    var view = camera;
    const warm = try headless.renderSessionToPixels(allocator, renderer, device.instance, session, view.camera(), width, height, null);
    allocator.free(warm);
    const clock = blocking_io.io();
    const start = std.Io.Timestamp.now(clock, .awake).toNanoseconds();
    for (0..frames) |_| {
        const pixels = try headless.renderSessionToPixels(allocator, renderer, device.instance, session, view.camera(), width, height, null);
        allocator.free(pixels);
    }
    const elapsed: f64 = @floatFromInt(@as(i64, @intCast(std.Io.Timestamp.now(clock, .awake).toNanoseconds() - start)));
    return elapsed / @as(f64, @floatFromInt(frames)) / std.time.ns_per_ms;
}

const CountingAllocator = struct {
    inner: std.mem.Allocator,
    allocations: usize = 0,

    const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        self.allocations += 1;
        return self.inner.rawAlloc(len, alignment, return_address);
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        return self.inner.rawResize(memory, alignment, new_len, return_address);
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        self.allocations += 1;
        return self.inner.rawRemap(memory, alignment, new_len, return_address);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(context));
        self.inner.rawFree(memory, alignment, return_address);
    }

    fn interface(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }
};
