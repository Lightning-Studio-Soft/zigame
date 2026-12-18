//! **Phase 27, part 2, as a headless scenario** (docs/PROCGEN.md). Written
//! before any live drive; the live half — Seedworld in the editor, captured
//! from orbit, on the surface, at a ruin and at a dig — only confirms real DPI
//! and GPU, and every finding it makes becomes a test here.
//!
//! 1. **Orbit to the ground with no frame over 33 ms.** The Seedworld example,
//!    opened as a copy the way `zigame new --example` makes it, plays its own
//!    landing: the explorer drops from orbit to the surface while the chunks
//!    stream, the scatter grows on the finest chunks and the floating origin
//!    re-centres the world on the way down. Every frame is what a host does —
//!    `pump` (streaming within the budget) and one fixed tick — timed
//!    headless; printed always, asserted in a release build on a trusted
//!    clock.
//! 2. **A dig synced to a second client within 200 ms.** Host-authoritative
//!    edits over the net session layer on the simulated wire at 100 ms: a
//!    client's dig is a request, the host orders it into the log and
//!    broadcasts it; the other client has it within two trips, every peer's
//!    chunk digest agrees, and a late joiner gets the seed + the log and lands
//!    on the same digest.
//! 3. **The same seed makes the same planet natively and in the browser.**
//!    Seedworld's planet — chunks, scatter and ruins — hashes to one pinned
//!    number (`golden_tests.zig`), a test `zig build web-test` runs as
//!    wasm32-wasi too.
//! 4. **A planet breaks 32-bit floats; the floating origin does not.** A
//!    camera 6,000 km from the origin walks in millimetre steps and the
//!    vertices it sees move by the camera's step and nothing else, to a
//!    millimetre; a round trip re-centres back.
const std = @import("std");
const builtin = @import("builtin");
const planet = @import("planet.zig");
const bench = @import("../harness/bench.zig");
const golden = @import("golden_tests.zig");
const edit_sync = @import("edit_sync.zig");
const floating_origin = @import("floating_origin.zig");
const sim_network = @import("../net/sim_network.zig");
const net_session = @import("../net/session.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const components = @import("../components/mod.zig");
const hierarchy = @import("../scene/hierarchy.zig");

const Session = ops_mod.Session;
const ChunkWorld = planet.ChunkWorld;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// The timing line is held only in a release build on a clock
/// `bench.clockVerdict` trusts (not in CI, not beside another build); it is
/// printed everywhere.
fn timingAsserted() bool {
    return builtin.mode != .debug and bench.clockVerdict().trusted;
}

fn nowNs() i96 {
    return std.Io.Timestamp.now(std.testing.io, .awake).nanoseconds;
}

/// The Seedworld example as a fresh copy in a temporary folder.
const Seedworld = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Seedworld {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "seedworld" });
        errdefer allocator.free(root);
        var project = try project_mod.Project.createWithOptions(allocator, root, "seedworld", "Seedworld", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Seedworld) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn entity(self: *Seedworld, name: []const u8) !Entity {
        var entities = self.session.world.entityIterator();
        while (entities.next()) |candidate| {
            const found = self.session.world.getName(candidate) orelse continue;
            if (std.mem.eql(u8, found, name)) return candidate;
        }
        return error.TestUnexpectedResult;
    }
};

