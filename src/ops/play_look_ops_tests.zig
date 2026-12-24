//! `play_look` over a real `Session` with a renderer that draws a flat colour
//! (docs/TESTING.md → "Play and look in one call"): the same run as the calls it stands for,
//! where it starts and how it leaves the game, `until`, what a row says, a failure in the
//! middle, and what is refused before the game is touched. The real pictures are
//! `gpu/play_look_render_tests.zig`.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const harness_ops = @import("harness_ops.zig");
const log_buffer = @import("log_buffer.zig");
const png = @import("../image/png.zig");
const World = @import("../ecs/world.zig").World;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

/// Draws one colour, the number of pictures so far, and refuses the picture it is told to.
const FlatRenderer = struct {
    drawn: u32 = 0,
    editor_drawn: u32 = 0,
    refuse: ?u32 = null,
    /// Logged with every picture: a test build's own log lines never reach the log buffer.
    says: []const u8 = "",

    fn render(ctx: *anyopaque, gpa: std.mem.Allocator, _: *const World, camera: api.CameraChoice, width: u32, height: u32, _: f32) anyerror![]u8 {
        const self: *FlatRenderer = @ptrCast(@alignCast(ctx));
        self.drawn += 1;
        if (self.says.len > 0) log_buffer.pushScoped(.err, "render", self.says);
        if (camera == .editor) self.editor_drawn += 1;
        if (self.refuse) |which| if (which == self.drawn) return error.Refused;
        const pixels = try gpa.alloc(u8, @as(usize, width) * height * 4);
        @memset(pixels, @intCast(self.drawn * 16));
        return pixels;
    }
    const vtable = ops_mod.Renderer.VTable{ .render = render };
    fn renderer(self: *FlatRenderer) ops_mod.Renderer {
        return .{ .ctx = @ptrCast(self), .vtable = &vtable };
    }
};

/// A top-down project whose `Player` moves with the arrow actions, opened with its scene.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    draws: *FlatRenderer,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "top_down_2d", "proj", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const draws = try allocator.create(FlatRenderer);
        draws.* = .{};
        session.setRenderer(draws.renderer());
        return .{ .tmp = tmp, .root = root, .session = session, .draws = draws };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.destroy(self.draws);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// An entity whose script does `body` on every update, `n` counting them from 1.
    fn script(self: *Fixture, body: []const u8) !void {
        const source = try std.fmt.allocPrint(allocator, "local n = 0\nfunction on_update(self, dt)\n  n = n + 1\n{s}\nend\n", .{body});
        defer allocator.free(source);
        const path = try std.fs.path.join(allocator, &.{ self.root, "scripts", "clock.lua" });
        defer allocator.free(path);
        try std.Io.Dir.cwd().createDirPath(std.testing.io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = source });
        _ = try self.session.ops().spawn(.{
            .name = "Clock",
            .components_json = "{\"Script\":{\"path\":\"scripts/clock.lua\",\"enabled\":true}}",
        });
    }

    fn look(self: *Fixture, request: api.PlayLookRequest) !api.PlayLookResult {
        var asked = request;
        asked.width = 32;
        asked.height = 18;
        return self.session.ops().playLook(allocator, asked);
    }

    fn picture(self: *Fixture, path: []const u8) !png.Image {
        const full = try std.fs.path.join(allocator, &.{ self.root, path });
        defer allocator.free(full);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, full, allocator, .limited(1 << 20));
        defer allocator.free(bytes);
        return png.decode(allocator, bytes);
    }
};

test "play_look leaves the same digests as the calls it stands for, one by one" {
    var one = try Fixture.init();
    defer one.deinit();
    var other = try Fixture.init();
    defer other.deinit();

    // The calls, one by one.
    const ops = one.session.ops();
    try ops.setPlayState(.stopped);
    try ops.setPlayState(.playing);
    try ops.setPlayState(.paused);
    var expected: [3]u64 = undefined;
    try ops.injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
    try ops.step(40);
    expected[0] = harness_ops.stateDigest(one.session);
    try ops.screenshot(.{ .path = "a.png", .width = 32, .height = 18 });
    try ops.injectInput(.{ .kind = .action, .name = "right", .phase = .release });
    try ops.injectInput(.{ .kind = .action, .name = "up", .frames = 12 });
    try ops.step(25);
    expected[1] = harness_ops.stateDigest(one.session);
    try ops.step(7);
    expected[2] = harness_ops.stateDigest(one.session);

    // The same in one call, held at the end of each of its moments in turn.
    const moments = [_]api.PlayMoment{
        .{ .input = &.{api.parseInputWord("right:hold").?}, .frames = 40 },
        .{ .input = &.{ api.parseInputWord("right:release").?, api.parseInputWord("up:12").? }, .frames = 25, .look = &.{} },
        .{ .frames = 7, .look = &.{ "game", "editor" }, .perf = true, .read = &.{"Player.Transform.position"} },
    };
    for (expected, 1..) |digest, count| {
        const result = try other.look(.{ .moments = moments[0..count], .end = .paused, .out = "shots/run" });
        defer result.deinit();
        try expectEqualStrings("", result.problem);
        try expectEqual(digest, harness_ops.stateDigest(other.session));
    }
    try expectEqual(@as(u64, 72), other.session.frame);
}

