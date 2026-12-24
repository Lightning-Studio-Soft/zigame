//! **Flying over voxel ground** (docs/PROCGEN.md → "Streaming"): a camera
//! crosses a two-kilometre `TerrainVolume` at 80 m/s, a frame being what a
//! host does — `pump` (streaming within its budget) and one fixed tick — and
//! two numbers say how the streaming keeps up: the worst frame, and how long
//! the view takes to hold every chunk it wants. In a release build it is flown
//! twice: over levels drawn in bands, and over levels joined into one surface,
//! which is about twice the work.
//!
//! Printed always; a clock decides nothing here but in a release build on a
//! machine `bench.clockVerdict` trusts.
const std = @import("std");
const builtin = @import("builtin");
const bench = @import("../harness/bench.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const components = @import("../components/mod.zig");

const Session = ops_mod.Session;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// A landscape of hills, crags and caves from the default graph, its finest
/// cells about a metre.
const land_json =
    \\{"Transform":{"position":[0,0,0]},"TerrainVolume":{"size":[2048,320,2048],"seed":7,"max_height":60,"resolution":16,"detail":7,"seamless":false}}
;

const frame_count: usize = 600;
const speed: f32 = 80;

const Flight = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    camera: Entity,
    land: Entity,

    fn init(seamless: bool) !Flight {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "flight" });
        errdefer allocator.free(root);
        var project = try project_mod.Project.createWithOptions(allocator, root, "empty", "flight", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const land = try session.ops().spawn(.{ .name = "Land", .components_json = land_json });
        session.world.getComponentMut(land, components.TerrainVolume).?.seamless = seamless;
        const camera = session.findEntityByName("Camera") orelse return error.TestUnexpectedResult;
        return .{ .tmp = tmp, .root = root, .session = session, .camera = camera, .land = land };
    }

    fn deinit(self: *Flight) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// Put the camera where frame `frame` of the flight has it: 25 m over
    /// the ground along a line across the land.
    fn place(self: *Flight, frame: usize) !void {
        const instance = self.session.procgen.registry.get(self.land) orelse return error.TestUnexpectedResult;
        const along = speed * @as(f32, @floatFromInt(frame)) / 60.0;
        const x = -560 + along * 0.8;
        const z = -420 + along * 0.6;
        const ground = instance.world.surfacePoint(.{ x, 0, z });
        const transform = self.session.world.getComponentMut(self.camera, components.Transform) orelse return error.TestUnexpectedResult;
        transform.position = .{ x, ground[1] + 25, z, 0 };
    }
};

fn nowNs() i96 {
    return std.Io.Timestamp.now(std.testing.io, .awake).nanoseconds;
}

fn msOf(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

test "flight: a camera at 80 m/s over two kilometres of voxel ground" {
    const lands: []const bool = if (builtin.mode == .debug) &.{false} else &.{ false, true };
    for (lands) |seamless| try fly(seamless);
}

/// The flight, over a land drawn as one surface or in bands.
fn fly(seamless: bool) !void {
    var flight = try Flight.init(seamless);
    defer flight.deinit();
    const session = flight.session;
    const frames: usize = if (builtin.mode == .debug) 90 else frame_count;

    try session.ops().setPlayState(.playing);
    // The world exists from the first pump on; nothing of it is built yet.
    try session.ops().setPlayState(.paused);
    session.setProcgenFocus(.{ 0, 100_000, 0 });
    _ = session.pump();
    try flight.place(0);
    try session.ops().setPlayState(.playing);
    // A game's first tick makes its physics world, which is no part of the flight.
    _ = session.pump();
    session.tick(Session.fixed_dt);

    var times: [frame_count]u64 = undefined;
    var filled_at: ?usize = null;
    var filled_ns: u64 = 0;
    var elapsed: u64 = 0;
    var short_frames: usize = 0;
    var backlog: u64 = 0;
    for (&times, 1..) |*time, frame| {
        if (frame > frames) break;
        try flight.place(frame);
        const started = nowNs();
        _ = session.pump();
        session.tick(Session.fixed_dt);
        time.* = @intCast(@max(nowNs() - started, 0));
        elapsed += time.*;
        const instance = session.procgen.registry.get(flight.land) orelse return error.TestUnexpectedResult;
        const pending = instance.world.stats().pending;
        backlog += pending;
        if (filled_at == null) {
            if (pending == 0) {
                filled_at = frame;
                filled_ns = elapsed;
            }
        } else if (pending > 0) short_frames += 1;
    }
    const instance = session.procgen.registry.get(flight.land) orelse return error.TestUnexpectedResult;
    const stats = instance.world.stats();
    const measured = times[0..frames];
    var total: u64 = 0;
    for (measured) |ns| total += ns;
    std.mem.sort(u64, measured, {}, std.sort.asc(u64));
    std.debug.print("flight: {s}, {d} frames at {d} m/s: worst {d:.2} ms, 99th {d:.2} ms, median {d:.2} ms, mean {d:.2} ms; the view first full after {?d} frames ({d:.1} ms of work), then short of a chunk on {d} frames, {d:.1} chunks short on average; {d} chunks built, {d} visible\n", .{
        if (seamless) "one surface" else "in bands",
        frames,
        speed,
        msOf(measured[frames - 1]),
        msOf(measured[frames * 99 / 100]),
        msOf(measured[frames / 2]),
        msOf(total / frames),
        filled_at,
        msOf(filled_ns),
        short_frames,
        @as(f64, @floatFromInt(backlog)) / @as(f64, @floatFromInt(frames)),
        stats.chunk_builds,
        stats.visible,
    });
    try expect(stats.per_level[0] > 0);
    if (builtin.mode != .debug and bench.clockVerdict().trusted) try expect(measured[frames - 1] < 33 * std.time.ns_per_ms);
}
