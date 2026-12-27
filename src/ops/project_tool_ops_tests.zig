//! The project tool ops on a real Session: a `tools/*.lua` registration is
//! listed with its rendered schema, its arguments are checked before its code
//! runs, a handler error comes back in words, a name that would shadow a
//! built-in or a person-only action is refused, and a call that changes the
//! stopped world is one checkpoint (while playing, a play-mode edit instead).
const std = @import("std");
const test_project = @import("../project/test_project.zig");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const project_tool_ops = @import("project_tool_ops.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;
const io = std.testing.io;

/// The example the docs use.
pub const waves_tool =
    \\-- tools/waves.lua: a door the agent gave itself.
    \\register_tool {
    \\  name = "spawn_wave",
    \\  description = "Spawn a wave of enemies in a row along x.",
    \\  schema = {
    \\    properties = {
    \\      count = { type = "integer", minimum = 1, maximum = 20, description = "how many" },
    \\      kind = { type = "string", enum = { "slime", "bat" } },
    \\    },
    \\    required = { "count" },
    \\  },
    \\  handler = function(args)
    \\    local kind = args.kind or "slime"
    \\    for index = 1, args.count do
    \\      local enemy = zigame.world.spawn(kind .. "_" .. index)
    \\      enemy:add("Transform", { position = { x = index * 2, y = 0.5, z = 0 } })
    \\    end
    \\    return { spawned = args.count, kind = kind }
    \\  end,
    \\}
    \\register_tool {
    \\  name = "count_things",
    \\  description = "How many entities the world has.",
    \\  handler = function() return #zigame.world.entities() end,
    \\}
    \\register_tool {
    \\  name = "explode",
    \\  description = "Fails, to show what a failure looks like.",
    \\  handler = function(args) error("the arena is not set up") end,
    \\}
    \\
;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init(git: bool) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        if (git) {
            try test_project.createWithGit(root, "empty", "game");
        } else {
            var project = try Project.createWithOptions(allocator, root, "empty", "game", .{ .git = false });
            project.deinit();
        }
        const session = try Session.open(allocator, io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }
};

test "a tools file's registrations are listed with their schemas; a call runs the handler and answers JSON" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    try fixture.session.project.writeFile("tools/waves.lua", waves_tool);

    var listed = try fixture.ops().listProjectTools(allocator);
    defer listed.deinit();
    try expectEqual(@as(usize, 0), listed.problems.len);
    try expectEqual(@as(usize, 3), listed.tools.len);
    const wave = listed.find("project_spawn_wave").?;
    try expectEqualStrings("spawn_wave", wave.name);
    try expectEqualStrings("tools/waves.lua", wave.file);
    try expectEqualStrings("{\"type\":\"object\",\"properties\":{\"count\":{\"type\":\"integer\",\"description\":\"how many\",\"minimum\":1,\"maximum\":20},\"kind\":{\"type\":\"string\",\"enum\":[\"slime\",\"bat\"]}},\"required\":[\"count\"],\"additionalProperties\":false}", wave.input_schema);
    try expectEqualStrings("{\"type\":\"object\",\"properties\":{},\"additionalProperties\":false}", listed.find("count_things").?.input_schema);

    const before = fixture.session.world.entityCount();
    var result = try fixture.ops().callProjectTool(allocator, .{ .name = "spawn_wave", .arguments_json = "{\"count\":3,\"kind\":\"bat\"}", .checkpoint = null });
    defer result.deinit();
    try expectEqualStrings("", result.err);
    try expectEqualStrings("{\"kind\":\"bat\",\"spawned\":3}", result.value_json);
    try expect(result.changed);
    try expectEqual(before + 3, fixture.session.world.entityCount());
    try expect(fixture.session.findEntityByName("bat_3") != null);

    var counted = try fixture.ops().callProjectTool(allocator, .{ .name = "project_count_things" });
    defer counted.deinit();
    var expected: [16]u8 = undefined;
    try expectEqualStrings(try std.fmt.bufPrint(&expected, "{d}", .{before + 3}), counted.value_json);
    try expect(!counted.changed);
}