test "play_look starts from frame 0 and puts the game back, unless it is told otherwise" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    const at_rest = harness_ops.stateDigest(fixture.session);
    const moments = [_]api.PlayMoment{.{ .input = &.{api.parseInputWord("right:hold").?}, .frames = 30 }};

    // A run the person left going: the drive does not continue it.
    try ops.setPlayState(.playing);
    try ops.step(11);
    {
        const result = try fixture.look(.{ .moments = &moments, .out = "shots/run" });
        defer result.deinit();
        try expectEqual(@as(u64, 0), result.first_frame);
        try expectEqual(@as(u64, 30), result.rows[0].frame);
        try expectEqual(api.PlayState.stopped, result.play_state);
        try expectEqual(at_rest, harness_ops.stateDigest(fixture.session));
    }
    // From here: the run goes on, and is left as it was found, playing or paused.
    for ([_]api.PlayState{ .playing, .paused }) |found| {
        try ops.setPlayState(.stopped);
        try ops.setPlayState(.playing);
        try ops.step(11);
        try ops.setPlayState(found);
        const result = try fixture.look(.{ .moments = &moments, .from = .here, .out = "shots/run" });
        defer result.deinit();
        try expectEqual(@as(u64, 11), result.first_frame);
        try expectEqual(@as(u64, 41), result.rows[0].frame);
        try expectEqual(found, result.play_state);
    }
    const kept = try fixture.look(.{ .moments = &moments, .end = .playing, .out = "shots/run" });
    defer kept.deinit();
    try expectEqual(api.PlayState.playing, kept.play_state);
}

/// How often a row says `what` happened: 0 when it does not.
fn countOf(row: api.PlayLookRow, what: []const u8) u32 {
    for (row.events) |event| if (std.mem.eql(u8, event.what, what)) return event.count;
    return 0;
}

/// A row that is not what a test expects.
fn printRow(row: api.PlayLookRow) void {
    for (row.events) |event| std.debug.print("  {s} x{d} (frame {d})\n", .{ event.what, event.count, event.frame });
    for (row.logs) |line| std.debug.print("  [{s}] {s} x{d}\n", .{ line.level, line.text, line.count });
    for (row.reads) |read| std.debug.print("  {s} = {s}\n", .{ read.what, read.value });
}

test "play_look ends a moment on the frame its until happens, and says when it never did" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.script("  if n == 37 then zigame.emit(\"whistle\", {}) end");
    const moments = [_]api.PlayMoment{
        .{ .until = "whistle", .frames = 200 },
        .{ .until = "whistle", .frames = 15, .look = &.{} },
        .{ .until = "script_event", .frames = 1, .look = &.{} },
    };
    const result = try fixture.look(.{ .moments = &moments, .out = "shots/run" });
    defer result.deinit();
    try expectEqualStrings("", result.problem);
    try expectEqual(@as(?bool, true), result.rows[0].until_met);
    try expectEqual(@as(u32, 37), result.rows[0].stepped);
    // Once: an emit is recorded as it is called and again as it is delivered.
    try expectEqual(@as(u32, 1), countOf(result.rows[0], "whistle"));
    try expectEqual(@as(?bool, false), result.rows[2].until_met);
    // Never again: the second moment steps all it was given, and the drive goes on.
    try expectEqual(@as(usize, 3), result.rows.len);
    try expectEqual(@as(?bool, false), result.rows[1].until_met);
    try expectEqual(@as(u32, 15), result.rows[1].stepped);
    try expectEqual(@as(u32, 0), countOf(result.rows[1], "whistle"));
}

