//! The pre-release review's findings on saved games, the progress file and
//! the crowds a save carries (round "release", fixer "save"). Each test failed
//! on the code before its fix; the names start `review_save_` so one filter
//! runs them all.
const std = @import("std");
const builtin = @import("builtin");
const ops_mod = @import("../ops/ops.zig");
const gameflow_ops = @import("../ops/gameflow_ops.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A fresh project in a temporary folder, with a folder beside it that is
/// not the project's (`outside/`), where a cloned project's links point.
const Sandbox = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    outside: []u8,
    session: ?*Session = null,

    fn init() !Sandbox {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        const outside = try std.fs.path.join(allocator, &.{ buffer[0..length], "outside" });
        errdefer allocator.free(outside);
        var project = try Project.createWithOptions(allocator, root, "empty", "Linked", .{ .git = false });
        project.deinit();
        try tmp.dir.createDirPath(io, "outside");
        try tmp.dir.writeFile(io, .{ .sub_path = "outside/settings.json", .data = "theirs" });
        try tmp.dir.writeFile(io, .{ .sub_path = "outside/progress.json", .data = "theirs" });
        return .{ .tmp = tmp, .root = root, .outside = outside };
    }

    fn open(self: *Sandbox) !*Session {
        const session = try Session.open(allocator, io, self.root);
        self.session = session;
        return session;
    }

    fn deinit(self: *Sandbox) void {
        if (self.session) |session| session.deinit();
        allocator.free(self.root);
        allocator.free(self.outside);
        self.tmp.cleanup();
    }

    /// What `outside/<name>` holds now ("" when it is gone).
    fn outsideFile(self: *Sandbox, name: []const u8) ![]u8 {
        const path = try std.fs.path.join(allocator, &.{ "outside", name });
        defer allocator.free(path);
        return self.tmp.dir.readFileAlloc(io, path, allocator, .limited(1 << 16)) catch |err| switch (err) {
            error.FileNotFound => return allocator.dupe(u8, ""),
            else => return err,
        };
    }

    fn expectOutsideKept(self: *Sandbox, name: []const u8) !void {
        const text = try self.outsideFile(name);
        defer allocator.free(text);
        try expectEqualStrings("theirs", text);
    }
};

test "review_save_ S1: a project's saves folder that is a symbolic link is never written, read or emptied through" {
    // `git clone` keeps symbolic links: a stranger's project with
    // `saves -> ~/.config/Code/User` had `save_game {"slot":"settings"}` (or a
    // timer reaction on Play, no prompt) overwrite `settings.json` there,
    // `delete_save` delete it, and the progress file land beside it.
    if (builtin.target.cpu.arch.isWasm()) return error.SkipZigTest;
    var box = try Sandbox.init();
    defer box.deinit();
    var root_dir = try std.Io.Dir.cwd().openDir(io, box.root, .{});
    defer root_dir.close(io);
    root_dir.deleteTree(io, "saves") catch {};
    root_dir.symLink(io, box.outside, "saves", .{ .is_directory = true }) catch return error.SkipZigTest;

    const session = try box.open();
    const ops = session.ops();
    try std.testing.expectError(error.IoFailed, ops.saveGame(.{ .slot = "settings" }));
    try box.expectOutsideKept("settings.json");
    try std.testing.expectError(error.IoFailed, ops.deleteSave("settings"));
    try box.expectOutsideKept("settings.json");
    try std.testing.expectError(error.IoFailed, ops.listSaves(allocator));
    try std.testing.expectError(error.IoFailed, ops.loadGame("settings"));

    // The progress file goes through the same door: a volume the player moves
    // writes nothing there, and `reset_progress` deletes nothing there.
    _ = gameflow_ops.setVolume(session, "master", 0.5);
    try box.expectOutsideKept("progress.json");
    try std.testing.expectError(error.IoFailed, ops.resetProgress());
    try box.expectOutsideKept("progress.json");
}