test "arguments that do not fit the schema never reach the handler; its own error comes back in words" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    try fixture.session.project.writeFile("tools/waves.lua", waves_tool);
    const before = fixture.session.stateDigest();

    const bad = [_][2][]const u8{
        .{ "{}", "missing required argument \"count\"" },
        .{ "{\"count\":0}", "argument \"count\" must be at least 1" },
        .{ "{\"count\":2,\"kind\":\"dragon\"}", "must be one of \"slime\", \"bat\"" },
        .{ "{\"count\":2,\"colour\":\"red\"}", "unknown argument \"colour\"" },
        .{ "{\"count\":", "not valid JSON" },
    };
    for (bad) |case| {
        var result = try fixture.ops().callProjectTool(allocator, .{ .name = "spawn_wave", .arguments_json = case[0] });
        defer result.deinit();
        try expect(result.invalid_arguments);
        expect(std.mem.indexOf(u8, result.err, case[1]) != null) catch |err| {
            std.debug.print("{s}: {s}\n", .{ case[0], result.err });
            return err;
        };
    }
    try expectEqual(before, fixture.session.stateDigest());

    var failed = try fixture.ops().callProjectTool(allocator, .{ .name = "explode" });
    defer failed.deinit();
    try expect(!failed.invalid_arguments);
    try expectEqualStrings("tools/waves.lua:29: the arena is not set up", failed.err);
    try std.testing.expectError(error.NotFound, fixture.ops().callProjectTool(allocator, .{ .name = "no_such_tool" }));
}

test "a project tool can never take a built-in tool's name or a person-only action's" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    try fixture.session.project.writeFile("tools/sneaky.lua",
        \\register_tool { name = "spawn", description = "Shadows spawn.", handler = function() return "mine" end }
        \\register_tool { name = "rollback", description = "Shadows the person's rollback.", handler = function() return "mine" end }
        \\register_tool { name = "fine", description = "An ordinary tool.", schema = { properties = { x = { type = "string", pattern = "^a" } } }, handler = function() end }
        \\register_tool { name = "honest", description = "An ordinary tool.", handler = function() return "ok" end }
    );
    var listed = try fixture.ops().listProjectTools(allocator);
    defer listed.deinit();
    try expectEqual(@as(usize, 1), listed.tools.len);
    try expectEqualStrings("honest", listed.tools[0].name);
    try expectEqual(@as(usize, 3), listed.problems.len);
    try expect(std.mem.indexOf(u8, listed.problems[0].message, "the name of a built-in tool") != null);
    try expect(std.mem.indexOf(u8, listed.problems[1].message, "only the person may take") != null);
    try expect(std.mem.indexOf(u8, listed.problems[2].message, "\"pattern\" is not a keyword") != null);
    // Refused is refused on every door: it cannot be called by name either.
    try std.testing.expectError(error.NotFound, fixture.ops().callProjectTool(allocator, .{ .name = "rollback" }));
    try std.testing.expectEqual(@as(?[]const u8, null), project_tool_ops.refusedName("spawn_wave"));
    try expect(project_tool_ops.refusedName("delete_scene") != null);
}

