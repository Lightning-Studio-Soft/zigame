//! **The person's door, end to end**:
//! a real `zigame worker`, the agent's calls through the main
//! session's `lane` routing, and the person's edits through the worker's
//! control input (`person_door.zig`). An edit there changes only that copy,
//! is on that lane's trail and told on its agent's next call, checkpoints in
//! the lane's folder, and Undo takes it back there; the main copy never moves.
//!
//! Every worker's home, settings and trust files point into the test's
//! temporary folder (AGENTS.md rule 5).
const std = @import("std");
const lane_paths = @import("lane_paths");
const zigame_exe: ?[]const u8 = if (@hasDecl(lane_paths, "zigame_exe")) lane_paths.zigame_exe else null;
const tools = @import("../mcp/tools.zig");
const ops_mod = @import("../ops/ops.zig");
const git_mod = @import("../history/git.zig");
const workers_mod = @import("workers.zig");
const person_door = @import("person_door.zig");
const Patience = @import("../harness/patience.zig").Patience;

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;

pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    base: []u8,
    root: []u8,
    environ: std.process.Environ.Map,
    session: *ops_mod.Session,
    workers: *workers_mod.Workers,
    arena_state: std.heap.ArenaAllocator,
    seq: u64 = 0,

    pub fn init(self: *Fixture) !void {
        if (zigame_exe == null) return error.SkipZigTest;
        self.* = undefined;
        self.seq = 0;
        self.tmp = std.testing.tmpDir(.{});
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

        self.environ = try std.testing.environ.createMap(allocator);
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
        const verbose = if (std.testing.environ.getAlloc(allocator, "ZIGAME_LANES_VERBOSE")) |flag| blk: {
            allocator.free(flag);
            break :blk true;
        } else |_| false;
        self.workers = try workers_mod.Workers.create(allocator, io, .{ .exe_path = zigame_exe.?, .environ = &self.environ, .quiet = !verbose });
        self.session.lanes.workers = self.workers.laneWorkers();
        self.arena_state = .init(allocator);
    }

    pub fn deinit(self: *Fixture) void {
        self.workers.destroy();
        self.arena_state.deinit();
        self.session.deinit();
        self.environ.deinit();
        allocator.free(self.root);
        allocator.free(self.base);
        self.tmp.cleanup();
    }

    /// The agent's call, through the main session's MCP door (`lane` routes it).
    pub fn call(self: *Fixture, name: []const u8, arguments_json: []const u8) ![]const u8 {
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
            .edit_trail = &self.session.edit_trail,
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

    pub fn makeLane(self: *Fixture, name: []const u8) !void {
        const answer = try self.session.ops().laneNew(allocator, .{ .name = name });
        defer answer.deinit();
        try testing.expectEqualStrings("", answer.refused);
        try waitServing(self.workers, self.arena_state.allocator(), name);
    }

    /// The person: one line through the door, and its answer once the worker
    /// has run it.
    pub fn person(self: *Fixture, lane: []const u8, line: []const u8) !person_door.Reply {
        defer allocator.free(line);
        try expect(self.workers.laneWorkers().person(lane, line));
        const seq = self.seq;
        var patience: Patience = .start(io, "the worker's answer to the person's line");
        while (true) {
            var said: std.ArrayList([]u8) = .empty;
            defer said.deinit(self.arena_state.allocator());
            try self.workers.takeSaid(self.arena_state.allocator(), lane, &said);
            for (said.items) |text| {
                const read = person_door.parseSaid(self.arena_state.allocator(), text) orelse continue;
                if (read == .reply and read.reply.seq == seq) return read.reply;
            }
            _ = patience.due();
            try io.sleep(.fromMilliseconds(50), .awake);
        }
    }

    pub fn next(self: *Fixture) u64 {
        self.seq += 1;
        return self.seq;
    }
};

/// Until `name`'s worker serves, however long it takes to start (the copy's
/// load and the renderer's on a busy machine); an error once it ended instead.
pub fn waitServing(workers: *workers_mod.Workers, arena: std.mem.Allocator, name: []const u8) !void {
    var patience: Patience = .start(io, "the lane's worker to start");
    while (!workers.waitRunning(name, 1000)) {
        const status = try workers.status(arena, name);
        if (status.state != .starting) {
            std.debug.print("lane {s}'s worker did not start: {t} {s}\n", .{ name, status.state, status.ended });
            return error.WorkerDidNotStart;
        }
        _ = patience.due();
    }
}

