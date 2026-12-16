//! The command-line doors on a real Session: `zigame tool <dir> ls`, a tool
//! run from the terminal (the person's own call: no approval, the scene saved),
//! its arguments refused in words with the usage exit code, and `zigame
//! packages` adding, listing and removing a carried package.
const std = @import("std");
const package_commands = @import("package_commands.zig");
const ops_mod = @import("../ops/ops.zig");
const project_tool_ops_tests = @import("../ops/project_tool_ops_tests.zig");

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

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "game", .{ .git = false });
        project.deinit();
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

    /// Run a tool command and answer the exit code; `printed` is the terminal.
    fn tool(self: *Fixture, name: []const u8, arguments: ?[]const u8) !u8 {
        self.output.clearRetainingCapacity();
        return package_commands.tool(self.arena.allocator(), self.session.ops(), .{
            .dir = ".",
            .name = name,
            .arguments = arguments,
            .scene_path = self.session.project.defaultScenePath(),
        }, &self.output.writer);
    }

    fn packages(self: *Fixture, command: package_commands.PackagesCommand) !u8 {
        self.output.clearRetainingCapacity();
        return package_commands.packages(self.arena.allocator(), self.session.ops(), command, &self.output.writer);
    }

    fn printed(self: *Fixture) []const u8 {
        return self.output.written();
    }
};

test "zigame tool ls lists the project's tools and names a file that failed" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try expectEqual(package_commands.exit_ok, try fixture.tool("ls", null));
    try expect(std.mem.indexOf(u8, fixture.printed(), "no project tools") != null);

    try fixture.session.project.writeFile("tools/waves.lua", project_tool_ops_tests.waves_tool);
    try fixture.session.project.writeFile("tools/broken.lua", "register_tool { name = \"spawn\", description = \"Shadows.\", handler = function() end }\n");
    try expectEqual(package_commands.exit_failure, try fixture.tool("ls", null));
    try expect(std.mem.indexOf(u8, fixture.printed(), "spawn_wave") != null);
    try expect(std.mem.indexOf(u8, fixture.printed(), "tools/broken.lua: error: register_tool \"spawn\": the name of a built-in tool") != null);
}

test "a tool run from the command line answers its JSON and saves what it changed" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.session.project.writeFile("tools/waves.lua", project_tool_ops_tests.waves_tool);

    try expectEqual(package_commands.exit_ok, try fixture.tool("spawn_wave", "{\"count\":2,\"kind\":\"bat\"}"));
    try expect(std.mem.startsWith(u8, fixture.printed(), "{\"kind\":\"bat\",\"spawned\":2}\n"));
    try expect(std.mem.indexOf(u8, fixture.printed(), "saved scenes/main.json") != null);
    const scene = try fixture.session.project.readFile(allocator, "scenes/main.json", 1 << 20);
    defer allocator.free(scene);
    try expect(std.mem.indexOf(u8, scene, "\"bat_2\"") != null);

    // Its arguments are checked first: the usage exit code, and the words.
    try expectEqual(package_commands.exit_usage, try fixture.tool("spawn_wave", "{\"count\":99}"));
    try expectEqualStrings("zigame: bad arguments: argument \"count\" must be at most 20\n", fixture.printed());
    // Its own error is the handler's, with the file and the line.
    try expectEqual(package_commands.exit_failure, try fixture.tool("explode", null));
    try expectEqualStrings("zigame: tools/waves.lua:29: the arena is not set up\n", fixture.printed());
    try expectEqual(package_commands.exit_failure, try fixture.tool("nope", null));
    try expect(std.mem.indexOf(u8, fixture.printed(), "no project tool called \"nope\"") != null);
}

test "zigame packages adds a carried package, lists it, refuses a second add, and removes it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try expectEqual(package_commands.exit_ok, try fixture.packages(.{ .action = .add, .target = "zigame:coins" }));
    try expect(std.mem.startsWith(u8, fixture.printed(), "added coins 1.0.0 at "));
    try expect(std.mem.indexOf(u8, fixture.printed(), "behaviour packages/coins/scripts/coin.lua") != null);

    try expectEqual(package_commands.exit_ok, try fixture.packages(.{ .action = .ls }));
    try expect(std.mem.indexOf(u8, fixture.printed(), "ok         coins 1.0.0") != null);

    try expectEqual(package_commands.exit_failure, try fixture.packages(.{ .action = .add, .target = "zigame:coins" }));
    try expect(std.mem.startsWith(u8, fixture.printed(), "zigame: PackageExists"));

    // A hand edit: `ls` says so and exits 1, like `check`.
    try fixture.session.project.writeFile("packages/coins/scripts/score.lua", "-- mine now\n");
    try expectEqual(package_commands.exit_failure, try fixture.packages(.{ .action = .ls }));
    try expect(std.mem.indexOf(u8, fixture.printed(), "modified") != null);

    try expectEqual(package_commands.exit_ok, try fixture.packages(.{ .action = .rm, .target = "coins" }));
    try expect(std.mem.indexOf(u8, fixture.printed(), "its files had been edited by hand") != null);
    try expect(!fixture.session.project.exists("packages/coins"));
}