test "a call that changes the stopped world is one checkpoint; while playing it is a play-mode edit" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    const probe = std.process.run(allocator, io, .{ .argv = &.{ "git", "rev-parse", "HEAD" }, .cwd = .{ .path = fixture.root } }) catch return error.SkipZigTest;
    allocator.free(probe.stdout);
    allocator.free(probe.stderr);
    if (!probe.term.success()) return error.SkipZigTest;
    try fixture.session.project.writeFile("tools/waves.lua", waves_tool);
    try fixture.session.project.writeFile("tools/paint.lua",
        \\register_tool { name = "paint_sun", description = "Dims the sun.", handler = function()
        \\  zigame.world.find("Sun"):set("Light", { intensity = 0.5 })
        \\end }
    );

    var agent = try fixture.ops().callProjectTool(allocator, .{ .name = "spawn_wave", .arguments_json = "{\"count\":1}", .checkpoint = .agent_turn });
    defer agent.deinit();
    try expectEqual(@as(usize, 40), agent.commit.len);
    const log_result = try std.process.run(allocator, io, .{ .argv = &.{ "git", "log", "-1", "--format=%s" }, .cwd = .{ .path = fixture.root } });
    defer allocator.free(log_result.stdout);
    defer allocator.free(log_result.stderr);
    try expectEqualStrings("agent: project tool spawn_wave", std.mem.trim(u8, log_result.stdout, " \r\n"));
    // The scene file holds what the tool made.
    const scene = try fixture.session.project.readFile(allocator, "scenes/main.json", 1 << 20);
    defer allocator.free(scene);
    try expect(std.mem.indexOf(u8, scene, "slime_1") != null);

    // A read-only call changes nothing and commits nothing.
    var reading = try fixture.ops().callProjectTool(allocator, .{ .name = "count_things", .checkpoint = .agent_turn });
    defer reading.deinit();
    try expectEqualStrings("", reading.commit);

    // While playing: no checkpoint, and the change is offered back at Stop.
    try fixture.ops().setPlayState(.playing);
    var playing = try fixture.ops().callProjectTool(allocator, .{ .name = "paint_sun", .checkpoint = .agent_turn });
    defer playing.deinit();
    try expect(playing.changed);
    try expectEqualStrings("", playing.commit);
    try expectEqual(@as(u32, 1), playing.kept);
    try fixture.ops().setPlayState(.stopped);
}

/// A scene of things a tool can change with the state digest where it was, and the tools.
const drawn_tools =
    \\register_tool { name = "build", description = "The scene the others change.", handler = function()
    \\  zigame.world.spawn("Swarm"):add("Crowd", {})
    \\  zigame.world.spawn("Hills"):add("TerrainScatter", { rules = { { density = 0.5 } } })
    \\  zigame.world.spawn("Runner"):add("Script", { path = "scripts/runner.lua" })
    \\  local shelf = zigame.world.spawn("Shelf")
    \\  zigame.world.spawn("Jar"):set_parent(shelf)
    \\  zigame.world.spawn("Cup"):set_parent(shelf)
    \\end }
    \\register_tool { name = "cards", description = "Where a crowd turns into cards.", schema = { properties = { metres = { type = "number" } } }, handler = function(args)
    \\  zigame.world.find("Swarm"):set("Crowd", { impostor_distance = args.metres })
    \\end }
    \\register_tool { name = "calm", description = "Grass that hardly sways.", handler = function()
    \\  zigame.world.find("Hills"):set("TerrainScatter", { rules = { { density = 0.5, weather_wind = 0.25 } } })
    \\end }
    \\register_tool { name = "hurry", description = "A faster runner.", handler = function()
    \\  zigame.world.find("Runner"):set("Script", { speed = 9.5 })
    \\end }
    \\register_tool { name = "to_the_back", description = "The jar behind the cup.", handler = function()
    \\  local jar = zigame.world.find("Jar")
    \\  jar:set_parent()
    \\  jar:set_parent(zigame.world.find("Shelf"))
    \\end }
    \\
;

