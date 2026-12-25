//! **The perf monitor over a real `Session`** (docs/TESTING.md → "The perf
//! monitor"): a scene with a deliberately slow script crosses the budget
//! and raises exactly ONE warning naming that script's entity and nobody
//! else; a steady scene and a single hitch raise none; `get_perf` answers the
//! numbers `Session.timings` holds; the budget is a `project.json` setting
//! with its doors.
//!
//! Every frame here is timed on a **virtual clock that advances with the Lua
//! the session has run** (`ScriptRuntime.instructions_total`, fifty
//! nanoseconds an instruction). A busy loop therefore takes "time" in exact
//! proportion to its work, everything else takes none, and the budget line is
//! crossed on the same frame on every machine — the wall clock never decides
//! a result in this file.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const perf_ops = @import("perf_ops.zig");
const harness = @import("../harness/harness.zig");
const components = @import("../components/mod.zig");
const particles = @import("../particles/particles.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const perf = harness.perf;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;
const allocator = std.testing.allocator;

/// Virtual nanoseconds per Lua VM instruction.
const ns_per_instruction: i96 = 50;

/// ~2 instructions an iteration: 200 000 of them is ~20 ms on this clock —
/// over a 16.6 ms budget on its own.
const slow_source =
    \\function on_update(self, dt)
    \\  local total = 0
    \\  for i = 1, 200000 do total = total + i end
    \\end
;

/// A coin that bobs: a handful of instructions a frame.
const idle_source =
    \\function on_update(self, dt)
    \\  self.state.t = (self.state.t or 0) + dt
    \\end
;

/// Slow on ONE frame only — a hitch, the way a level load or a spawn wave is.
const hitch_source =
    \\frames = 0
    \\function on_update(self, dt)
    \\  frames = frames + 1
    \\  if frames == 100 then
    \\    local total = 0
    \\    for i = 1, 1000000 do total = total + i end
    \\  end
    \\end
;

/// A clock whose reading is the Lua the session has run so far.
const LuaClock = struct {
    session: *const Session,

    fn read(ctx: *anyopaque) i96 {
        const self: *LuaClock = @ptrCast(@alignCast(ctx));
        const scripts = self.session.scripts orelse return 0;
        return @as(i96, @intCast(scripts.instructions_total)) * ns_per_instruction;
    }
};

/// An empty project with scripted entities, timed on the Lua clock.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    clock: *LuaClock,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "perf", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const clock = try allocator.create(LuaClock);
        clock.* = .{ .session = session };
        session.setPerfClock(.{ .virtual = .{ .ctx = clock, .read = LuaClock.read } });
        var fixture = Fixture{ .tmp = tmp, .root = root, .session = session, .clock = clock };
        try fixture.write("scripts/slow.lua", slow_source);
        try fixture.write("scripts/idle.lua", idle_source);
        try fixture.write("scripts/hitch.lua", hitch_source);
        return fixture;
    }

    fn deinit(self: *Fixture) void {
        self.session.setPerfClock(null);
        self.session.deinit();
        allocator.destroy(self.clock);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn write(self: *Fixture, relative: []const u8, source: []const u8) !void {
        const path = try std.fs.path.join(allocator, &.{ self.root, relative });
        defer allocator.free(path);
        if (std.fs.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(std.testing.io, dir);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = source });
    }

    /// A named entity running `script`.
    fn scripted(self: *Fixture, name: []const u8, script: []const u8) !api.Entity {
        var buffer: [160]u8 = undefined;
        const json = try std.fmt.bufPrint(&buffer, "{{\"Transform\":{{}},\"Script\":{{\"path\":\"{s}\"}}}}", .{script});
        return self.session.ops().spawn(.{ .name = name, .components_json = json });
    }

    fn perfNow(self: *Fixture) !api.PerfResult {
        return self.session.ops().getPerf(allocator);
    }
};

