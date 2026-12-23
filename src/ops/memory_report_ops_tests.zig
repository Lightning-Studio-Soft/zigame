//! **"What holds the memory?" over a real `Session`** (docs/TESTING.md →
//! "What holds the memory?"), on a graphics card that says what each picture
//! takes (`frame_report_fixture.zig`): what goes on growing is named with the
//! table it is in, what is only large by its file, and the game a person has
//! open is not touched. What the real card holds is `gpu/held_memory_tests.zig`.
const std = @import("std");
const api = @import("api.zig");
const harness = @import("../harness/harness.zig");
const fixtures = @import("../assets/fixtures.zig");
const state_snapshot = @import("../net/state_snapshot.zig");
const fixture_mod = @import("frame_report_fixture.zig");

const Fixture = fixture_mod.Fixture;
const report = harness.memory_report;
const testing = std.testing;
const allocator = std.testing.allocator;

/// Twenty more tables a frame, and none ever let go: some 8 MB a minute.
const forgets_nothing =
    \\function on_update(self, dt)
    \\  self.trail = self.trail or {}
    \\  for step = 1, 20 do self.trail[#self.trail + 1] = { x = step, y = dt } end
    \\end
    \\
;

fn ask(fixture: *Fixture, request: api.MemoryReportRequest) !api.MemoryReport {
    defer fixture.card.leave();
    return fixture.session.ops().memoryReport(allocator, request);
}

fn rowOf(rows: []const report.Row, name: []const u8) !*const report.Row {
    for (rows) |*row| if (std.mem.eql(u8, row.name, name)) return row;
    std.debug.print("no row called \"{s}\" among:\n", .{name});
    for (rows) |*row| std.debug.print("  \"{s}\" {d} {d}\n", .{ row.name, row.room.total(), row.grew });
    return error.NoSuchRow;
}

fn expectSays(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) != null) return;
    std.debug.print("\"{s}\" is not in: {s}\n", .{ part, text });
    return error.NotSaid;
}

test "a run of a game whose script never forgets names the script, whose it is, and the table to empty" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.write("scripts/player.lua", forgets_nothing);
    const player = try fixture.spawn("Player", "{\"Transform\":{},\"Script\":{\"path\":\"scripts/player.lua\"}}");
    // Far larger, and it is there from the start.
    _ = try fixture.spawn("Wall", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"white\"},\"Material\":{\"base_color_texture\":\"assets/wall.png\"}}");
    try fixture.save();
    const world_before = fixture.session.stateDigest();
    const frame_before = fixture.session.frame;

    const answer = try ask(&fixture, .{ .frames = api.default_memory_frames, .width = 320, .height = 200 });
    defer answer.deinit();
    const found = &answer.report;
    const first = found.culprit().?;
    try testing.expect(found.grows and found.of_run and !found.over);
    try expectSays(found.verdict, "It grew the whole time, by ");
    try testing.expectEqualStrings("scripts/player.lua", first.name);
    try testing.expectEqual(@as(?u32, player), first.entity);
    try expectSays(first.what, "The script scripts/player.lua on Player keeps ");
    try expectSays(first.what, " of it in `self.trail`, which has 12,000 entries.");
    try testing.expectEqualStrings("If `self.trail` should have stopped growing by now, take out of it what is not needed any more, in scripts/player.lua. " ++
        "To find out whether it stops, play longer: `zigame perf <dir> --memory --frames 2400` (`get_perf` with `memory` and `frames`).", first.next);
    // Twenty tables of two numbers sixty times a second, by Lua's own sizes.
    try testing.expectApproxEqRel(20 * 60 * 60 * 120, first.growth.?.a_minute, 0.15);
    // The picture is told after it, and did not grow.
    try testing.expectEqualStrings("assets/wall.png", found.findings[1].name);
    try testing.expectEqual(0, (try rowOf(found.files, "assets/wall.png")).grew);
    try testing.expectApproxEqAbs(9, found.seconds, 0.01);

    // The game a person has open did not move, and nothing of the run is kept.
    try testing.expectEqual(world_before, fixture.session.stateDigest());
    try testing.expectEqual(frame_before, fixture.session.frame);
    try testing.expectEqual(api.PlayState.stopped, fixture.session.play_state);
    try testing.expectEqual(0, fixture.session.memory_looks.kept.items.len);
}