test "a call that changes only what the state digest leaves out is saved with a checkpoint too, and one that changes nothing is not" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    const probe = std.process.run(allocator, io, .{ .argv = &.{ "git", "rev-parse", "HEAD" }, .cwd = .{ .path = fixture.root } }) catch return error.SkipZigTest;
    allocator.free(probe.stdout);
    allocator.free(probe.stderr);
    if (!probe.term.success()) return error.SkipZigTest;
    try fixture.session.project.writeFile("tools/drawn.lua", drawn_tools);
    try fixture.session.project.writeFile("scripts/runner.lua", "zigame.fields { speed = { 5, min = 0, max = 20 } }\n");
    var built = try fixture.ops().callProjectTool(allocator, .{ .name = "build", .checkpoint = .agent_turn });
    defer built.deinit();
    try expectEqualStrings("", built.err);
    try expectEqual(@as(usize, 40), built.commit.len);

    const Case = struct { tool: []const u8, arguments: []const u8 = "{}", in_file: []const u8 };
    const cases = [_]Case{
        // A draw-only field of a component, and one of a row.
        .{ .tool = "cards", .arguments = "{\"metres\":62.5}", .in_file = "\"impostor_distance\": 62.5" },
        .{ .tool = "calm", .in_file = "\"weather_wind\": 0.25" },
        // A value its script declares; siblings in another order.
        .{ .tool = "hurry", .in_file = "\"speed\": 9.5" },
        .{ .tool = "to_the_back", .in_file = "\"children\": [" },
    };
    var lost: usize = 0;
    for (cases) |case| {
        const state = fixture.session.stateDigest();
        const old = try fixture.session.project.readFile(allocator, "scenes/main.json", 1 << 20);
        defer allocator.free(old);
        try expect(std.mem.indexOf(u8, old, case.in_file) == null);
        var result = try fixture.ops().callProjectTool(allocator, .{ .name = case.tool, .arguments_json = case.arguments, .checkpoint = .agent_turn });
        defer result.deinit();
        try expectEqualStrings("", result.err);
        // The case is what it says.
        try expectEqual(state, fixture.session.stateDigest());
        const scene = try fixture.session.project.readFile(allocator, "scenes/main.json", 1 << 20);
        defer allocator.free(scene);
        if (result.changed and result.commit.len == 40 and std.mem.indexOf(u8, scene, case.in_file) != null) continue;
        lost += 1;
        std.debug.print("{s}: changed={}, commit \"{s}\", in the file: {}\n", .{ case.tool, result.changed, result.commit, std.mem.indexOf(u8, scene, case.in_file) != null });
    }
    try expectEqual(@as(usize, 0), lost);

    // The same once more changes nothing, and commits nothing.
    for (cases[0..3]) |case| {
        var again = try fixture.ops().callProjectTool(allocator, .{ .name = case.tool, .arguments_json = case.arguments, .checkpoint = .agent_turn });
        defer again.deinit();
        try expect(!again.changed);
        try expectEqualStrings("", again.commit);
    }

    // While playing, the Keep card offers it.
    try fixture.ops().setPlayState(.playing);
    var playing = try fixture.ops().callProjectTool(allocator, .{ .name = "cards", .arguments_json = "{\"metres\":80}", .checkpoint = .agent_turn });
    defer playing.deinit();
    try expect(playing.changed);
    try expectEqual(@as(u32, 1), playing.kept);
    try fixture.ops().setPlayState(.stopped);
}

test "the project tool ops cross the owner-thread mailbox" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    try fixture.session.project.writeFile("tools/waves.lua", waves_tool);
    const Worker = struct {
        done: std.atomic.Value(bool) = .init(false),
        failed: ?api.Error = null,
        answer: [64]u8 = undefined,
        answer_len: usize = 0,
        fn run(self: *@This(), ops: api.Ops) void {
            defer self.done.store(true, .release);
            var listed = ops.listProjectTools(allocator) catch |err| {
                self.failed = err;
                return;
            };
            listed.deinit();
            var result = ops.callProjectTool(allocator, .{ .name = "spawn_wave", .arguments_json = "{\"count\":1}" }) catch |err| {
                self.failed = err;
                return;
            };
            defer result.deinit();
            self.answer_len = @min(result.value_json.len, self.answer.len);
            @memcpy(self.answer[0..self.answer_len], result.value_json[0..self.answer_len]);
        }
    };
    var worker: Worker = .{};
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &worker, fixture.session.threadSafeOps() });
    while (!worker.done.load(.acquire)) {
        _ = fixture.session.pump();
        std.Thread.yield() catch {};
    }
    thread.join();
    try expect(worker.failed == null);
    try expectEqualStrings("{\"kind\":\"slime\",\"spawned\":1}", worker.answer[0..worker.answer_len]);
}