test "a deliberately slow script crosses the budget: exactly one warning, naming that script's entity" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const coin_a = try fixture.scripted("Coin A", "scripts/idle.lua");
    const tower = try fixture.scripted("Tower", "scripts/slow.lua");
    const coin_b = try fixture.scripted("Coin B", "scripts/idle.lua");
    const ops = fixture.session.ops();
    try ops.setPlayState(.playing);
    // Four seconds of a slow game.
    try ops.step(240);

    const result = try fixture.perfNow();
    defer Session.freePerfResult(allocator, result);
    try expectEqual(@as(usize, 1), result.warnings.len);
    const warning = result.warnings[0];
    try expectEqualStrings("scripts", warning.system);
    try expectEqual(@as(?api.Entity, tower), warning.entity);
    try expect(warning.entity != coin_a and warning.entity != coin_b);
    try expectEqualStrings("Tower", warning.entity_name);
    try expect(std.mem.startsWith(u8, warning.detail, "scripts/slow.lua · "));
    // Fired on the 45th slow frame; the first frame of play loads the chunks.
    try expectEqual(perf.warn_frames, warning.over_frames);
    try expect(warning.frame < 60);
    try expect(warning.frame_ms > result.budget_ms);
    try expect(warning.system_ms > 16.6);
    try expect(std.mem.indexOf(u8, warning.summary, "scripts went over the 16.6 ms budget") != null);
    // …and the whole window is still red: the latch is what kept it to one.
    try expectEqual(@as(u32, perf.window_frames), result.over_budget_frames);
}

test "a steady scene under the budget raises no warning" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    for ([_][]const u8{ "Coin A", "Coin B", "Coin C", "Coin D" }) |name| _ = try fixture.scripted(name, "scripts/idle.lua");
    const ops = fixture.session.ops();
    try ops.setPlayState(.playing);
    try ops.step(600);

    const result = try fixture.perfNow();
    defer Session.freePerfResult(allocator, result);
    try expectEqual(@as(usize, 0), result.warnings.len);
    try expectEqual(@as(u32, 0), result.over_budget_frames);
    try expectEqual(@as(u32, perf.window_frames), result.window_frames);
}

test "a single hitch is not a warning" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    _ = try fixture.scripted("Coin", "scripts/idle.lua");
    const spike = try fixture.scripted("Spawner", "scripts/hitch.lua");
    const ops = fixture.session.ops();
    try ops.setPlayState(.playing);
    try ops.step(98);
    // The hitch frame really was over the line, alone.
    try ops.step(2);
    const during = try fixture.perfNow();
    defer Session.freePerfResult(allocator, during);
    try expectEqual(@as(u32, 1), during.over_budget_frames);
    try expect(fixture.session.perf.latest().?.script_entity == spike);

    try ops.step(200);
    const after = try fixture.perfNow();
    defer Session.freePerfResult(allocator, after);
    try expectEqual(@as(usize, 0), after.warnings.len);
    try expectEqual(@as(u32, 0), after.over_budget_frames);
}

test "get_perf answers the numbers Session.timings holds" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    _ = try fixture.scripted("Coin", "scripts/idle.lua");
    _ = try fixture.scripted("Tower", "scripts/slow.lua");
    const ops = fixture.session.ops();
    try ops.setPlayState(.playing);
    try ops.step(90);

    const result = try fixture.perfNow();
    defer Session.freePerfResult(allocator, result);
    const timings = &fixture.session.timings;
    try expectEqual(timings.frames, result.frames);
    try expectEqual(timings.frameMs(), result.ms_per_frame);
    try expectEqual(timings.worstFrameMs(), result.worst_frame_ms);
    try expectEqual(timings.entities, result.entities);
    try expectEqual(timings.allocationsPerFrame(), result.allocations_per_frame);
    try expectEqual(fixture.session.counting.live_bytes, result.memory_bytes);
    try expect(result.memory_bytes > 0 and result.peak_memory_bytes >= result.memory_bytes);
    try expectEqual(perf.system_count, result.systems.len);
    for (result.systems) |system| {
        const which = harness.bench.System.parse(system.name) orelse return error.UnknownSystem;
        try expectEqual(timings.msPerFrame(which), system.ms_per_frame);
        try expectEqual(fixture.session.perf.windowMeanMs(which), system.window_ms);
    }
    // …and `get_timings`, the older door onto the same accumulator, agrees.
    const older = try ops.getTimings(allocator);
    defer allocator.free(older.systems);
    try expectEqual(older.ms_per_frame, result.ms_per_frame);
    for (older.systems, result.systems) |left, right| try expectEqual(left.ms_per_frame, right.ms_per_frame);
    // On the Lua clock everything but the scripts costs nothing at all.
    const scripts = result.systems[@backingInt(harness.bench.System.scripts)];
    try expect(scripts.last_ms > 16.6);
    try expectEqual(@as(f64, 0), result.systems[@backingInt(harness.bench.System.physics)].ms_per_frame);
}

