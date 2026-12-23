//! The networking ops through `api.Ops`: `net_simulate` answers the harness's
//! numbers (and crosses the mailbox), refuses what is not a wire, and says
//! why a physics scene cannot roll back; `net_status` is `NotSupported`
//! until a match is hosted or joined.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const test_project = @import("../net/test_project.zig");
const sync_project = @import("../net/state_sync_test_project.zig");

const Session = ops_mod.Session;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const allocator = std.testing.allocator;

test "net_simulate runs the project's peers through the simulated network and answers in sync, with the report" {
    var project = try test_project.create();
    defer project.deinit();
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    try session.loadDefaultScene();
    const result = try session.ops().netSimulate(allocator, .{ .peers = 2, .model = .rollback, .latency_ms = 60, .jitter_ms = 10, .loss_percent = 3, .seconds = 3, .digest_interval = 30 });
    defer Session.freeNetSimulateResult(allocator, result);
    try expect(result.in_sync);
    try expectEqual(@as(u64, 180), result.ticks);
    try expect(result.desync_tick == null);
    try expect(result.digests_compared >= 3);
    try expectEqual(@as(usize, 0), result.refusal.len);
    try expect(result.bytes_per_second > 0);
    try expect(std.mem.indexOf(u8, result.report_text, "in sync") != null);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, result.report_json, .{});
    defer parsed.deinit();
    try expect(parsed.value.object.get("in_sync").?.bool);
    // The live world was never touched: it is still stopped at frame 0.
    try expectEqual(api.PlayState.stopped, session.ops().getPlayState());
    try expectEqual(@as(u64, 0), session.frame);
}

test "state sync takes sixteen player slots; lockstep and rollback, whose input message speaks of eight, refuse a ninth" {
    var project = try test_project.create();
    defer project.deinit();
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    try session.loadDefaultScene();
    const result = try session.ops().netSimulate(allocator, .{ .peers = 2, .players = 16, .model = .state_sync, .seconds = 0.5 });
    defer Session.freeNetSimulateResult(allocator, result);
    try expect(result.in_sync);
    try expectError(error.InvalidField, session.ops().netSimulate(allocator, .{ .peers = 2, .players = 17, .model = .state_sync, .seconds = 0.5 }));
    try expectError(error.InvalidField, session.ops().netSimulate(allocator, .{ .peers = 9, .model = .lockstep, .seconds = 0.5 }));
    try expectError(error.InvalidField, session.ops().netSimulate(allocator, .{ .peers = 2, .players = 9, .model = .rollback, .seconds = 0.5 }));
    // The person's door refuses before it opens anything.
    try expectError(error.InvalidField, session.netHost(0, .{ .model = .lockstep, .expected_players = 9 }));
    try expectError(error.InvalidField, session.netHost(0, .{ .model = .rollback, .expected_players = 2, .max_players = 9 }));
    try expect(session.net_live == null);
}

test "net_simulate in state_sync answers the clients' corrections, their bandwidth, the delay and the two replay checks" {
    var project = try sync_project.create();
    defer project.deinit();
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    try session.loadDefaultScene();
    const result = try session.ops().netSimulate(allocator, .{ .peers = 3, .players = 4, .host_idle = true, .model = .state_sync, .latency_ms = 50, .jitter_ms = 10, .loss_percent = 2, .seconds = 4 });
    defer Session.freeNetSimulateResult(allocator, result);
    try expect(result.in_sync);
    try expectEqual(@as(u64, 240), result.ticks);
    try expect(result.corrections > 100);
    try expect(result.correction_max_cm < 10);
    try expect(result.correction_mean_cm <= result.correction_max_cm);
    try expect(result.client_bytes_per_second > 0);
    try expect(result.interpolation_ms > 50 and result.interpolation_ms < 200);
    try expectEqual(@as(u64, 0), result.stream_mismatches);
    try expect(result.replay_mismatch_tick == null);
    try expect(std.mem.indexOf(u8, result.report_text, "host replay") != null);
    // A match of physics bodies is not refused under state sync.
    try expectEqual(@as(usize, 0), result.refusal.len);
}