test "review_save_ S1: a slot file that is a symbolic link is never written through" {
    if (builtin.target.cpu.arch.isWasm()) return error.SkipZigTest;
    var box = try Sandbox.init();
    defer box.deinit();
    var root_dir = try std.Io.Dir.cwd().openDir(io, box.root, .{});
    defer root_dir.close(io);
    try root_dir.createDirPath(io, "saves");
    const target = try std.fs.path.join(allocator, &.{ box.outside, "settings.json" });
    defer allocator.free(target);
    root_dir.symLink(io, target, "saves/settings.json", .{}) catch return error.SkipZigTest;
    const progress_target = try std.fs.path.join(allocator, &.{ box.outside, "progress.json" });
    defer allocator.free(progress_target);
    try root_dir.symLink(io, progress_target, "saves/progress.json", .{});

    const session = try box.open();
    const ops = session.ops();
    try std.testing.expectError(error.IoFailed, ops.saveGame(.{ .slot = "settings" }));
    try box.expectOutsideKept("settings.json");
    _ = gameflow_ops.setVolume(session, "master", 0.5);
    try box.expectOutsideKept("progress.json");

    // A real slot beside the links still saves and loads.
    try ops.saveGame(.{ .slot = "mine" });
    try ops.loadGame("mine");
}

// ─── The save format itself (`save.zig`) ───────────────────────────────────

