//! **Phase 18's targets through the `bench` op** (docs/TESTING.md →
//! "Targets"): the scale scene (10,000 static entities + 500 scripted ones,
//! `harness/scale_scene.zig`) benched headless, the load time the op answers,
//! and `render_width`/`render_height`, which renders every measured frame
//! through the session's renderer and bills it to the frame.
//!
//! The counts asserted here are the ones CI's bench step gates on the same
//! scene: the entity count and the allocations per frame, identical on every
//! run. Timings are only ever read from a virtual clock.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const harness = @import("../harness/harness.zig");
const perf = harness.perf;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const scale_scene = harness.scale_scene;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

/// An empty project in a temp directory with the scale scene written into it,
/// opened with NOTHING loaded — the way `zigame bench` opens one.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init(spec: scale_scene.Spec) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        _ = try scale_scene.writeProject(std.testing.io, allocator, root, spec);
        const session = try Session.open(allocator, std.testing.io, root);
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn bench(self: *Fixture, request: api.BenchRequest) !api.BenchResult {
        return self.session.ops().bench(allocator, request);
    }
};

test "bench loads the scene it was named and answers how long it took; an open world is never reloaded" {
    var fixture = try Fixture.init(.{ .static = 200, .scripted = 20 });
    defer fixture.deinit();

    const first = try fixture.bench(.{ .scene = scale_scene.scene_path, .frames = 5 });
    defer Session.freeBenchResult(allocator, first);
    try expectEqual(@as(u32, 222), first.entities);
    const load_ms = first.load_ms orelse return error.NoLoadTime;
    try expect(load_ms > 0);

    // The same session again, no scene named: it benches the world that is
    // open (the editor's live one, unsaved edits and all) and loads nothing.
    const second = try fixture.bench(.{ .frames = 5 });
    defer Session.freeBenchResult(allocator, second);
    try expectEqual(@as(?f64, null), second.load_ms);
    try expectEqual(@as(u32, 222), second.entities);
}

test "the scale target: 10,000 static and 500 scripted entities, and a count that holds still" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();

    const first = try fixture.bench(.{ .scene = scale_scene.scene_path, .frames = 8 });
    defer Session.freeBenchResult(allocator, first);
    try expectEqual(@as(u32, 10_502), first.entities);
    // Every scripted entity ran: the scripts row is not empty.
    var scripts_ms: f64 = 0;
    for (first.systems) |system| {
        if (std.mem.eql(u8, system.name, "scripts")) scripts_ms = system.ms_per_frame;
    }
    try expect(scripts_ms > 0);
    // Game code allocates: Lua tables for every `get` and `set`.
    try expect(first.allocations_per_frame > 0);
}

test "ten thousand static entities allocate nothing a frame; the count is the scripts' alone" {
    // The engine around game code does not grow with the entity count: the
    // static grid on its own allocates NOTHING in a frame, to the last digit,
    // and the scripted spheres allocate as much with the grid as without it.
    //
    // (Two runs of the SAME scene are deliberately not compared to the last
    // digit here: a `remap` that moves counts as an allocation, and whether
    // the heap can grow a block in place depends on what the process did
    // before — two fresh sessions in one process read 13007.875 and 13007.75
    // a frame. CI compares separate processes, within `compare`'s half.)
    var still = try Fixture.init(.{ .static = 10_000, .scripted = 0 });
    defer still.deinit();
    const grid = try still.bench(.{ .scene = scale_scene.scene_path, .frames = 8 });
    defer Session.freeBenchResult(allocator, grid);
    try expectEqual(@as(u32, 10_002), grid.entities);
    try expectEqual(@as(f64, 0), grid.allocations_per_frame);

    var alone = try Fixture.init(.{ .static = 0, .scripted = 500 });
    defer alone.deinit();
    const scripted = try alone.bench(.{ .scene = scale_scene.scene_path, .frames = 8 });
    defer Session.freeBenchResult(allocator, scripted);
    var both = try Fixture.init(.{});
    defer both.deinit();
    const full = try both.bench(.{ .scene = scale_scene.scene_path, .frames = 8 });
    defer Session.freeBenchResult(allocator, full);
    try expect(scripted.allocations_per_frame > 0);
    // Within a hundredth: the heap-layout noise above, not the grid.
    try expect(@abs(full.allocations_per_frame - scripted.allocations_per_frame) < scripted.allocations_per_frame / 100);
}