test "Stop forgets the warnings but not their numbering, and a new Play can warn again" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    _ = try fixture.scripted("Tower", "scripts/slow.lua");
    const ops = fixture.session.ops();
    try ops.setPlayState(.playing);
    try ops.step(120);
    try expectEqual(@as(usize, 1), fixture.session.perf.warningList().len);
    const first = fixture.session.perf.warningList()[0].seq;

    try ops.setPlayState(.stopped);
    try expectEqual(@as(usize, 0), fixture.session.perf.warningList().len);
    try expectEqual(@as(usize, 0), fixture.session.perf.len);

    try ops.setPlayState(.playing);
    try ops.step(120);
    const list = fixture.session.perf.warningList();
    try expectEqual(@as(usize, 1), list.len);
    try expect(list[0].seq > first);
}

test "a render is billed to the next frame while playing, and never while stopped" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    _ = try fixture.scripted("Coin", "scripts/idle.lua");
    const session = fixture.session;
    // Stopped: a render every display frame, no frame to bill it to.
    session.noteRender(.{ .ns = 30_000_000, .draw_calls = 12, .triangles = 3000 });
    try expectEqual(@as(u32, 12), session.timings.draw_calls);
    try session.ops().setPlayState(.playing);
    try session.ops().step(1);
    try expectEqual(@as(u64, 0), session.perf.latest().?.systemNs(.render));

    session.noteRender(.{ .ns = 18_000_000, .draw_calls = 14, .triangles = 3200 });
    try session.ops().step(1);
    const billed = session.perf.latest().?;
    try expectEqual(@as(u64, 18_000_000), billed.systemNs(.render));
    try expect(session.perf.overBudget(billed.*));
    // Once: the frame after it has no render of its own.
    try session.ops().step(1);
    try expectEqual(@as(u64, 0), session.perf.latest().?.systemNs(.render));

    const result = try fixture.perfNow();
    defer Session.freePerfResult(allocator, result);
    try expectEqual(@as(u32, 14), result.draw_calls);
    try expectEqual(@as(u64, 3200), result.triangles);
    try expectEqual(session.timings.msPerFrame(.render), result.systems[@backingInt(harness.bench.System.render)].ms_per_frame);
}

test "the budget is a project.json setting the live monitor takes at once" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    const before = try ops.getPerfSettings(allocator);
    defer allocator.free(before);
    try expect(std.mem.indexOf(u8, before, "\"budget_ms\": 16.6") != null);

    // A 30 Hz game: the slow script's ~20 ms fits.
    try ops.setPerfSettings("{\"budget_ms\":33.3}");
    try std.testing.expectApproxEqAbs(@as(f64, 33.3), fixture.session.perf.budget_ms, 1e-9);
    const manifest_text = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(manifest_text);
    try expect(std.mem.indexOf(u8, manifest_text, "\"budget_ms\": 33.3") != null or std.mem.indexOf(u8, manifest_text, "\"budget_ms\":33.3") != null);
    _ = try fixture.scripted("Tower", "scripts/slow.lua");
    try ops.setPlayState(.playing);
    try ops.step(120);
    try expectEqual(@as(usize, 0), fixture.session.perf.warningList().len);

    // Refused, and nothing changes.
    try expectError(error.InvalidField, ops.setPerfSettings("{\"budget_ms\":0}"));
    try expectError(error.InvalidField, ops.setPerfSettings("{\"frames\":60}"));
    try std.testing.expectApproxEqAbs(@as(f64, 33.3), fixture.session.perf.budget_ms, 1e-9);

    // null is the default again — and a reopened session reads what was saved.
    try ops.setPerfSettings("{\"budget_ms\":null}");
    try std.testing.expectApproxEqAbs(perf.default_budget_ms, fixture.session.perf.budget_ms, 1e-9);
    try ops.setPerfSettings("{\"budget_ms\":8.3}");
    const reopened = try Session.open(allocator, std.testing.io, fixture.root);
    defer reopened.deinit();
    try std.testing.expectApproxEqAbs(@as(f64, 8.3), reopened.perf.budget_ms, 1e-9);
}