test "a table that is filled on purpose and is full before the run ends is not called growing" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // A map that is built in the first six seconds.
    try fixture.write("scripts/map.lua",
        \\function on_update(self, dt)
        \\  self.map = self.map or {}
        \\  for step = 1, 20 do
        \\    if #self.map < 7200 then self.map[#self.map + 1] = { x = step, y = dt } end
        \\  end
        \\end
        \\
    );
    _ = try fixture.spawn("Map", "{\"Transform\":{},\"Script\":{\"path\":\"scripts/map.lua\"}}");
    try fixture.save();
    const answer = try ask(&fixture, .{ .frames = api.default_memory_frames, .width = 320, .height = 200 });
    defer answer.deinit();
    errdefer std.debug.print("{s}\n{s}\n", .{ answer.report.verdict, answer.report.next() });
    try testing.expect(!answer.report.grows);
    try expectSays(answer.report.verdict, "It holds ");
    try testing.expect((try rowOf(answer.report.grew, "scripts/map.lua")).grew > 500_000);
}

test "a picture is as tall as it ever was in a run, and as tall as it is in the game that is open" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    _ = try fixture.spawn("Wall", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"white\"},\"Material\":{\"base_color_texture\":\"assets/wall.png\"}}");
    try fixture.save();
    fixture.card.drawn_px = 40;
    // The player walks up to it for a second, half way between two looks.
    fixture.card.near = .{ .from = 440, .until = 500, .px = 900 };
    const run = try ask(&fixture, .{ .frames = api.default_memory_frames, .width = 320, .height = 200 });
    defer run.deinit();
    try expectSays(run.report.culprit().?.what, ", never more than 900 pixels tall in this run.");
    try expectSays(run.report.next(), "Make assets/wall.png 1024 pixels wide or tall at most, unless a player gets nearer to it: ");
    const open = try ask(&fixture, .{});
    defer open.deinit();
    try expectSays(open.report.culprit().?.what, ", 40 pixels tall in the picture.");
}

test "a short run tells what grew, and claims of nothing that it goes on" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.write("scripts/player.lua", forgets_nothing);
    _ = try fixture.spawn("Player", "{\"Transform\":{},\"Script\":{\"path\":\"scripts/player.lua\"}}");
    try fixture.save();
    const answer = try ask(&fixture, .{ .frames = 120, .width = 320, .height = 200 });
    defer answer.deinit();
    try testing.expect(!answer.report.grows);
    try testing.expect((try rowOf(answer.report.grew, "scripts/player.lua")).grew > 100_000);
    try testing.expectApproxEqAbs(80.0 / 60.0, answer.report.seconds, 0.01);
}

test "what a script throws away is collected before a run looks, and is not told as kept" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // A megabyte a frame, and none of it kept.
    try fixture.write("scripts/smoke.lua",
        \\function on_update(self, dt)
        \\  local puffs = {}
        \\  for step = 1, 8000 do puffs[step] = { x = step, y = dt } end
        \\end
        \\
    );
    _ = try fixture.spawn("Smoke", "{\"Transform\":{},\"Script\":{\"path\":\"scripts/smoke.lua\"}}");
    try fixture.save();
    const answer = try ask(&fixture, .{ .frames = 30, .width = 320, .height = 200 });
    defer answer.deinit();
    const rest = try rowOf(answer.report.others, "the scripts' code, and what Lua has not collected yet");
    if (rest.room.total() < 64 * 1024) return;
    std.debug.print("{d} bytes are told as kept that nobody keeps\n", .{rest.room.total()});
    return error.NotCollected;
}