test "play_look counts an event of the engine's once, whether or not a script listens to it" {
    // The trace has a row where it happens and one where it reaches the scripts.
    for ([_][]const u8{ "", "  if n == 1 then zigame.on(\"timer\", function() end) end" }) |body| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.script(body);
        _ = try fixture.session.ops().spawn(.{ .name = "Bell", .components_json = "{\"Timer\":{\"duration\":0.1,\"mode\":\"repeat\"}}" });
        const moments = [_]api.PlayMoment{.{ .frames = 45, .look = &.{} }};
        const result = try fixture.look(.{ .moments = &moments, .out = "shots/run" });
        defer result.deinit();
        try expectEqualStrings("", result.problem);
        errdefer printRow(result.rows[0]);
        // Every sixth frame, from the sixth on.
        try expectEqual(@as(u32, 7), countOf(result.rows[0], "timer"));
    }
}

test "play_look tells an event with a longer name than an event keeps once, by its whole name" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const sent = "everybody_has_reached_the_last_checkpoint";
    try fixture.script("  if n == 3 then zigame.emit(\"" ++ sent ++ "\") end");
    // A row's event has no call: only what the event kept of the name is ever told.
    const rung = "the_bell_of_the_old_tower_has_been_rung";
    _ = try fixture.session.ops().spawn(.{ .name = "Bell", .components_json = "{\"Timer\":{\"duration\":0.5,\"mode\":\"once\",\"reactions\":[{\"on\":\"timer\",\"do\":\"emit_event\",\"target\":\"" ++ rung ++ "\"}]}}" });
    const moments = [_]api.PlayMoment{
        .{ .frames = 6, .look = &.{} },
        .{ .frames = 60, .until = rung, .look = &.{} },
    };
    const result = try fixture.look(.{ .moments = &moments, .out = "shots/run" });
    defer result.deinit();
    try expectEqualStrings("", result.problem);
    errdefer for (result.rows) |row| printRow(row);
    try expectEqual(@as(u32, 1), countOf(result.rows[0], sent));
    var told: u32 = 0;
    for (result.rows[0].events) |event| told += @intFromBool(std.mem.startsWith(u8, event.what, sent[0..20]));
    try expectEqual(@as(u32, 1), told);
    try expectEqual(@as(?bool, true), result.rows[1].until_met);
}

test "play_look sees a variable a script writes on the frame it is written, and once" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    try ops.setVariable(.{ .name = "coins", .number = 0, .declare = true });
    try ops.setVariable(.{ .name = "mood", .text = "calm", .declare = true });
    try fixture.script("  if n == 12 or n == 30 then zigame.vars.add(\"coins\", 1) end\n  zigame.vars.set(\"mood\", n < 20 and \"calm\" or \"up = down\")");
    const moments = [_]api.PlayMoment{
        .{ .until = "coins", .frames = 100, .look = &.{} },
        .{ .until = "coins", .frames = 100, .look = &.{} },
        .{ .until = "coins", .frames = 10, .look = &.{} },
    };
    const result = try fixture.look(.{ .moments = &moments, .out = "shots/run" });
    defer result.deinit();
    try expectEqualStrings("", result.problem);
    errdefer for (result.rows) |row| printRow(row);
    try expectEqual(@as(?bool, true), result.rows[0].until_met);
    try expectEqual(@as(u64, 12), result.rows[0].frame);
    try expectEqual(@as(u32, 1), countOf(result.rows[0], "coins = 1"));
    // Written every frame and never different: not a change.
    try expectEqual(@as(u32, 0), countOf(result.rows[0], "mood = calm"));
    try expectEqual(@as(u64, 30), result.rows[1].frame);
    try expectEqual(@as(u32, 1), countOf(result.rows[1], "coins = 2"));
    try expectEqual(@as(u32, 1), countOf(result.rows[1], "mood = up = down"));
    try expectEqual(@as(?bool, false), result.rows[2].until_met);
    try expectEqual(@as(usize, 0), result.rows[2].events.len);
}