test "gate 27: Seedworld drops from orbit to the ground with no frame over 33 ms" {
    var seedworld = try Seedworld.init();
    defer seedworld.deinit();
    const session = seedworld.session;
    const explorer = try seedworld.entity("Explorer");
    const world_entity = try seedworld.entity("Seedworld");

    // The scene is the golden planet: the same spec the browser check pins.
    const component = session.world.getComponent(world_entity, components.Planet).?;
    try expectEqual(golden.seedworld_spec.radius, component.radius);
    try expectEqual(golden.seedworld_spec.seed, component.seed);
    try expectEqual(golden.seedworld_spec.max_height, component.max_height);

    try session.ops().setPlayState(.playing);
    const start_altitude = altitudeOf(session, explorer, world_entity);
    try expect(start_altitude > golden.seedworld_spec.radius * 2);

    const frames: usize = 600;
    var worst_ns: u64 = 0;
    var worst_frame: usize = 0;
    var total_ns: u64 = 0;
    for (0..frames) |frame| {
        const started = nowNs();
        _ = session.pump();
        session.tick(Session.fixed_dt);
        const ns: u64 = @intCast(@max(nowNs() - started, 0));
        total_ns += ns;
        if (ns > worst_ns) {
            worst_ns = ns;
            worst_frame = frame;
        }
    }
    const landed_altitude = altitudeOf(session, explorer, world_entity);
    const origin = floating_origin.stateOf(&session.world) orelse return error.TestUnexpectedResult;
    const rows = try session.ops().planetStats(allocator, .{});
    defer Session.freePlanetStats(allocator, rows);
    try expectEqual(@as(usize, 1), rows.len);
    const stats = rows[0];
    std.debug.print("gate 27: orbit ({d:.0} m up) -> ground ({d:.2} m up) over {d} frames: worst frame {d:.2} ms (frame {d}), mean {d:.2} ms; {d} origin shift(s); {d} visible chunks ({d} at the finest), {d} scatter instances, {d} ruins of {d} pieces\n", .{
        start_altitude,     landed_altitude,
        frames,             @as(f64, @floatFromInt(worst_ns)) / 1e6,
        worst_frame,        @as(f64, @floatFromInt(total_ns / frames)) / 1e6,
        origin.shifts,      stats.visible,
        stats.per_level[0], stats.scatter_instances,
        stats.structures,   stats.structure_pieces,
    });
    // On the ground, standing on the streamed surface at its finest level.
    try expect(landed_altitude < 3);
    try expect(stats.per_level[0] > 0);
    // The world re-centred on the way down: the explorer is near the origin
    // even though the planet's centre is not.
    try expect(origin.shifts > 0);
    const explorer_position = hierarchy.worldTransform(&session.world, explorer).position;
    try expect(@abs(explorer_position[0]) <= origin.threshold and @abs(explorer_position[1]) <= origin.threshold and @abs(explorer_position[2]) <= origin.threshold);
    // Trees and rocks on the ground around it, ruins placed by rule.
    try expect(stats.scatter_instances > 0);
    try expect(stats.structures > 0);
    try expect(stats.structure_pieces > stats.structures);
    if (timingAsserted()) try expect(worst_ns < 33 * std.time.ns_per_ms);
}

/// Metres from the explorer down to the unedited surface below it.
fn altitudeOf(session: *Session, explorer: Entity, world_entity: Entity) f32 {
    const explorer_at = hierarchy.worldTransform(&session.world, explorer).position;
    const centre = hierarchy.worldTransform(&session.world, world_entity).position;
    const offset = [3]f32{ explorer_at[0] - centre[0], explorer_at[1] - centre[1], explorer_at[2] - centre[2] };
    const distance = @sqrt(offset[0] * offset[0] + offset[1] * offset[1] + offset[2] * offset[2]);
    const instance = session.procgen.registry.get(world_entity) orelse return distance;
    const ground = instance.world.surfacePoint(offset);
    const ground_distance = @sqrt(ground[0] * ground[0] + ground[1] * ground[1] + ground[2] * ground[2]);
    return distance - ground_distance;
}

/// One peer of the edit-sync scenario: a net session, its own chunk world of
/// Seedworld's planet, and the edit sync between them.
const Peer = struct {
    graph: planet.Graph,
    world: ChunkWorld,
    net: net_session.NetSession,
    sync: edit_sync.EditSync,
    applied_at_ms: ?u64 = null,

    fn deinit(self: *Peer) void {
        self.sync.deinit();
        self.net.deinit();
        self.world.deinit();
        self.graph.deinit();
    }
};

fn makePeer(peer: *Peer, network: *sim_network.SimNetwork, index: u16, host_index: ?u16) !void {
    peer.graph = try planet.Graph.parse(allocator, golden.seedworld_graph);
    errdefer peer.graph.deinit();
    peer.world = try ChunkWorld.init(allocator, &peer.graph, golden.seedworld_spec, .{});
    errdefer peer.world.deinit();
    peer.net = if (host_index) |host| try net_session.NetSession.join(allocator, network.transport(index), game_id, network.transport(host).address()) else net_session.NetSession.host(allocator, network.transport(index), game_id, 4);
    errdefer peer.net.deinit();
    peer.sync = edit_sync.EditSync.init(allocator, &peer.net, edit_sync.identityOf(&peer.world), edit_sync.ChunkWorldSink.of(&peer.world));
    peer.applied_at_ms = null;
}

const game_id: u64 = 0x5EED_0027;

/// Advance the wire and every peer by one millisecond.
fn stepAll(network: *sim_network.SimNetwork, peers: []Peer, now_ms: u64) !void {
    network.advance(1);
    for (peers) |*peer| try peer.sync.update(now_ms);
}