test "a run over its budget is told so, with the file that takes the most of it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    for ([_][]const u8{ "assets/wall.png", "assets/floor.png" }, 0..) |file, index| {
        var buffer: [240]u8 = undefined;
        const parts = try std.fmt.bufPrint(&buffer, "{{\"Transform\":{{}},\"MeshRenderer\":{{\"mesh\":\"plane\",\"material\":\"white\"}},\"Material\":{{\"base_color_texture\":\"{s}\"}}}}", .{file});
        _ = try fixture.spawn(if (index == 0) "Wall" else "Floor", parts);
    }
    try fixture.save();
    const answer = try ask(&fixture, .{ .frames = 30, .width = 320, .height = 200 });
    defer answer.deinit();
    const found = &answer.report;
    try testing.expectEqual(2 * fixture_mod.picture_bytes, found.room.card);
    try testing.expectEqual(report.Kind.textures, found.culprit().?.kind);
    try expectSays(found.culprit().?.what, " takes 64 MB of the graphics card's memory: 4096 x 4096 pixels, not compressed.");
    try testing.expectEqualStrings("textures", found.kinds[0].name);
    try testing.expectEqual(2 * fixture_mod.picture_bytes, found.kinds[0].room.card);
}

test "as it plays, the first answer is what there is, and the next what grew since" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try session.ops().setPlayState(.playing);
    {
        const answer = try ask(&fixture, .{});
        defer answer.deinit();
        try testing.expectEqual(0, answer.report.seconds);
        try testing.expectEqual(0, answer.report.grew.len);
        try testing.expect(!answer.report.of_run);
    }
    // Each look finds thousands more of them, some seconds later.
    for (0..2) |round| {
        for (0..4_000) |number| {
            var buffer: [32]u8 = undefined;
            _ = try fixture.spawn(try std.fmt.bufPrint(&buffer, "Bullet {d}", .{round * 4_000 + number}), "{\"Transform\":{}}");
        }
        fixture.card.spent_ns += 10 * std.time.ns_per_s;
        const answer = try ask(&fixture, .{});
        defer answer.deinit();
        const found = &answer.report;
        try testing.expectApproxEqAbs(@as(f64, @floatFromInt(10 * (round + 1))), found.seconds, 0.01);
        const grown = try rowOf(found.grew, if (round == 0) "Bullet x 4,000" else "Bullet x 8,000");
        try testing.expect(grown.grew > 4_000 * 100);
        // Two looks cannot tell what goes on growing; the third can.
        try testing.expectEqual(round == 1, found.grows);
        if (round == 0) continue;
        try testing.expectEqualStrings("Bullet", found.culprit().?.name);
        try expectSays(found.culprit().?.what, "8,000 entities called Bullet take ");
        try testing.expectEqualStrings("If their number should have stopped growing by now, destroy Bullet when it is done with: " ++
            "give it a Lifetime, or call `zigame.world.destroy`. To find out whether it stops, look again in a minute.", found.next());
    }
    // Asked again at once, it is compared with the same looks: no new one is kept.
    {
        const answer = try ask(&fixture, .{});
        defer answer.deinit();
        try testing.expectEqual(3, session.memory_looks.kept.items.len);
        try testing.expectApproxEqAbs(20, answer.report.seconds, 0.01);
    }
    // From here on, what is there is where it begins.
    const fresh = try ask(&fixture, .{ .from_here = true });
    defer fresh.deinit();
    try testing.expectEqual(0, fresh.report.seconds);
    try testing.expect(!fresh.report.grows);
    try testing.expectEqual(1, session.memory_looks.kept.items.len);
}

test "a scene load and a Stop begin the looks again, and they span the time since then" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try fixture.save();
    for (0..3) |round| {
        // Every level has more in it than the one before.
        try session.ops().loadScene(session.scene_path.?);
        for (0..(round + 1) * 300) |_| _ = try fixture.spawn("Crate", "{\"Transform\":{}}");
        fixture.card.spent_ns += 10 * std.time.ns_per_s;
        const answer = try ask(&fixture, .{});
        defer answer.deinit();
        try testing.expectEqual(0, answer.report.seconds);
        try testing.expectEqual(0, answer.report.grew.len);
    }
    try session.ops().setPlayState(.playing);
    for (1..12) |round| {
        fixture.card.spent_ns += 10 * std.time.ns_per_s;
        const answer = try ask(&fixture, .{});
        defer answer.deinit();
        try testing.expectApproxEqAbs(@as(f64, @floatFromInt(10 * round)), answer.report.seconds, 0.01);
    }
    const kept = session.memory_looks.kept.items;
    try testing.expectEqual(3, kept.len);
    const whole = kept[2].moment.seconds - kept[0].moment.seconds;
    try testing.expect(kept[2].moment.seconds - kept[1].moment.seconds >= whole / 4);

    try session.ops().setPlayState(.stopped);
    fixture.card.spent_ns += 10 * std.time.ns_per_s;
    const stopped = try ask(&fixture, .{});
    defer stopped.deinit();
    try testing.expectEqual(0, stopped.report.seconds);
}