fn entityOf(answer: []const u8) !u32 {
    const at = std.mem.indexOf(u8, answer, "\"entity\":") orelse return error.NoEntity;
    var end = at + "\"entity\":".len;
    while (end < answer.len and std.ascii.isDigit(answer[end])) end += 1;
    return std.fmt.parseInt(u32, answer[at + "\"entity\":".len .. end], 10);
}

test "person_door: an edit in a lane's view changes only that copy, is on its trail and told on its agent's next call, checkpoints there, and Undo takes it back there" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.makeLane("a");
    const arena = fixture.arena_state.allocator();

    // The lane's agent makes a crate and checkpoints it.
    const spawned = try fixture.call("spawn", "{\"name\":\"Crate\",\"components\":{\"Transform\":{\"position\":[1,0.5,0]}},\"lane\":\"a\"}");
    const crate = try entityOf(spawned);
    _ = try fixture.call("checkpoint", "{\"summary\":\"a crate\",\"lane\":\"a\"}");

    // The person types 3 into its position in the lane's drawer: the op, its
    // trail entry, and the `edit:` checkpoint the editor makes for it.
    const arguments = try std.fmt.allocPrint(arena, "{{\"entity\":{d},\"component\":\"Transform\",\"fields\":{{\"position\":[3,0.5,0]}}}}", .{crate});
    const set = try fixture.person("a", try person_door.callLine(allocator, fixture.next(), "set_component", arguments, false));
    try expect(set.ok);
    const traced = try fixture.person("a", try person_door.trailLine(allocator, fixture.next(), .{
        .key = 11,
        .entity = crate,
        .name = "Crate",
        .component = "Transform",
        .field = "position",
        .old = "(1, 0.5, 0)",
        .new = "(3, 0.5, 0)",
        .caption = "Set Crate's position to (3, 0.5, 0)",
    }));
    try expect(traced.ok);
    const kept = try fixture.person("a", try person_door.checkpointLine(allocator, fixture.next(), "Set Crate's position to (3, 0.5, 0)"));
    try expect(kept.ok);

    // The lane's agent hears it on its next call, once.
    const read = try fixture.call("get_entity", try std.fmt.allocPrint(arena, "{{\"entity\":{d},\"lane\":\"a\"}}", .{crate}));
    try expect(std.mem.indexOf(u8, read, "[3,0.5,0]") != null or std.mem.indexOf(u8, read, "3,") != null);
    try expect(std.mem.indexOf(u8, read, "zigame edit trail:") != null);
    try expect(std.mem.indexOf(u8, read, "(3, 0.5, 0)") != null);
    const again = try fixture.call("get_entity", try std.fmt.allocPrint(arena, "{{\"entity\":{d},\"lane\":\"a\"}}", .{crate}));
    try expect(std.mem.indexOf(u8, again, "zigame edit trail:") == null);

    // The checkpoint is the lane's, under the person's caption.
    const lane_folder = try std.fs.path.join(arena, &.{ fixture.root, ".claude", "worktrees", "a" });
    var lane_git: git_mod.Runner = .{ .io = io, .root = lane_folder };
    const subject = try lane_git.output(arena, &.{ "log", "-1", "--format=%s" });
    try testing.expectEqualStrings("edit: Set Crate's position to (3, 0.5, 0)", std.mem.trim(u8, subject, " \r\n"));

    // Undo in the lane's view: the lane's checkpoint goes, and its agent is told.
    const undone = try fixture.person("a", try person_door.historyLine(allocator, fixture.next(), false));
    try expect(undone.ok);
    try testing.expectEqualStrings("Undid Set Crate's position to (3, 0.5, 0)", undone.text);
    const after = try fixture.call("get_entity", try std.fmt.allocPrint(arena, "{{\"entity\":{d},\"lane\":\"a\"}}", .{crate}));
    try expect(std.mem.indexOf(u8, after, "Undid Set Crate") != null);

    // The world as the editor's copy reads it: the scene file the door writes.
    const scene_path = try std.fs.path.join(arena, &.{ fixture.base, "lane-a-scene.json" });
    const scene = try fixture.person("a", try person_door.sceneLine(allocator, fixture.next(), scene_path));
    try expect(scene.ok);
    try expect(scene.revision != 0);
    const written = try std.Io.Dir.cwd().readFileAlloc(io, scene_path, arena, .limited(1 << 20));
    try expect(std.mem.indexOf(u8, written, "Crate") != null);

    // The main copy never moved: no crate, nothing on its trail.
    const main_list = try fixture.call("list_entities", "{}");
    try expect(std.mem.indexOf(u8, main_list, "Crate") == null);
    try expect(!fixture.session.edit_trail.hasUntold());
}