/// A renderer that draws nothing: every `renderFrame` advances the session's
/// virtual clock by exactly `frame_ns` and reports fixed counts.
const StubRenderer = struct {
    clock_ns: i96 = 0,
    frame_ns: i96 = 2 * std.time.ns_per_ms,
    frames: u32 = 0,
    last_width: u32 = 0,
    last_height: u32 = 0,

    fn read(ctx: *anyopaque) i96 {
        const self: *StubRenderer = @ptrCast(@alignCast(ctx));
        return self.clock_ns;
    }

    fn renderFrame(ctx: *anyopaque, session: *Session, width: u32, height: u32) anyerror!perf.RenderStats {
        _ = session;
        const self: *StubRenderer = @ptrCast(@alignCast(ctx));
        self.clock_ns += self.frame_ns;
        self.frames += 1;
        self.last_width = width;
        self.last_height = height;
        return .{ .draw_calls = 7, .triangles = 1234 };
    }

    fn render(ctx: *anyopaque, gpa: std.mem.Allocator, world: *const @import("../ecs/world.zig").World, camera: api.CameraChoice, width: u32, height: u32, time: f32) anyerror![]u8 {
        _ = .{ ctx, gpa, world, camera, width, height, time };
        return error.NotSupported;
    }

    const vtable = ops_mod.Renderer.VTable{ .render = render, .renderFrame = renderFrame };
    const without_frames = ops_mod.Renderer.VTable{ .render = render };
};

test "bench with a render size renders every measured frame and bills it to the frame" {
    var fixture = try Fixture.init(.{ .static = 50, .scripted = 5 });
    defer fixture.deinit();
    var stub: StubRenderer = .{};
    fixture.session.setRenderer(.{ .ctx = &stub, .vtable = &StubRenderer.vtable });
    fixture.session.setPerfClock(.{ .virtual = .{ .ctx = &stub, .read = StubRenderer.read } });
    defer fixture.session.setPerfClock(null);

    const result = try fixture.bench(.{ .scene = scale_scene.scene_path, .frames = 30, .render_width = 1920, .render_height = 1080 });
    defer Session.freeBenchResult(allocator, result);

    // One render per measured frame, at the size asked for, after one that
    // makes the scene's shaders and is in no number.
    try expectEqual(@as(u32, 31), stub.frames);
    try expectEqual(@as(u32, 1920), stub.last_width);
    try expectEqual(@as(u32, 1080), stub.last_height);
    // Every render is billed to a frame: 2 ms each, exactly, on this clock.
    try expectEqual(@as(f64, 2.0), result.render_ms_per_frame);
    for (result.systems) |system| {
        if (std.mem.eql(u8, system.name, "render")) try expectEqual(@as(f64, 2.0), system.ms_per_frame);
    }
    // The renderer's counts come back: draw calls (a gated count) and triangles.
    try expectEqual(@as(u32, 7), result.draw_calls);
    try expectEqual(@as(u64, 1234), result.triangles);
}

test "bench with a render size and no renderer that can draw a frame says NotSupported" {
    var fixture = try Fixture.init(.{ .static = 10, .scripted = 1 });
    defer fixture.deinit();
    try std.testing.expectError(error.NotSupported, fixture.bench(.{ .frames = 2, .render_width = 64, .render_height = 64 }));

    var stub: StubRenderer = .{};
    fixture.session.setRenderer(.{ .ctx = &stub, .vtable = &StubRenderer.without_frames });
    try std.testing.expectError(error.NotSupported, fixture.bench(.{ .frames = 2, .render_width = 64, .render_height = 64 }));
    // Without a render size the same session benches as before.
    const plain = try fixture.bench(.{ .scene = scale_scene.scene_path, .frames = 2 });
    defer Session.freeBenchResult(allocator, plain);
    try expectEqual(@as(f64, 0), plain.render_ms_per_frame);
}