test "what effects may take is a quarter of the frame until the project names it, live and after a reopen" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    const effects = &fixture.session.effects;
    try std.testing.expectApproxEqAbs(@as(f32, 4.15), effects.budget_ms, 1e-5);
    try ops.setPerfSettings("{\"budget_ms\":8}");
    try expectEqual(@as(f32, 2), effects.budget_ms);
    try ops.setPerfSettings("{\"effects_ms\":6}");
    try expectEqual(@as(f32, 6), effects.budget_ms);
    // The frame's own budget is another number, and stays.
    try expectEqual(@as(f64, 8), fixture.session.perf.budget_ms);
    try expectError(error.InvalidField, ops.setPerfSettings("{\"effects_ms\":-1}"));
    try expectEqual(@as(f32, 6), effects.budget_ms);
    {
        const reopened = try Session.open(allocator, std.testing.io, fixture.root);
        defer reopened.deinit();
        try expectEqual(@as(f32, 6), reopened.effects.budget_ms);
    }
    try ops.setPerfSettings("{\"effects_ms\":0}");
    try expectEqual(@as(f32, 0), effects.budget_ms);
    try ops.setPerfSettings("{\"effects_ms\":null}");
    try expectEqual(@as(f32, 2), effects.budget_ms);
}

test "get_perf answers what each effect in the last picture takes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const none = try fixture.perfNow();
    defer Session.freePerfResult(allocator, none);
    try expect(!none.effects.any());
    fixture.session.effects.costs.count("bonfire", 1.5);
    fixture.session.effects.costs.count("bonfire", 0.5);
    const some = try fixture.perfNow();
    defer Session.freePerfResult(allocator, some);
    try expectEqual(@as(f32, 2), some.effects.ms);
    try expectEqual(@as(usize, 1), some.effects.slice().len);
    try expectEqualStrings("bonfire", some.effects.slice()[0].slice());
    try expectEqual(@as(u32, 2), some.effects.slice()[0].count);
}

test "a bench and a play-test run measure frames without filling the overlay or warning" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    _ = try fixture.scripted("Tower", "scripts/slow.lua");
    const ops = fixture.session.ops();
    const result = try ops.bench(allocator, .{ .frames = 120 });
    defer Session.freeBenchResult(allocator, result);
    try expectEqual(@as(usize, 0), fixture.session.perf.warningList().len);
    try expect(fixture.session.perf.enabled);
}

test "the warning names the emitter with the most live particles when particles took the time" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const ops = session.ops();
    const small = try ops.spawn(.{ .name = "Embers", .components_json = "{\"Transform\":{},\"ParticleEmitter\":{\"burst\":5,\"max_particles\":64}}" });
    const big = try ops.spawn(.{ .name = "Sparks", .components_json = "{\"Transform\":{},\"ParticleEmitter\":{\"burst\":400,\"max_particles\":512}}" });
    particles.burst(&session.world, small);
    particles.burst(&session.world, big);
    try expect(particles.system.aliveCount(&session.world, big) > particles.system.aliveCount(&session.world, small));

    var warning = perf.Warning{ .verdict = .{ .system = .particles, .over = 50, .window = 60, .frame_ms = 20, .system_ms = 15, .budget_ms = 16.6 } };
    perf_ops.attribute(session, &warning);
    try expectEqual(@as(?api.Entity, big), warning.entity);
    try expectEqualStrings("Sparks", warning.name());
    try expect(std.mem.endsWith(u8, warning.detail(), " particles"));

    // Physics names no body — a broad phase has no single slow one — but says
    // how many there are.
    var physics = perf.Warning{ .verdict = .{ .system = .physics, .over = 50, .window = 60, .frame_ms = 20, .system_ms = 15, .budget_ms = 16.6 } };
    perf_ops.attribute(session, &physics);
    try expect(physics.entity == null);
    try expect(std.mem.endsWith(u8, physics.detail(), "rigid bodies"));
    _ = components;
}