test "play_look's row says what happened once each, what was logged, and the fields asked for" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    try ops.setVariable(.{ .name = "score", .number = 0, .declare = true });
    try fixture.script("  if n % 10 == 0 then zigame.emit(\"beat\", {}) zigame.vars.set(\"score\", n) end\n  if n == 25 then error(\"no such clip\") end");
    const moments = [_]api.PlayMoment{.{
        .frames = 45,
        .look = &.{ "game", "editor" },
        .perf = true,
        .read = &.{ "vars.score", "Player.Transform.position", "Player.Transform", "Nobody.Transform", "Player.Camera", "Player.Transform.speed", "vars.lives" },
    }};
    fixture.draws.says = "no such texture";
    const result = try fixture.look(.{ .moments = &moments, .out = "shots/run" });
    defer result.deinit();
    try expectEqualStrings("", result.problem);
    const row = result.rows[0];
    errdefer printRow(row);
    try expectEqual(@as(u32, 2), countOf(row, "beat"));
    // The newest value, one row however often it changed.
    try expectEqual(@as(u32, 2), countOf(row, "score = 20"));
    try expectEqual(@as(u32, 1), countOf(row, "script_error Clock"));
    // The same line twice is one line, twice.
    try expectEqual(@as(usize, 1), row.logs.len);
    try expectEqualStrings("no such texture", row.logs[0].text);
    try expectEqual(@as(u32, 2), row.logs[0].count);
    try expect(std.mem.startsWith(u8, row.reads[1].value, "["));
    try expect(std.mem.startsWith(u8, row.reads[2].value, "{"));
    try expectEqualStrings("no such entity", row.reads[3].value);
    try expectEqualStrings("it has no Camera", row.reads[4].value);
    try expectEqualStrings("Transform has no field speed", row.reads[5].value);
    try expectEqualStrings("no such variable", row.reads[6].value);
    try expect(row.perf.?.entities > 0);
    // The worst frame of the moment is no better than their mean.
    try expect(row.perf.?.ms_per_frame > 0);
    try expect(row.perf.?.worst_frame_ms >= row.perf.?.ms_per_frame - 0.001);
    // This renderer counts nothing, and a count nobody made is not a 0.
    try expectEqual(@as(?u32, null), row.perf.?.draw_calls);
}

test "play_look writes a picture for each camera of a moment, or all of them on one sheet" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const moments = [_]api.PlayMoment{
        .{ .frames = 5, .look = &.{ "game", "editor" }, .name = "start" },
        .{ .frames = 5, .look = &.{} },
        .{ .frames = 5 },
    };
    {
        const result = try fixture.look(.{ .moments = &moments, .out = "shots/run" });
        defer result.deinit();
        try expectEqualStrings("shots/run-1.png", result.rows[0].pictures[0].path);
        try expectEqualStrings("shots/run-1-editor.png", result.rows[0].pictures[1].path);
        try expectEqual(@as(usize, 0), result.rows[1].pictures.len);
        try expectEqualStrings("shots/run-3.png", result.rows[2].pictures[0].path);
        try expectEqual(@as(u32, 1), fixture.draws.editor_drawn);
        var image = try fixture.picture("shots/run-3.png");
        defer image.deinit(allocator);
        try expectEqual(@as(u32, 32), image.width);
        try expectEqual(@as(u8, 3 * 16), image.rgba[0]);
    }
    {
        const result = try fixture.look(.{ .moments = &moments, .sheet = true, .out = "shots/all" });
        defer result.deinit();
        try expectEqualStrings("shots/all-sheet.png", result.sheet);
        try expectEqual(@as(u32, 2), result.sheet_columns);
        try expectEqualStrings("", result.rows[0].pictures[0].path);
        var image = try fixture.picture("shots/all-sheet.png");
        defer image.deinit(allocator);
        // Two columns of 32 with a gutter of 4 round and between them.
        try expectEqual(@as(u32, 2 * 32 + 3 * 4), image.width);
    }
}

test "a failure in the middle answers what was done, which moment failed and why, and ends as asked" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const at_rest = harness_ops.stateDigest(fixture.session);
    {
        const moments = [_]api.PlayMoment{
            .{ .frames = 10 },
            .{ .input = &.{.{ .kind = .action, .name = "no_such_action" }}, .frames = 10 },
            .{ .frames = 10 },
        };
        const result = try fixture.look(.{ .moments = &moments, .out = "shots/run" });
        defer result.deinit();
        try expectEqual(@as(?usize, 1), result.failed);
        try expect(std.mem.indexOf(u8, result.problem, "no_such_action") != null);
        // The moment that failed is there, unplayed; the one after it is not.
        try expectEqual(@as(usize, 2), result.rows.len);
        try expectEqual(@as(usize, 3), result.asked);
        try expectEqual(@as(u32, 10), result.rows[0].stepped);
        try expectEqual(@as(u32, 0), result.rows[1].stepped);
        try expectEqual(@as(usize, 1), result.rows[0].pictures.len);
        try expectEqual(api.PlayState.stopped, result.play_state);
        try expectEqual(at_rest, harness_ops.stateDigest(fixture.session));
    }
    {
        // A picture that cannot be drawn.
        fixture.draws.* = .{ .refuse = 2 };
        const moments = [_]api.PlayMoment{ .{ .frames = 3 }, .{ .frames = 3 }, .{ .frames = 3 } };
        const result = try fixture.look(.{ .moments = &moments, .sheet = true, .end = .paused, .out = "shots/half" });
        defer result.deinit();
        try expectEqual(@as(?usize, 1), result.failed);
        try expectEqual(@as(u32, 3), result.rows[1].stepped);
        try expectEqual(api.PlayState.paused, result.play_state);
        // What was drawn is on the sheet all the same.
        try expectEqualStrings("shots/half-sheet.png", result.sheet);
    }
    {
        // Pause on error: the drive stops on the frame that failed.
        fixture.draws.* = .{};
        try fixture.session.ops().setPlayState(.stopped);
        try fixture.script("  if n == 8 then error(\"boom\") end");
        try fixture.session.ops().setTimeControls(.{ .pause_on_error = true });
        const moments = [_]api.PlayMoment{ .{ .frames = 60 }, .{ .frames = 60 } };
        const result = try fixture.look(.{ .moments = &moments, .out = "shots/run" });
        defer result.deinit();
        try expectEqual(@as(?usize, 0), result.failed);
        try expect(result.rows[0].stepped < 12);
        // The picture of the frame it stopped on.
        try expectEqual(@as(usize, 1), result.rows[0].pictures.len);
    }
}