const save = @import("save.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const bench = @import("../harness/bench.zig");

const Fixture = struct {
    world: World,
    registry: ComponentRegistry,

    fn init() !Fixture {
        var self = Fixture{ .world = World.init(allocator), .registry = ComponentRegistry.init(allocator) };
        try components.registerBuiltins(&self.registry);
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.registry.deinit();
        self.world.deinit();
    }

    /// A live `Persist` entity at `id` with `key`.
    fn persist(self: *Fixture, id: u32, key: []const u8) !void {
        try self.world.createEntityWithId(id);
        var mark = components.Persist{};
        @memcpy(mark.key[0..key.len], key);
        mark.key_len = @intCast(key.len);
        try self.world.setComponent(id, components.Persist, mark);
    }
};

test "review_save_s2: script states nested past the JSON writer's stack are refused, not a crash" {
    // `readWith` re-wrote `script_states` with std's `Stringify`, whose nesting
    // stack holds 256 levels under safety checks (level 257 indexed out of
    // bounds) and which recurses in every build: a stranger's save, loaded by
    // `load_game` or a reaction row, took the process down.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    try text.appendSlice(allocator, "{\"zigame_save\":1,\"entities\":[],\"script_states\":{\"1\":");
    try text.appendNTimes(allocator, '[', 300);
    try text.appendNTimes(allocator, ']', 300);
    try text.appendSlice(allocator, "}}");
    var restored = save.RestoredExtras{ .allocator = allocator };
    defer restored.deinit();
    try std.testing.expectError(error.NotASave, save.readWith(allocator, &fixture.world, &fixture.registry, text.items, &restored));
    try std.testing.expectError(error.NotASave, save.summarize(allocator, text.items));
    // A state nested as deep as a script's own table may be still loads.
    var fine: std.ArrayList(u8) = .empty;
    defer fine.deinit(allocator);
    try fine.appendSlice(allocator, "{\"zigame_save\":1,\"entities\":[],\"script_states\":{\"1\":{\"a\":");
    try fine.appendNTimes(allocator, '[', 40);
    try fine.appendNTimes(allocator, ']', 40);
    try fine.appendSlice(allocator, "}}}");
    _ = try save.readWith(allocator, &fixture.world, &fixture.registry, fine.items, &restored);
    try expect(restored.script_states_json != null);
}

test "review_save_s3: a save of many entities over as many live ones loads in linear time, matched as before" {
    // Every saved entity counted its key over the whole document, every live
    // `Persist` entity scanned it again, and a key match walked the live
    // entities checking each against every mapping made so far: O(N^2) to
    // O(N^3). An 8 MiB save holds ~330k entities, a hang on load.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const keyed: u32 = 1200;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    try text.appendSlice(allocator, "{\"zigame_save\":1,\"entities\":[");
    // Keyed: live at 1..N, saved at N+1..2N, so each one is matched by key.
    var index: u32 = 0;
    while (index < keyed) : (index += 1) {
        var key_buffer: [16]u8 = undefined;
        const key = try std.fmt.bufPrint(&key_buffer, "k{d}", .{index});
        try fixture.persist(index + 1, key);
        if (index != 0) try text.append(allocator, ',');
        try text.print(allocator, "{{\"id\":{d},\"key\":\"{s}\",\"components\":{{}}}}", .{ keyed + 1 + index, key });
    }
    // Shared key: the brief's `{"id":i,"key":"k"}`, never unique, each created.
    const shared: u32 = 8000;
    index = 0;
    while (index < shared) : (index += 1) {
        try text.print(allocator, ",{{\"id\":{d},\"key\":\"k\"}}", .{100_000 + index});
    }
    try text.appendSlice(allocator, "]}");

    var restored = save.RestoredExtras{ .allocator = allocator };
    defer restored.deinit();
    var clock = bench.Stopwatch.start(io);
    const applied = try save.readWith(allocator, &fixture.world, &fixture.registry, text.items, &restored);
    const took_ms = @as(f64, @floatFromInt(clock.lap())) / std.time.ns_per_ms;

    // Matched exactly as before: every keyed row found its live entity by key,
    // nothing live was destroyed, and only the shared-key rows were created.
    try std.testing.expectEqual(keyed + shared, applied.restored);
    try std.testing.expectEqual(shared, applied.created);
    try std.testing.expectEqual(@as(u32, 0), applied.removed);
    try std.testing.expectEqual(@as(u32, 1), restored.resolve(keyed + 1));
    try std.testing.expectEqual(keyed, restored.resolve(2 * keyed));
    try std.testing.expectEqual(@as(u32, 100_000), restored.resolve(100_000));

    const verdict = bench.clockVerdict();
    std.debug.print("review_save_s3: {d} saved entities loaded in {d:.0} ms\n", .{ keyed + shared, took_ms });
    if (verdict.trusted) try expect(took_ms < 2000) else std.debug.print("  not asserted: {s}\n", .{verdict.reason});
}

test "review_save_s6: a playtime no game clock holds reads as none, so the next save stays readable" {
    // `playtime: 1e300` passed the reader, became `inf` in the Session's f32
    // clock, and the next save wrote a playtime no reader takes back.
    if (builtin.target.cpu.arch.isWasm()) return error.SkipZigTest;
    var box = try Sandbox.init();
    defer box.deinit();
    var root_dir = try std.Io.Dir.cwd().openDir(io, box.root, .{});
    defer root_dir.close(io);
    try root_dir.createDirPath(io, "saves");
    try root_dir.writeFile(io, .{ .sub_path = "saves/far.json", .data = "{\"zigame_save\":1,\"playtime\":1e300}" });
    const session = try box.open();
    const ops = session.ops();
    try ops.loadGame("far");
    try ops.saveGame(.{ .slot = "next" });
    try ops.loadGame("next");
    const summary = try save.summarize(allocator, "{\"zigame_save\":1,\"playtime\":1e300}");
    defer save.freeSummary(allocator, summary);
    try std.testing.expectEqual(@as(f64, 0), summary.playtime);
}

test "review_save_s7: a slot that is the progress file in other letters, or a Windows device, is refused" {
    // `PROGRESS` is `progress.json` on Windows' and macOS' file systems, and
    // `con.json` / `nul.json` / `com1.json` are devices on Windows.
    for ([_][]const u8{ "PROGRESS", "Progress", "con", "CON", "nul", "aux", "prn", "com1", "COM9", "lpt1", "LPT9", "con.backup", "Nul.1" }) |slot| {
        if (save.slotIsValid(slot)) {
            std.debug.print("accepted: {s}\n", .{slot});
            return error.TestUnexpectedResult;
        }
    }
    for ([_][]const u8{ "console", "com", "com10", "nullable", "progress2", "auxiliary", "slot.con" }) |slot| {
        try expect(save.slotIsValid(slot));
    }
    try expect(save.slotFromFileName("PROGRESS.json") == null);
    try expect(save.slotFromFileName("nul.json") == null);
}

// ─── The crowds a save carries (`crowd/system.zig`, `simulation.zig`, `units.zig`) ───

const crowd_system = @import("../crowd/system.zig");
const Units = @import("../crowd/units.zig").Units;
const Transform = @import("../math/transform.zig").Transform;
const vec = @import("../math/vec.zig");

/// A world with `count` crowds of 300 slots, 40 units each, ticked a little.
const CrowdFixture = struct {
    world: World,
    crowds: crowd_system.Crowds,
    entities: [2]u32 = .{ 0, 0 },

    fn init(count: usize) !CrowdFixture {
        var self = CrowdFixture{ .world = World.init(allocator), .crowds = crowd_system.Crowds.init(allocator, io) };
        errdefer self.deinit();
        self.crowds.threads = 1;
        for (0..count) |index| {
            const crowd = try self.world.createNamedEntity("Swarm");
            try self.world.setComponent(crowd, Transform, .{ .position = vec.vec3(@as(f32, @floatFromInt(index)) * 50, 0, 0) });
            try self.world.setComponent(crowd, components.Crowd, .{ .capacity = 300, .spawn_at_start = 40, .spawn_radius = 3, .region_size = 40, .cell_size = 1, .speed = 3, .radius = 0.3 });
            self.entities[index] = crowd;
        }
        try self.crowds.sync(&self.world);
        try self.ticks(20);
        return self;
    }

    fn deinit(self: *CrowdFixture) void {
        self.crowds.deinit();
        self.world.deinit();
    }

    fn ticks(self: *CrowdFixture, frames: usize) !void {
        for (0..frames) |_| try self.crowds.tick(&self.world, 1.0 / 60.0);
    }

    /// Where crowd `which`'s rows start in `serialize`'s bytes, and how long.
    fn simBytes(bytes: []u8, which: usize) []u8 {
        var cursor: usize = 12;
        var index: usize = 0;
        while (true) : (index += 1) {
            const length = std.mem.readInt(u32, bytes[cursor + 16 ..][0..4], .little);
            if (index == which) return bytes[cursor + 20 ..][0..length];
            cursor += 20 + length;
        }
    }
};

test "review_save_s4: a crowd's clocks and counters at their top wrap, never crash the next tick" {
    // A save's `crowds` blob carries the crowd's tick count and the rows'
    // tick index, spawn and death totals as they are: 8 bytes of 0xFF each
    // panicked (integer overflow) on the next crowd tick or spawn.
    var fixture = try CrowdFixture.init(1);
    defer fixture.deinit();
    const bytes = try fixture.crowds.serialize(allocator);
    defer allocator.free(bytes);
    @memset(bytes[12 + 8 ..][0..8], 0xFF); // the crowd's `ticks`
    const sim = CrowdFixture.simBytes(bytes, 0);
    @memset(sim[16..40], 0xFF); // spawned, died, tick_index
    try fixture.crowds.restore(bytes);
    const instance = fixture.crowds.instanceOf(fixture.entities[0]).?;
    _ = instance.sim.spawn(5, .{ 0, 0, 0 }, 2);
    try fixture.ticks(30);
    try expect(instance.ticks < 100);
}

test "review_save_s4: a crowd blob that fails any check leaves every crowd exactly as it was" {
    // `Units.read` wrote the rows and emptied `slot_row` before its last
    // checks: a blob failing one kept junk ids, and the next reorder or reap
    // indexed `slot_row[id & slot_mask]` past the crowd's capacity (a panic,
    // a heap write in ReleaseFast). With two crowds, the first was restored
    // and the second not.
    var fixture = try CrowdFixture.init(2);
    defer fixture.deinit();
    const saved = try fixture.crowds.serialize(allocator);
    defer allocator.free(saved);
    try fixture.ticks(15);
    const digest = fixture.crowds.digest();

    const bad = try allocator.dupe(u8, saved);
    defer allocator.free(bad);
    // The second crowd's first unit names a slot past its capacity.
    const rows = CrowdFixture.simBytes(bad, 1)[40..];
    const count = std.mem.readInt(u32, rows[4..8], .little);
    const first_id = 12 + @as(usize, count) * 4 * 11;
    std.mem.writeInt(u32, rows[first_id..][0..4], 0x000F_FFFF, .little);
    try std.testing.expectError(error.Malformed, fixture.crowds.restore(bad));
    try std.testing.expectEqual(digest, fixture.crowds.digest());

    // A slot both in a row and on the free stack, and a generation of 0.
    @memcpy(bad, saved);
    const rows_again = CrowdFixture.simBytes(bad, 1)[40..];
    const free_at = 12 + @as(usize, count) * (4 * 11 + 4 + 1);
    const first_slot = std.mem.readInt(u32, rows_again[12 + @as(usize, count) * 4 * 11 ..][0..4], .little) & 0xFFFFF;
    std.mem.writeInt(u32, rows_again[free_at..][0..4], first_slot, .little);
    try std.testing.expectError(error.Malformed, fixture.crowds.restore(bad));
    try std.testing.expectEqual(digest, fixture.crowds.digest());

    // An accumulator that is not a number of seconds.
    @memcpy(bad, saved);
    std.mem.writeInt(u32, bad[12 + 4 ..][0..4], @bitCast(std.math.inf(f32)), .little);
    try std.testing.expectError(error.Malformed, fixture.crowds.restore(bad));
    try std.testing.expectEqual(digest, fixture.crowds.digest());

    try fixture.ticks(60);
    try fixture.crowds.restore(saved);
}

test "review_save_s4: a crowd blob whose rows are not numbers a step can use is refused" {
    // Found by the `crowd_state` fuzz target: a unit 3e38 m out in the blob
    // was clamped back into the region, moved an infinite distance, and its
    // walk phase hung the next step (`while (phase >= 1) phase -= 1` takes 1
    // away from a float that 1 no longer moves); a phase of 1e30 did the
    // same. A phase is 0 up to 1, a position or climb within a billion
    // metres, and every other row a finite number.
    var fixture = try CrowdFixture.init(2);
    defer fixture.deinit();
    const saved = try fixture.crowds.serialize(allocator);
    defer allocator.free(saved);
    const digest = fixture.crowds.digest();
    const bad = try allocator.dupe(u8, saved);
    defer allocator.free(bad);
    const count: usize = std.mem.readInt(u32, CrowdFixture.simBytes(bad, 1)[44..48], .little);
    // Rows are x, y, z, vx, vy, vz, hx, hz, health, phase, climb, `count` each.
    const phase_at = 52 + 9 * count * 4;
    for ([_]f32{ 1e30, 1, -0.25, std.math.inf(f32), std.math.nan(f32) }) |phase| {
        @memcpy(bad, saved);
        std.mem.writeInt(u32, CrowdFixture.simBytes(bad, 1)[phase_at..][0..4], @bitCast(phase), .little);
        try std.testing.expectError(error.Malformed, fixture.crowds.restore(bad));
        try std.testing.expectEqual(digest, fixture.crowds.digest());
    }
    for ([_]usize{ 0, 4, 8 }) |field| {
        @memcpy(bad, saved);
        std.mem.writeInt(u32, CrowdFixture.simBytes(bad, 1)[52 + field * count * 4 ..][0..4], @bitCast(std.math.nan(f32)), .little);
        try std.testing.expectError(error.Malformed, fixture.crowds.restore(bad));
        try std.testing.expectEqual(digest, fixture.crowds.digest());
    }
    // x, y, z and climb 3e38 m out (the fuzzer's unit), each in turn.
    for ([_]usize{ 0, 1, 2, 10 }) |field| {
        @memcpy(bad, saved);
        std.mem.writeInt(u32, CrowdFixture.simBytes(bad, 1)[52 + field * count * 4 + 22 * 4 ..][0..4], 0xFF7F_0000, .little);
        try std.testing.expectError(error.Malformed, fixture.crowds.restore(bad));
        try std.testing.expectEqual(digest, fixture.crowds.digest());
    }
    try fixture.crowds.restore(saved);
}

test "review_save_s4: a unit a billion metres out steps back into its region in one step, and the save after reads back" {
    // The step's own half of the fuzzer's hang: 1e9 m is a position `check`
    // takes, and a move of it was a walk phase near 1e9, which the old loop
    // took 1 away from until the float stopped moving (it never ended).
    var fixture = try CrowdFixture.init(1);
    defer fixture.deinit();
    const sim = &fixture.crowds.instanceOf(fixture.entities[0]).?.sim;
    sim.units.x[0] = -Units.max_coordinate;
    sim.units.climb[1] = Units.max_coordinate / 2;
    try fixture.ticks(4);
    for (sim.units.phase[0..sim.units.count]) |phase| try expect(phase >= 0 and phase < 1);
    const saved = try fixture.crowds.serialize(allocator);
    defer allocator.free(saved);
    try fixture.crowds.restore(saved);
}

test "review_save_s4: a crowd whose entity a load moved gets its rows back" {
    // `load_game` matched the crowd by its `Persist.key` to a live entity with
    // another id, then restored the crowds by the SAVED id: `NotFound`, and
    // the crowd kept whatever it had.
    if (builtin.target.cpu.arch.isWasm()) return error.SkipZigTest;
    var box = try Sandbox.init();
    defer box.deinit();
    const session = try box.open();
    const ops = session.ops();
    const swarm_json = "{\"Transform\":{\"position\":[0,0,0]},\"Crowd\":{\"capacity\":64,\"spawn_at_start\":6,\"region_size\":32,\"cell_size\":2},\"Persist\":{\"key\":\"swarm_main\"}}";
    const first = try ops.spawn(.{ .name = "Swarm", .components_json = swarm_json });
    try ops.setPlayState(.playing);
    try ops.step(20);
    try ops.saveGame(.{ .slot = "moved" });
    const digest = session.crowds.instanceOf(first).?.sim.digest();

    try ops.destroy(first);
    _ = try ops.spawn(.{ .name = "Filler", .components_json = "{\"Transform\":{\"position\":[0,0,0]}}" });
    const second = try ops.spawn(.{ .name = "Swarm", .components_json = swarm_json });
    try expect(second != first);
    try ops.step(1);
    try expect(session.crowds.instanceOf(second).?.sim.digest() != digest);
    try ops.loadGame("moved");
    try std.testing.expectEqual(digest, session.crowds.instanceOf(second).?.sim.digest());
}

/// A host ground that counts how often it is asked, and answers a tilted
/// plane (which a bilinear in-between gives back exactly).
const CountingGround = struct {
    calls: usize = 0,

    fn signature(_: *anyopaque) u64 {
        return 7;
    }

    fn heightAt(ctx: *anyopaque, x: f32, z: f32, _: f32) ?f32 {
        const self: *CountingGround = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        return 0.01 * x + 0.02 * z;
    }

    fn hook(self: *CountingGround) crowd_system.GroundHook {
        return .{ .ctx = self, .signature = signature, .heightAt = heightAt };
    }
};

/// How often a crowd of `region_size` metres on 1 m cells asks the ground.
fn groundCalls(region_size: f32) !struct { calls: usize, cells: usize, worst: f32 } {
    var world = World.init(allocator);
    defer world.deinit();
    var crowds = crowd_system.Crowds.init(allocator, io);
    defer crowds.deinit();
    crowds.threads = 1;
    var ground = CountingGround{};
    crowds.ground_hook = ground.hook();
    const crowd = try world.createNamedEntity("Horde");
    try world.setComponent(crowd, Transform, .{ .position = vec.vec3(0, 0, 0) });
    try world.setComponent(crowd, components.Crowd, .{ .capacity = 10, .spawn_at_start = 0, .region_size = region_size, .cell_size = 1, .radius = 0.5, .max_slope = 80 });
    try crowds.sync(&world);
    const field = &crowds.instanceOf(crowd).?.sim.field;
    var worst: f32 = 0;
    var cell: u32 = 0;
    while (cell < field.cellCount()) : (cell += 997) {
        const centre = field.cellCentre(cell);
        worst = @max(worst, @abs(field.ground[cell] - (0.01 * centre[0] + 0.02 * centre[1])));
    }
    return .{ .calls = ground.calls, .cells = field.cellCount(), .worst = worst };
}

test "review_save_s5: a crowd asks a procedural world for its ground a bounded number of times per rebuild" {
    // `layGround` asked the host's ground hook (a `Planet`'s `groundAlong`, up
    // to 1,024 density samples through the world's graph) once per flow-field
    // cell: a stranger's Crowd on a 1024 x 1024 field over a costly Planet
    // froze Play for one tick, and again after every edit.
    const big = try groundCalls(1024);
    std.debug.print("review_save_s5: {d} cells, {d} ground calls, worst {d:.5} m off the plane\n", .{ big.cells, big.calls, big.worst });
    try expect(big.calls <= 128 * 128); // `Crowds.max_ground_samples`
    try expect(big.worst < 1e-3);
    // The default crowd (100 m on 1 m cells) is still asked at every cell.
    const small = try groundCalls(100);
    try std.testing.expectEqual(small.cells, small.calls);
    try expect(small.worst < 1e-4);
}

test "review_save_state: a self.state that holds itself is refused by save_game as a bad state, not as out of memory" {
    // The script runtime refuses a cyclic `self.state` (`StateNotSaveable`,
    // fixer "lua"); `save_game` turned that into OutOfMemory, so the editor,
    // the CLI and the agent were told the machine ran out of memory.
    if (builtin.target.cpu.arch.isWasm()) return error.SkipZigTest;
    var box = try Sandbox.init();
    defer box.deinit();
    var root_dir = try std.Io.Dir.cwd().openDir(io, box.root, .{});
    defer root_dir.close(io);
    try root_dir.createDirPath(io, "scripts");
    try root_dir.writeFile(io, .{ .sub_path = "scripts/loop.lua", .data =
        \\function on_start(self)
        \\  self.state.me = self.state
        \\end
    });
    const session = try box.open();
    const ops = session.ops();
    _ = try ops.spawn(.{
        .name = "Looped",
        .components_json = "{\"Transform\":{},\"Persist\":{\"key\":\"looped\"},\"Script\":{\"path\":\"scripts/loop.lua\"}}",
    });
    try ops.setPlayState(.playing);
    try ops.step(1);
    try std.testing.expectError(error.InvalidField, ops.saveGame(.{ .slot = "looped" }));
}