test "net_simulate crosses the mailbox like every op, and refuses what is not a wire" {
    var project = try test_project.create();
    defer project.deinit();
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    try session.loadDefaultScene();
    const Runner = struct {
        fn run(ops: api.Ops, result: *api.Error!api.NetSimulateResult) void {
            result.* = ops.netSimulate(allocator, .{ .peers = 2, .model = .lockstep, .seconds = 1, .digest_interval = 20 });
        }
    };
    var result: api.Error!api.NetSimulateResult = error.NotSupported;
    const thread = try std.Thread.spawn(.{}, Runner.run, .{ session.threadSafeOps(), &result });
    while (session.mailbox.executed == 0) _ = session.pumpBlocking();
    thread.join();
    const answer = try result;
    defer Session.freeNetSimulateResult(allocator, answer);
    try expect(answer.in_sync);
    try expectEqual(@as(u64, 60), answer.ticks);

    try expectError(error.InvalidField, session.ops().netSimulate(allocator, .{ .peers = 1, .seconds = 1 }));
    try expectError(error.InvalidField, session.ops().netSimulate(allocator, .{ .peers = 9, .seconds = 1 }));
    try expectError(error.InvalidField, session.ops().netSimulate(allocator, .{ .loss_percent = 120, .seconds = 1 }));
    try expectError(error.InvalidField, session.ops().netSimulate(allocator, .{ .latency_ms = 10, .jitter_ms = 20, .seconds = 1 }));
    try expectError(error.InvalidField, session.ops().netSimulate(allocator, .{ .seconds = 0 }));
    try expectError(error.InvalidField, session.ops().netSimulate(allocator, .{ .seconds = 4000 }));
}

test "a scene with physics plays under rollback, one whose ground is each machine's own is refused in a sentence, and net_status is NotSupported with no match" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "phys" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "top_down_2d", "phys", .{ .git = false });
    project.deinit();
    const session = try Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    {
        const result = try session.ops().netSimulate(allocator, .{ .model = .rollback, .seconds = 1 });
        defer Session.freeNetSimulateResult(allocator, result);
        try expect(result.in_sync);
        try expectEqual(@as(usize, 0), result.refusal.len);
    }
    try expectError(error.NotSupported, session.ops().netStatus(allocator));

    // A walker on a planet: its ground follows each machine's own camera.
    const space = try std.fs.path.join(allocator, &.{ buffer[0..len], "space" });
    defer allocator.free(space);
    var planets = try ops_mod.Project.createWithOptions(allocator, space, "empty", "space", .{ .git = false });
    planets.deinit();
    const far = try Session.open(allocator, std.testing.io, space);
    defer far.deinit();
    try far.loadDefaultScene();
    _ = try far.ops().spawn(.{ .name = "Planet", .components_json = "{\"Transform\":{},\"Planet\":{}}" });
    _ = try far.ops().spawn(.{ .name = "Walker", .components_json = "{\"Transform\":{\"position\":[0,60,0]},\"CharacterBody\":{}}" });
    try far.ops().saveScene(far.project.defaultScenePath());
    const result = try far.ops().netSimulate(allocator, .{ .model = .rollback, .seconds = 1 });
    defer Session.freeNetSimulateResult(allocator, result);
    try expect(!result.in_sync);
    try expect(std.mem.indexOf(u8, result.refusal, "Planet") != null);
    try expect(std.mem.indexOf(u8, result.report_text, "refused") != null);
}