test "play_look refuses what cannot run before it touches the game" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    try ops.setPlayState(.playing);
    try ops.step(9);
    const before = harness_ops.stateDigest(fixture.session);
    const seventeen: [17]api.PlayMoment = @splat(.{});
    const many: [25]api.PlayMoment = @splat(.{ .look = &.{} });
    const cases = [_]struct { moments: []const api.PlayMoment, says: []const u8, out: []const u8 = "shots/x" }{
        .{ .moments = &.{}, .says = "at least one" },
        .{ .moments = &many, .says = "at most 24" },
        .{ .moments = &seventeen, .says = "at most 16" },
        .{ .moments = &.{.{ .look = &.{"Tower"} }}, .says = "no camera called \"Tower\"" },
        .{ .moments = &.{.{ .read = &.{"Player.Nonsense.x"} }}, .says = "Player.Nonsense.x" },
        .{ .moments = &.{ .{ .frames = 30_000 }, .{ .frames = 6_001 } }, .says = "at most 36000" },
        .{ .moments = &.{.{}}, .says = "escapes", .out = "../x" },
    };
    for (cases) |case| {
        const result = try fixture.look(.{ .moments = case.moments, .out = case.out });
        defer result.deinit();
        try expect(std.mem.indexOf(u8, result.problem, case.says) != null);
        try expectEqual(@as(usize, 0), result.rows.len);
        try expect(result.failed == null);
        try expectEqual(before, harness_ops.stateDigest(fixture.session));
    }
    // The pictures of a sheet are all in memory until it is put together. 256 MB each, these are.
    const huge: api.PlayLookRequest = .{ .moments = seventeen[0..3], .width = 8192, .height = 8192, .sheet = true, .out = "../x" };
    const too_much = try ops.playLook(allocator, huge);
    defer too_much.deinit();
    try expect(std.mem.indexOf(u8, too_much.problem, "768 MB") != null);
    try expect(std.mem.indexOf(u8, too_much.problem, "ask for 6688x6688 or smaller, for fewer pictures, or for no sheet") != null);
    try expect(3 * 6688 * 6688 * 4 <= api.max_look_sheet_bytes);
    // As files they are written one by one, so there it is the next thing that is wrong.
    var as_files = huge;
    as_files.sheet = false;
    const files = try ops.playLook(allocator, as_files);
    defer files.deinit();
    try expect(std.mem.indexOf(u8, files.problem, "escapes") != null);
    // Every picture a call may take, on a screen of today.
    try expect(api.max_look_pictures * 3840 * 2160 * 4 <= api.max_look_sheet_bytes);
    try expectEqual(@as(u32, 0), fixture.draws.drawn);

    // With no renderer it plays, as long as no picture is asked for.
    fixture.session.renderer = null;
    const blind = try fixture.look(.{ .moments = &.{.{ .frames = 4, .look = &.{} }}, .out = "shots/x" });
    defer blind.deinit();
    try expectEqual(@as(u32, 4), blind.rows[0].stepped);
    const refused = try fixture.look(.{ .moments = &.{.{ .frames = 4 }}, .out = "shots/x" });
    defer refused.deinit();
    try expect(std.mem.indexOf(u8, refused.problem, "no renderer") != null);
}
