//! `zigame lua <dir> "<chunk>"` on a real Session (the `run_lua` op's
//! command-line door, D24 as amended): the answer and what the chunk touched
//! are printed, a change is ONE `edit: Lua: …` checkpoint whose body names the
//! chunk, a failed chunk is not committed and exits 1, `--json` is the MCP
//! tool's answer, and a project without git gets its scene saved.
const std = @import("std");
const test_project = @import("../project/test_project.zig");
const lua_command = @import("lua_command.zig");
const ops_mod = @import("../ops/ops.zig");
const git_process = @import("../util/git_process.zig");

const Session = ops_mod.Session;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;
const io = std.testing.io;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    arena: std.heap.ArenaAllocator,
    output: std.Io.Writer.Allocating,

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
            var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "game", .{ .git = false });
            project.deinit();
        }
        const session = try Session.open(allocator, io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session, .arena = .init(allocator), .output = .init(allocator) };
    }

    fn deinit(self: *Fixture) void {
        self.output.deinit();
        self.arena.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn lua(self: *Fixture, source: []const u8, json: bool) !u8 {
        self.output.clearRetainingCapacity();
        return lua_command.lua(self.arena.allocator(), self.session.ops(), .{
            .source = source,
            .json = json,
            .scene_path = self.session.project.defaultScenePath(),
        }, &self.output.writer);
    }

    fn printed(self: *Fixture) []const u8 {
        return self.output.written();
    }

    /// `git log -1 --format=<format>` in the project (never the engine's repo).
    fn lastCommit(self: *Fixture, format: []const u8) ![]u8 {
        const result = try git_process.run(allocator, io, self.root, &.{ "git", "log", "-1", format });
        defer allocator.free(result.stderr);
        return result.stdout;
    }

    fn sceneFile(self: *Fixture) ![]u8 {
        return self.session.project.readFile(allocator, self.session.project.defaultScenePath(), 1 << 20);
    }
};

const row_of_coins =
    \\-- a row of three gold coins
    \\for index = 1, 3 do
    \\  local coin = zigame.world.spawn("Coin " .. index)
    \\  coin:add("Transform", { position = { x = index * 2, y = 1, z = 0 } })
    \\  coin:add("MeshRenderer", { mesh = "sphere", material = "gold" })
    \\end
    \\return #zigame.world.entities()
;

test "zigame lua runs a chunk, prints its answer and what it touched, and makes one edit: checkpoint naming it" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();

    try expectEqual(lua_command.exit_ok, try fixture.lua(row_of_coins, false));
    const printed = fixture.printed();
    expect(std.mem.startsWith(u8, printed, "5\n")) catch |err| {
        std.debug.print("{s}\n", .{printed});
        return err;
    };
    try expect(std.mem.indexOf(u8, printed, "touched: #2 Coin 1 (spawned), #3 Coin 2 (spawned), #4 Coin 3 (spawned)") != null);
    try expect(std.mem.indexOf(u8, printed, "changed the scene: checkpoint ") != null);

    const subject = try fixture.lastCommit("--format=%s");
    defer allocator.free(subject);
    try expectEqualStrings("edit: Lua: -- a row of three gold coins\n", subject);
    const body = try fixture.lastCommit("--format=%b");
    defer allocator.free(body);
    try expectEqualStrings("run_lua: -- a row of three gold coins (3 changes)", std.mem.trim(u8, body, "\n"));
    // The checkpoint holds the change: the scene file has the coins.
    const scene = try fixture.sceneFile();
    defer allocator.free(scene);
    try expect(std.mem.indexOf(u8, scene, "\"Coin 3\"") != null);
    try expect(std.mem.indexOf(u8, scene, "\"gold\"") != null);
}

test "a chunk that fails prints the error, exits 1 and is not committed" {
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    const head = try fixture.lastCommit("--format=%H");
    defer allocator.free(head);

    try expectEqual(lua_command.exit_failure, try fixture.lua("zigame.world.spawn(\"Half\")\nerror(\"no arena here\")", false));
    try expect(std.mem.indexOf(u8, fixture.printed(), "error: run_lua:2: no arena here") != null);
    try expect(std.mem.indexOf(u8, fixture.printed(), "not saved: the chunk failed") != null);
    const after = try fixture.lastCommit("--format=%H");
    defer allocator.free(after);
    try expectEqualStrings(head, after);

    try expectEqual(lua_command.exit_failure, try fixture.lua("while true do end", false));
    try expect(std.mem.indexOf(u8, fixture.printed(), "exceeded 5000000 instructions") != null);
}

test "zigame lua --json prints the tool's answer; without git the scene is saved" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();

    try expectEqual(lua_command.exit_ok, try fixture.lua("local sun = zigame.world.find(\"Sun\") sun:set(\"Light\", { intensity = 5 }) return sun", true));
    const answer = try std.json.parseFromSlice(std.json.Value, allocator, fixture.printed(), .{});
    defer answer.deinit();
    try expectEqual(@as(i64, 1), answer.value.object.get("value").?.integer);
    const touched = answer.value.object.get("touched").?.array.items;
    try expectEqual(@as(usize, 1), touched.len);
    try expectEqualStrings("Sun", touched[0].object.get("name").?.string);
    try expectEqualStrings("Light", touched[0].object.get("set").?.array.items[0].string);

    try expectEqual(lua_command.exit_ok, try fixture.lua("zigame.world.find(\"Sun\"):set(\"Light\", { intensity = 6 })", false));
    try expect(std.mem.indexOf(u8, fixture.printed(), "not checkpointed: no git") != null);
    const scene = try fixture.sceneFile();
    defer allocator.free(scene);
    try expect(std.mem.indexOf(u8, scene, "\"intensity\": 6") != null);
}