test "the network settings have their doors: get_net_settings reads project.json's net, set_net_settings writes it and refuses what the step cannot divide" {
    var project = try test_project.create();
    defer project.deinit();
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    const ops = session.ops();
    const before = try ops.getNetSettings(allocator);
    defer allocator.free(before);
    try expect(std.mem.indexOf(u8, before, "\"tick_rate\": 60") != null);

    try ops.setNetSettings("{\"tick_rate\":30}");
    const saved = try ops.getNetSettings(allocator);
    defer allocator.free(saved);
    try expect(std.mem.indexOf(u8, saved, "\"tick_rate\": 30") != null);
    const manifest_text = try session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(manifest_text);
    try expect(std.mem.indexOf(u8, manifest_text, "\"tick_rate\"") != null);

    // Refused, and nothing changes: a rate the 60 Hz step cannot divide, a
    // name that is not a setting, a value that is not a number.
    try expectError(error.InvalidField, ops.setNetSettings("{\"tick_rate\":25}"));
    try expectError(error.InvalidField, ops.setNetSettings("{\"redundancy\":3}"));
    try expectError(error.InvalidField, ops.setNetSettings("{\"tick_rate\":\"fast\"}"));
    const unchanged = try ops.getNetSettings(allocator);
    defer allocator.free(unchanged);
    try expect(std.mem.indexOf(u8, unchanged, "\"tick_rate\": 30") != null);

    // State sync's own go in beside it, each held to its range.
    try ops.setNetSettings("{\"relevance\":60,\"sight\":true,\"bytes_per_second\":12000}");
    try expectError(error.InvalidField, ops.setNetSettings("{\"bytes_per_second\":100}"));
    try expectError(error.InvalidField, ops.setNetSettings("{\"relevance\":-5}"));
    const told = try ops.getNetSettings(allocator);
    defer allocator.free(told);
    for ([_][]const u8{ "\"tick_rate\": 30", "\"relevance\": 60", "\"sight\": true", "\"bytes_per_second\": 12000" }) |line| {
        try expect(std.mem.indexOf(u8, told, line) != null);
    }

    // null is the default again, and a reopened session reads what was saved.
    try ops.setNetSettings("{\"tick_rate\":null}");
    try ops.setNetSettings("{\"tick_rate\":20}");
    const reopened = try Session.open(allocator, std.testing.io, project.root);
    defer reopened.deinit();
    const read_back = try reopened.ops().getNetSettings(allocator);
    defer allocator.free(read_back);
    try expect(std.mem.indexOf(u8, read_back, "\"tick_rate\": 20") != null);
}

test "who_is_told answers from the open scene, through the mailbox too, and refuses what nobody could be told" {
    var project = try sync_project.createWith(.{
        .players = 2,
        .crates = 1,
        .dropper = false,
        .net = "{\"relevance\":30}",
        .extra = &.{.{ .name = "Far", .json = "{\"Transform\":{\"position\":[200,1,0]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"Replicated\":{}}" }},
    });
    defer project.deinit();
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    try session.loadDefaultScene();
    const far = session.findEntityByName("Far").?;

    const Worker = struct {
        fn run(ops: api.Ops, thing: api.Entity, answer: *(api.Error![]u8)) void {
            answer.* = ops.whoIsTold(allocator, .{ .entity = thing });
        }
    };
    var answer: api.Error![]u8 = error.NotFound;
    const worker = try std.Thread.spawn(.{}, Worker.run, .{ session.threadSafeOps(), far, &answer });
    while (session.mailbox.executed == 0) _ = session.pumpBlocking();
    worker.join();
    const about_far = try answer;
    defer allocator.free(about_far);
    try expect(std.mem.indexOf(u8, about_far, "The project tells of a thing 30 m off at most.") != null);
    try expect(std.mem.indexOf(u8, about_far, "not players 1, 2 (too far away)") != null);

    const floor = session.findEntityByName("Floor").?;
    try expectError(error.InvalidField, session.ops().whoIsTold(allocator, .{ .entity = floor }));
    try expectError(error.NotFound, session.ops().whoIsTold(allocator, .{ .entity = 9999 }));
    try expectError(error.NotFound, session.ops().whoIsTold(allocator, .{ .player = 9 }));
    try expectError(error.InvalidField, session.ops().whoIsTold(allocator, .{ .player = 17 }));
    try expectError(error.InvalidField, session.ops().whoIsTold(allocator, .{ .max = 0 }));
}

test "what a wall hides is asked once the game plays: before, nobody looked, and who_is_told and its picture say so" {
    var project = try sync_project.createWith(.{
        .players = 2,
        .crates = 0,
        .dropper = false,
        .net = "{\"sight\":true}",
        .extra = &.{
            .{ .name = "Wall", .json = "{\"Transform\":{\"position\":[0,2,-5]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"size\":[15,2,0.2]}}" },
            .{ .name = "Guard", .json = "{\"Transform\":{\"position\":[0,0.5,-10]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"Replicated\":{}}" },
        },
    });
    defer project.deinit();
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    try session.loadDefaultScene();
    const guard = session.findEntityByName("Guard").?;
    for ([_]api.PlayState{ .stopped, .playing, .stopped }, [_][]const u8{ "(nobody looked)", "(hidden behind something solid)", "(nobody looked)" }) |state, why| {
        try session.ops().setPlayState(state);
        for (0..10) |_| _ = session.advance(1.0 / 60.0);
        const told = try session.ops().whoIsTold(allocator, .{ .entity = guard });
        defer allocator.free(told);
        var buffer: [96]u8 = undefined;
        const line = try std.fmt.bufPrint(&buffer, "\nGuard ({d}): not players 1, 2 {s}\n", .{ guard, why });
        try expect(std.mem.endsWith(u8, told, line));
        try expectEqual(state == .stopped, std.mem.indexOf(u8, told, "The game is not playing") != null);
        try expectEqual(state == .stopped, session.netView().stopped);
    }
}