test "a warning about physics says how much of it is navigation" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const ops = session.ops();
    _ = try ops.spawn(.{ .name = "Floor", .components_json = "{\"Transform\":{\"position\":[0,-1,0]},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"size\":[9,1,9]}}" });
    for ([_][]const u8{ "Guard", "Dog" }) |name| _ = try ops.spawn(.{ .name = name, .components_json = "{\"Transform\":{},\"NavAgent\":{\"points\":[{\"position\":[4,0,4]}]}}" });
    try ops.setPlayState(.playing);
    try ops.step(2);
    try expect(session.nav.time.ticks > 0);
    // What a slow machine would have measured.
    session.nav.time.last_ns = 14_200_000;
    var warning = perf.Warning{ .verdict = .{ .system = .physics, .over = 50, .window = 60, .frame_ms = 20, .system_ms = 15, .budget_ms = 16.6 } };
    perf_ops.attribute(session, &warning);
    try expect(warning.entity == null);
    try expect(std.mem.endsWith(u8, warning.detail(), " rigid bodies · 14.2 ms a tick of it navigation, 2 agents"));
}

const Asked = struct {
    result: ?api.PerfResult = null,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

fn askPerf(ops: api.Ops, out: *Asked) void {
    defer out.done.store(true, .release);
    out.result = ops.getPerf(allocator) catch null;
}

test "get_perf from the MCP thread runs on the owner thread and its warning comes back whole" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    _ = try fixture.scripted("Tower", "scripts/slow.lua");
    const ops = fixture.session.ops();
    try ops.setPlayState(.playing);
    try ops.step(90);

    var asked = Asked{};
    const thread = try std.Thread.spawn(.{}, askPerf, .{ fixture.session.threadSafeOps(), &asked });
    while (!asked.done.load(.acquire)) {
        _ = fixture.session.pump();
        try std.Thread.yield();
    }
    thread.join();
    const result = asked.result orelse return error.NoAnswer;
    defer Session.freePerfResult(allocator, result);
    try expectEqual(@as(usize, 1), result.warnings.len);
    // The strings are the caller's copies, not views into the monitor.
    try expectEqualStrings("Tower", result.warnings[0].entity_name);
    fixture.session.perf.reset();
    try expectEqualStrings("Tower", result.warnings[0].entity_name);
}

test "a render warning names the mesh with the most triangles, while it is still in the scene" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const rock = try session.ops().spawn(.{ .name = "Rock", .components_json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"sphere\"}}" });
    session.noteRender(.{ .ns = 20_000_000, .draw_calls = 14, .triangles = 5000, .heaviest_entity = rock, .heaviest_triangles = 4200 });
    var warning = perf.Warning{ .verdict = .{ .system = .render, .over = 50, .window = 60, .frame_ms = 22, .system_ms = 20, .budget_ms = 16.6 } };
    perf_ops.attribute(session, &warning);
    try expectEqual(@as(?api.Entity, rock), warning.entity);
    try expectEqualStrings("Rock", warning.name());
    try expectEqualStrings("4200 of 5000 triangles · 14 draw calls", warning.detail());

    // Gone from the world: the counts, and no stale id to select.
    try session.ops().destroy(rock);
    var later = perf.Warning{ .verdict = warning.verdict };
    perf_ops.attribute(session, &later);
    try expect(later.entity == null);
    try expectEqualStrings("14 draw calls · 5000 triangles", later.detail());
}

// ─── The memory budget (Phase 18) ───────────────────────────────────────────

const mb: u64 = 1024 * 1024;

test "get_perf says how the textures stand, as the host's renderer did" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    {
        // A host that renders nothing has nothing to say.
        const result = try fixture.perfNow();
        defer Session.freePerfResult(allocator, result);
        try expect(result.textures == null);
    }
    const use = perf.TextureUse{ .blocks = .bc, .streaming = true, .budget_bytes = 1536 * mb, .held_bytes = 1400 * mb, .streamed = 384, .wanted_bytes = 1300 * mb, .blurred = 2, .loading = 3, .loading_bytes = 12 * mb };
    fixture.session.noteRender(.{ .textures = use });
    const result = try fixture.perfNow();
    defer Session.freePerfResult(allocator, result);
    try std.testing.expectEqualDeep(use, result.textures.?);
    // And in a line, for `zigame bench`.
    var line: std.Io.Writer.Allocating = .init(allocator);
    defer line.deinit();
    try use.print(&line.writer);
    try expectEqualStrings("  textures     1468.0 MB of 1610.6: 384 streamed, 1363.1 MB asked for, 2 blurred, 3 on their way\n", line.written());
}

