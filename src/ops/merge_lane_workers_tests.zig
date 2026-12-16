//! **A merge while the lane's worker runs** (docs/HISTORY.md → "Merging"):
//! a real `zigame worker` from the zigame this build made
//! serves lane `sky`; the agent spawns and checkpoints there through the
//! `lane` argument, then `merge_lane` on the main copy takes that checkpoint
//! as one `merge:` commit and reloads the open scene, while the worker keeps
//! running and answering for its own copy. Undo then takes the merge back.
//!
//! Every worker's home, settings and trust files point into the test's
//! temporary folder (AGENTS.md rule 5), as in `lanes/workers_e2e_tests.zig`.
const std = @import("std");
const lane_paths = @import("lane_paths");

const zigame_exe: ?[]const u8 = if (@hasDecl(lane_paths, "zigame_exe")) lane_paths.zigame_exe else null;
const tools = @import("../mcp/tools.zig");
const ops_mod = @import("ops.zig");
const harness_ops = @import("harness_ops.zig");
const git_mod = @import("../history/git.zig");
const workers_mod = @import("../lanes/workers.zig");

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;
const expectEqualStrings = testing.expectEqualStrings;

const Fixture = struct {
    tmp: testing.TmpDir,
    base: []u8,
    root: []u8,
    environ: std.process.Environ.Map,
    session: *ops_mod.Session,
    workers: *workers_mod.Workers,
    arena_state: std.heap.ArenaAllocator,

    fn init(self: *Fixture) !void {
        if (zigame_exe == null) return error.SkipZigTest;
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(io, &buffer);
        self.base = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(self.base);
        self.root = try std.fs.path.join(allocator, &.{ self.base, "proj" });
        errdefer allocator.free(self.root);
        var project = try ops_mod.Project.createWithOptions(allocator, self.root, "empty", "proj", .{ .git = true });
        project.deinit();
        var runner: git_mod.Runner = .{ .io = io, .root = self.root };
        if (!(runner.succeeds(allocator, &.{ "rev-parse", "--verify", "--quiet", "HEAD" }) catch false)) return error.SkipZigTest;

        // Nothing of the worker's reaches this machine's own files.
        self.environ = try testing.environ.createMap(allocator);
        errdefer self.environ.deinit();
        try self.tmp.dir.createDirPath(io, "home");
        const home = try std.fs.path.join(allocator, &.{ self.base, "home" });
        defer allocator.free(home);
        for ([_][]const u8{ "HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME", "APPDATA", "LOCALAPPDATA" }) |name| try self.environ.put(name, home);
        for ([_][2][]const u8{
            .{ "ZIGAME_TRUSTED_PROJECTS", "trusted.json" },
            .{ "ZIGAME_PERMISSIONS", "permissions.json" },
            .{ "ZIGAME_EDITOR_SETTINGS", "settings.json" },
            .{ "ZIGAME_RECENT_PROJECTS", "recent.json" },
        }) |pair| {
            const path = try std.fs.path.join(allocator, &.{ home, pair[1] });
            defer allocator.free(path);
            try self.environ.put(pair[0], path);
        }
        try self.environ.put("ZIGAME_AUDIO", "none");

        self.session = try ops_mod.Session.open(allocator, io, self.root);
        errdefer self.session.deinit();
        try self.session.loadDefaultScene();
        self.workers = try workers_mod.Workers.create(allocator, io, .{ .exe_path = zigame_exe.?, .environ = &self.environ, .quiet = true });
        self.session.lanes.workers = self.workers.laneWorkers();
        self.arena_state = .init(allocator);
    }

    fn deinit(self: *Fixture) void {
        self.workers.destroy();
        self.arena_state.deinit();
        self.session.deinit();
        self.environ.deinit();
        allocator.free(self.root);
        allocator.free(self.base);
        self.tmp.cleanup();
    }

    /// One tool call through the main copy's MCP door, which routes `lane`.
    fn call(self: *Fixture, name: []const u8, arguments_json: []const u8) ![]const u8 {
        const arena = self.arena_state.allocator();
        const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{});
        var document: std.Io.Writer.Allocating = .init(arena);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        var problem: []const u8 = "";
        tools.call(.{
            .arena = arena,
            .io = io,
            .ops = self.session.ops(),
            .project_dir = self.root,
            .lanes = self.workers.router(),
        }, name, arguments.object, &out, &problem) catch |err| {
            std.debug.print("{s}: {s} ({s})\n", .{ name, @errorName(err), problem });
            return err;
        };
        const reply = (try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{})).object;
        var text: std.Io.Writer.Allocating = .init(arena);
        for (reply.get("content").?.array.items) |block| {
            if (block.object.get("text")) |value| {
                try text.writer.writeAll(value.string);
                try text.writer.writeByte('\n');
            }
        }
        return text.written();
    }

    fn git(self: *Fixture, args: []const []const u8) ![]const u8 {
        var runner: git_mod.Runner = .{ .io = io, .root = self.root };
        return runner.output(self.arena_state.allocator(), args);
    }

    fn has(self: *Fixture, name: []const u8) bool {
        var entities = self.session.world.entityIterator();
        while (entities.next()) |id| {
            if (std.mem.eql(u8, self.session.world.getName(id) orelse "", name)) return true;
        }
        return false;
    }
};

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

test "merge_lane takes a lane's checkpoint while its worker runs, and the worker keeps answering for its copy" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    {
        const answer = try fixture.session.ops().laneNew(allocator, .{ .name = "sky" });
        defer answer.deinit();
        try expectEqualStrings("", answer.refused);
    }
    if (!fixture.workers.waitRunning("sky", 120_000)) return error.WorkerDidNotStart;
    const digest_before = harness_ops.stateDigest(fixture.session);
    const tree_before = try fixture.git(&.{ "rev-parse", "HEAD^{tree}" });

    // The agent's work in the lane, through its worker.
    _ = try fixture.call("spawn", "{\"name\":\"Cloud\",\"lane\":\"sky\"}");
    _ = try fixture.call("checkpoint", "{\"summary\":\"a cloud\",\"lane\":\"sky\"}");
    try expect(!fixture.has("Cloud"));

    // The merge is the main copy's, whatever `lane` says, and the worker stays.
    const merged = try fixture.call("merge_lane", "{\"name\":\"sky\",\"lane\":\"sky\"}");
    try expect(std.mem.startsWith(u8, merged, "Merged lane sky: \"merge: sky: a cloud\" ("));
    try expectEqualStrings("merge: sky: a cloud", try fixture.git(&.{ "log", "-1", "--format=%s" }));
    try expect(fixture.has("Cloud"));
    const listed = try fixture.call("lane_ls", "{}");
    try expect(contains(listed, "sky: .claude/worktrees/sky on lane/sky, worker running"));
    try expect(contains(try fixture.call("list_entities", "{\"lane\":\"sky\"}"), "Cloud"));

    // Undo puts the main copy back exactly; the lane keeps its work.
    const undone = try fixture.session.undoLastCheckpoint(fixture.arena_state.allocator());
    try expectEqualStrings("merge: sky: a cloud", undone.subject);
    try expect(!fixture.has("Cloud"));
    try expectEqualStrings(tree_before, try fixture.git(&.{ "rev-parse", "HEAD^{tree}" }));
    try testing.expectEqual(digest_before, harness_ops.stateDigest(fixture.session));
    try expect(contains(try fixture.call("list_entities", "{\"lane\":\"sky\"}"), "Cloud"));
}