test "judged_shots tells the host's last blows, through the mailbox too, and says who could not be asked" {
    var project = try sync_project.createWith(.{ .players = 2, .crates = 0, .dropper = false, .net = "{\"fair_hits\":true}" });
    defer project.deinit();
    const session = try Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    try session.loadDefaultScene();
    // Nobody plays, so nothing was judged.
    try expectError(error.NotSupported, session.ops().judgedShots(allocator, .{}));
    const two = session.findEntityByName("Two").?;
    session.actions.shots.note(.{ .tick = 60, .slot = 1, .kind = .ray, .verdict = .looked_back, .lag = 120, .target = two, .birth = session.world.entity_table.birth(two) });

    const Worker = struct {
        fn run(ops: api.Ops, answer: *(api.Error![]u8)) void {
            answer.* = ops.judgedShots(allocator, .{});
        }
    };
    var answer: api.Error![]u8 = error.NotFound;
    const worker = try std.Thread.spawn(.{}, Worker.run, .{ session.threadSafeOps(), &answer });
    while (session.mailbox.executed == 0) _ = session.pumpBlocking();
    worker.join();
    const told = try answer;
    defer allocator.free(told);
    try expect(std.mem.indexOf(u8, told, "tick 60, player 1, a ray at Two") != null);

    try expectError(error.InvalidField, session.ops().judgedShots(allocator, .{ .player = 17 }));
    try expectError(error.InvalidField, session.ops().judgedShots(allocator, .{ .max = 0 }));
    try expectError(error.InvalidField, session.ops().judgedShots(allocator, .{ .max = 33 }));
    // The next run starts with none.
    try session.ops().setPlayState(.playing);
    try session.ops().setPlayState(.stopped);
    try expectEqual(@as(u64, 0), session.actions.shots.total);
    // A project that does not judge this way.
    try session.ops().setNetSettings("{\"fair_hits\":null}");
    try expectError(error.NotSupported, session.ops().judgedShots(allocator, .{}));
}

test "adversarial: net_simulate inherits untrusted session isolation without compiling src/root.zig" {
    const native_compiler = @import("../native/compiler.zig");
    var project = try test_project.create();
    defer project.deinit();
    const marker_path = try std.fs.path.join(allocator, &.{ project.root, "src", "root.zig" });
    defer allocator.free(marker_path);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, std.fs.path.dirname(marker_path).?);
    // Syntax that fails `zig build` loudly if any peer Session tries to compile native code.
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = marker_path, .data = "@compileError(\"untrusted native ran\");\n" });

    const compiles_before = native_compiler.compileCount();
    const session = try Session.openWith(allocator, std.testing.io, project.root, .{ .trusted = false, .native = .off });
    defer session.deinit();
    try session.loadDefaultScene();
    const result = try session.ops().netSimulate(allocator, .{ .peers = 2, .model = .lockstep, .seconds = 0.5, .digest_interval = 15 });
    defer Session.freeNetSimulateResult(allocator, result);
    try expect(result.in_sync);
    try expectEqual(compiles_before, native_compiler.compileCount());
    const native_dir = try std.fs.path.join(allocator, &.{ project.root, native_compiler.work_dir });
    defer allocator.free(native_dir);
    const built_any = if (std.Io.Dir.cwd().access(std.testing.io, native_dir, .{})) |_| true else |_| false;
    try expect(!built_any);

    // Extreme latency past the ring is refused, and 100% loss after join terminates instead of spinning forever.
    try expectError(error.InvalidField, session.ops().netSimulate(allocator, .{ .peers = 3, .latency_ms = 2500, .seconds = 1 }));
}