test "get_perf answers memory by category: the world's storage, the Lua heap, what the renderer holds" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    _ = try fixture.scripted("Coin", "scripts/idle.lua");
    const ops = fixture.session.ops();
    try ops.setPlayState(.playing);
    try ops.step(3);
    // What a host's renderer reports with its render: only it knows the GPU.
    fixture.session.noteRender(.{ .texture_bytes = 40 * mb, .mesh_bytes = 2 * mb });

    const result = try fixture.perfNow();
    defer Session.freePerfResult(allocator, result);
    try expectEqual(40 * mb, result.memory[@backingInt(perf.MemoryCategory.gpu_textures)]);
    try expectEqual(2 * mb, result.memory[@backingInt(perf.MemoryCategory.meshes)]);
    try expectEqual(@as(u64, fixture.session.world.storageBytes()), result.memory[@backingInt(perf.MemoryCategory.ecs)]);
    // A running script has a heap, and it is the sandbox limiter's count.
    const lua = result.memory[@backingInt(perf.MemoryCategory.lua)];
    try expect(lua > 0);
    try expectEqual(@as(u64, fixture.session.scripts.?.limiter.used), lua);
    // No budget named: nothing to be over.
    try expectEqual(@as(u64, 0), result.memory_budget_bytes);
    try expectEqual(@as(u32, 0), result.memory_over_frames);
}

test "a memory budget in project.json: a game that sits over it warns once, and says where the memory is" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    _ = try fixture.scripted("Coin", "scripts/idle.lua");
    const ops = fixture.session.ops();
    try ops.setPerfSettings("{\"memory_budget_mb\":64}");
    try expectEqual(64 * mb, fixture.session.perf.memory_budget_bytes);
    try ops.setPlayState(.playing);
    // A second under the line, then two over it — as a host renders: every
    // frame reports what the renderer holds.
    var frame: u32 = 0;
    while (frame < 180) : (frame += 1) {
        fixture.session.noteRender(.{ .texture_bytes = if (frame < 60) 32 * mb else 96 * mb });
        try ops.step(1);
    }
    const result = try fixture.perfNow();
    defer Session.freePerfResult(allocator, result);
    try expectEqual(@as(usize, 1), result.warnings.len);
    const warning = result.warnings[0];
    try expectEqualStrings("memory", warning.system);
    try expect(std.mem.startsWith(u8, warning.summary, "memory went over the 64.0 MB budget on 45 of the last 60 frames"));
    try expect(std.mem.indexOf(u8, warning.summary, "GPU textures 96.0 MB") != null);
    try expect(std.mem.startsWith(u8, warning.detail, "textures 96.0"));
    try expectEqual(64 * mb, result.memory_budget_bytes);
    try expect(result.memory_over_frames >= perf.warn_frames);

    // The setting is in project.json, with its door.
    const saved = try ops.getPerfSettings(allocator);
    defer allocator.free(saved);
    try expect(std.mem.indexOf(u8, saved, "\"memory_budget_mb\": 64") != null);
    try expectError(error.InvalidField, ops.setPerfSettings("{\"memory_budget_mb\":1}"));
}

test "a GPU-driven crowd's counts ride the render into get_perf: drawn as meshes, as mid-distance meshes, as cards, culled, and hidden by occluders" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    session.noteRender(.{ .ns = 9_000_000, .draw_calls = 4, .triangles = 1_200_000, .crowd_meshes = 7_036, .crowd_lod_meshes = 151_326, .crowd_cards = 915_911, .crowd_culled = 518, .crowd_occluded = 311 });
    const result = try fixture.perfNow();
    defer Session.freePerfResult(allocator, result);
    try expectEqual(@as(u64, 7_036), result.crowd_meshes);
    try expectEqual(@as(u64, 151_326), result.crowd_lod_meshes);
    try expectEqual(@as(u64, 915_911), result.crowd_cards);
    try expectEqual(@as(u64, 518), result.crowd_culled);
    try expectEqual(@as(u64, 311), result.crowd_occluded);
}