test "what the session counts as its own is told once, all of it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try fixture.write("scripts/player.lua", forgets_nothing);
    _ = try fixture.spawn("Player", "{\"Transform\":{},\"Script\":{\"path\":\"scripts/player.lua\"}}");
    // Lists of five have room for five, which nothing but Lua can tell.
    try fixture.write("scripts/palette.lua",
        \\function on_start(self)
        \\  self.colours = {}
        \\  for step = 1, 8000 do self.colours[step] = { step, 0, 0, 1, 1 } end
        \\end
        \\
    );
    _ = try fixture.spawn("Palette", "{\"Transform\":{},\"Script\":{\"path\":\"scripts/palette.lua\"}}");
    const crate = try fixtures.cubeGlb(allocator);
    defer allocator.free(crate);
    try fixture.write("assets/crate.glb", crate);
    _ = try fixture.spawn("Crate", "{\"Transform\":{\"position\":[0,-3,0]},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"mesh\",\"mesh\":\"assets/crate.glb\"}}");
    try session.ops().setPlayState(.playing);
    try session.ops().step(30);
    const answer = try ask(&fixture, .{});
    defer answer.deinit();
    const found = &answer.report;
    var beside: u64 = 0;
    for (found.kinds) |*kind| switch (kind.kind) {
        .scripts, .entities, .engine => beside += kind.room.beside,
        else => {},
    };
    // The triangles of the crate are the session's too, and told as physics.
    const box = try rowOf(found.files, "assets/crate.glb");
    try testing.expectEqual(report.Kind.physics, box.kind);
    try expectSays(box.note, "12 triangles to bump into");
    const triangles = 24 * @sizeOf([3]f32) + 36 * @sizeOf(u32);
    if (session.counting.live_bytes != beside + triangles) {
        for (found.kinds) |*kind| std.debug.print("  {s} {d}\n", .{ kind.name, kind.room.beside });
        for (found.others) |*other| std.debug.print("    {s} {d}\n", .{ other.name, other.room.beside });
        for (found.files) |*file| std.debug.print("    {s} {d}\n", .{ file.name, file.room.beside });
        std.debug.print("  Lua {d}, the world {d}\n", .{ session.scripts.?.limiter.used, session.world.storageBytes() });
    }
    try testing.expectEqual(session.counting.live_bytes, beside + triangles);
    _ = try rowOf(found.others, "bodies, their simple shapes and their contacts");
}

test "the bodies of a rollback match are told, in the memory that goes back with them" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    for (0..30) |_| _ = try fixture.spawn("Crate", "{\"Transform\":{},\"RigidBody\":{},\"Collider\":{}}");
    try session.ops().setPlayState(.playing);
    try state_snapshot.begin(session);
    defer state_snapshot.end(session);
    try session.ops().step(10);
    const answer = try ask(&fixture, .{});
    defer answer.deinit();
    const in_it = session.physics.?.rewindBytes();
    try testing.expect(in_it > 30 * 1024);
    const bodies = try rowOf(answer.report.others, "bodies, their simple shapes and their contacts");
    try testing.expect(bodies.room.beside >= in_it);
}

test "without a renderer the report says that the graphics card was not asked" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.session.renderer = null;
    const answer = try ask(&fixture, .{ .frames = 12 });
    defer answer.deinit();
    try testing.expect(answer.report.no_card);
    try expectSays(answer.report.verdict, "What the graphics card holds is not in it: nothing can be drawn here.");
    try testing.expectEqual(0, answer.report.room.card);
}

test "a report refuses a run or a picture that is too large, and a replay that is not there" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try testing.expectError(error.InvalidField, ask(&fixture, .{ .frames = api.max_bench_frames + 1 }));
    try testing.expectError(error.InvalidField, ask(&fixture, .{ .frames = 10, .width = api.max_render_side + 1, .height = 100 }));
    try testing.expectError(error.NotFound, ask(&fixture, .{ .replay = "replays/none.replay" }));
}