test "gate 27: a client's dig reaches the other client within 200 ms at 100 ms latency, and every world agrees" {
    const network = try sim_network.SimNetwork.create(allocator, 4, .{ .latency_ms = 100 }, 27);
    defer network.destroy();
    var peers: [3]Peer = undefined;
    try makePeer(&peers[0], network, 0, null);
    defer peers[0].deinit();
    try makePeer(&peers[1], network, 1, 0);
    defer peers[1].deinit();
    try makePeer(&peers[2], network, 2, 0);
    defer peers[2].deinit();

    // Everyone in: a hello, a welcome, the peer lists.
    var now_ms: u64 = 0;
    while (now_ms < 2000) : (now_ms += 1) {
        try stepAll(network, &peers, now_ms);
        if (peers[1].net.isJoined() and peers[2].net.isJoined() and peers[0].net.playerCount() == 3) break;
    }
    try expect(peers[1].net.isJoined() and peers[2].net.isJoined());
    // Let the join's own traffic settle, so the dig rides a quiet wire.
    for (0..300) |_| {
        now_ms += 1;
        try stepAll(network, &peers, now_ms);
    }

    const camera = [3]f32{ 0, golden.seedworld_spec.radius * 1.05, 0 };
    for (&peers) |*peer| {
        try peer.world.update(camera);
        try peer.world.flush();
    }
    const before = peers[0].world.digest();

    // Client 1 digs at the north pole's surface.
    const surface = peers[1].world.surfacePoint(.{ 0, 1, 0 });
    const dug_at = now_ms;
    try peers[1].sync.request(.{ .op = .dig, .shape = .sphere, .center = surface, .radius = 2 }, now_ms);
    var reached_ms: ?u64 = null;
    while (now_ms < dug_at + 1000) {
        now_ms += 1;
        try stepAll(network, &peers, now_ms);
        if (reached_ms == null and peers[2].world.edits.count() == 1) reached_ms = now_ms;
        if (reached_ms != null and peers[1].world.edits.count() == 1 and peers[0].world.edits.count() == 1) break;
    }
    const took = (reached_ms orelse return error.TestUnexpectedResult) - dug_at;
    std.debug.print("gate 27: client 1's dig reached client 2 in {d} ms of simulated time at 100 ms latency\n", .{took});
    try expect(took <= 200);
    // Every peer applied the ONE ordered edit and meshes the same crater.
    for (&peers) |*peer| try expectEqual(@as(usize, 1), peer.world.edits.count());
    try expect(peers[0].world.digest() != before);
    try expectEqual(peers[0].world.digest(), peers[1].world.digest());
    try expectEqual(peers[0].world.digest(), peers[2].world.digest());

    // Five more from both sides, then a late joiner: the seed + the log.
    for (0..5) |index| {
        const from: usize = if (index % 2 == 0) 1 else 2;
        const at = peers[from].world.surfacePoint(.{ @as(f32, @floatFromInt(index)) * 0.05, 1, 0.1 });
        try peers[from].sync.request(.{ .op = .dig, .shape = .sphere, .center = at, .radius = 1.5 }, now_ms);
        for (0..40) |_| {
            now_ms += 1;
            try stepAll(network, &peers, now_ms);
        }
    }
    for (0..400) |_| {
        now_ms += 1;
        try stepAll(network, &peers, now_ms);
    }
    for (&peers) |*peer| try expectEqual(@as(usize, 6), peer.world.edits.count());

    var late: Peer = undefined;
    try makePeer(&late, network, 3, 0);
    defer late.deinit();
    var everyone: [4]*Peer = .{ &peers[0], &peers[1], &peers[2], &late };
    var joined_ms: ?u64 = null;
    const late_started = now_ms;
    while (now_ms < late_started + 3000) {
        now_ms += 1;
        network.advance(1);
        for (&everyone) |peer| try peer.sync.update(now_ms);
        if (joined_ms == null and late.net.isJoined()) joined_ms = now_ms;
        if (late.world.edits.count() == 6) break;
    }
    try expectEqual(@as(usize, 6), late.world.edits.count());
    try expect(!late.sync.mismatch);
    for (&everyone) |peer| {
        try peer.world.update(camera);
        try peer.world.flush();
    }
    try expectEqual(peers[0].world.digest(), late.world.digest());
    std.debug.print("gate 27: a late joiner got the seed + a 6-edit log {d} ms after its hello and lands on the host's digest\n", .{now_ms - late_started});
}

test "gate 27: the same seed makes the same planet natively and in the browser" {
    // The pinned number is the one `zig build web-test` holds the wasm32-wasi
    // build to (golden_tests.zig is in its filters).
    const digest = try golden.seedworldDigest(allocator);
    try expectEqual(golden.golden_world_digest, digest);
}

test "gate 27: a camera 6,000 km out sees vertices steady to a millimetre, and a round trip re-centres back" {
    const result = try floating_origin.jitterProbe(allocator, .{ .distance = 6_000_000, .steps = 200, .step = 0.001 });
    std.debug.print("gate 27: 6,000 km out, 200 camera steps of 1 mm: worst vertex error {d:.4} mm with the floating origin ({d:.1} mm without)\n", .{ result.worst_error * 1000, result.worst_error_without * 1000 });
    try expect(result.worst_error < 0.001);
    // Without it the same walk jitters by f32's step at 6,000 km (0.5 m).
    try expect(result.worst_error_without > 0.1);
    try expect(result.round_trip_exact);
}
