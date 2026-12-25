//! **A reminder to checkpoint each pass**:
//! the standing instructions and the real-game recipe say every
//! pass ends in a `checkpoint`, and run 2 of the dogfood game
//! (docs/GAME_QUALITY.md) still went 46 minutes and 275 tool calls
//! without one — a crash would have lost the game, and Undo could only take
//! all of it back. Instructions read at the start of a turn fade; a tool reply
//! is read every step. So every `CheckpointReminder.every` edits since the
//! last checkpoint, the reply to the edit carries one more text block saying
//! so. Play-testing (input, steps, play/stop, tests) is not an edit and never
//! counts; a refused call changed nothing and never counts; a `checkpoint`
//! starts the count again.
const std = @import("std");
const tools = @import("tools.zig");
const ops_mod = @import("../ops/ops.zig");
const api = @import("../ops/api.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *ops_mod.Session,
    arena_state: std.heap.ArenaAllocator,
    reminder: tools.CheckpointReminder = .{},
    /// The template's ground, which the edits rename.
    ground: api.Entity = 0,

    fn init(git: bool) !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        self.* = .{ .tmp = std.testing.tmpDir(.{}), .root = undefined, .session = undefined, .arena_state = .init(allocator) };
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(std.testing.io, &buffer);
        self.root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(self.root);
        var project = try ops_mod.Project.createWithOptions(allocator, self.root, "platformer", "Passes", .{ .git = git });
        project.deinit();
        self.session = try ops_mod.Session.open(allocator, std.testing.io, self.root);
        errdefer self.session.deinit();
        try self.session.loadDefaultScene();
        self.ground = self.session.findEntityByName("Ground") orelse return error.NoGround;
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    fn context(self: *Fixture) tools.Context {
        return .{
            .arena = self.arena_state.allocator(),
            .io = std.testing.io,
            .ops = self.session.ops(),
            .project_dir = self.root,
            .reminder = &self.reminder,
        };
    }

    /// One agent call; answers the reply's text blocks joined by newlines.
    fn call(self: *Fixture, name: []const u8, arguments_json: []const u8) ![]const u8 {
        const arena = self.arena_state.allocator();
        const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{});
        var document: std.Io.Writer.Allocating = .init(arena);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        var problem: []const u8 = "";
        try tools.call(self.context(), name, arguments.object, &out, &problem);
        const reply = try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{});
        var text: std.Io.Writer.Allocating = .init(arena);
        for (reply.object.get("content").?.array.items) |block| {
            if (block.object.get("text")) |said| try text.writer.print("{s}\n", .{said.string});
        }
        return text.written();
    }

    fn rename(self: *Fixture, index: usize) ![]const u8 {
        var line: [128]u8 = undefined;
        return self.call("rename", try std.fmt.bufPrint(&line, "{{\"entity\":{d},\"name\":\"Ground {d}\"}}", .{ self.ground, index }));
    }
};

fn reminds(text: []const u8) bool {
    return std.mem.indexOf(u8, text, tools.CheckpointReminder.marker) != null;
}

test "every 25th edit since the last checkpoint reminds the agent to checkpoint the pass, and no reply before it does" {
    const fixture = try Fixture.init(false);
    defer fixture.deinit();
    for (0..tools.CheckpointReminder.every - 1) |index| {
        try expect(!reminds(try fixture.rename(index)));
    }
    const due = try fixture.rename(99);
    try expect(reminds(due));
    try expect(std.mem.indexOf(u8, due, "25 edits") != null);
    try expect(std.mem.indexOf(u8, due, "`checkpoint`") != null);
    // The reply still answers the call itself, first.
    try expect(std.mem.startsWith(u8, due, "Entity ") and std.mem.indexOf(u8, due, "renamed to \"Ground 99\"") != null);
    // …and then not again until the next 25.
    try expect(!reminds(try fixture.rename(100)));
}

test "play-testing and refused calls never count as edits" {
    const fixture = try Fixture.init(false);
    defer fixture.deinit();
    for (0..tools.CheckpointReminder.every * 2) |_| {
        try expect(!reminds(try fixture.call("inject_input", "{\"name\":\"jump\",\"frames\":2}")));
        try expect(!reminds(try fixture.call("step", "{\"frames\":1}")));
        // A refused edit (no such entity) changed nothing.
        try expect(!reminds(try fixture.call("rename", "{\"entity\":987654,\"name\":\"Nobody\"}")));
    }
    try expectEqual(@as(u32, 0), fixture.reminder.since.load(.monotonic));
}

test "bones turned by hand are an edit, and asking how a character stands is none" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, u32 }{
        .{ "{\"entity\":3}", 0 },
        .{ "{\"entity\":3,\"detail\":true}", 0 },
        .{ "{\"entity\":3,\"bones\":{\"Head\":[0,30,0]}}", 1 },
        .{ "{\"entity\":3,\"release_all\":true}", 1 },
        .{ "{\"entity\":3,\"limb\":\"Left\",\"to\":\"fk\"}", 1 },
        // It makes a checkpoint of its own.
        .{ "{\"entity\":3,\"bones\":{\"Head\":[0,30,0]},\"save_as\":\"Look left\"}", 0 },
        .{ "{\"entity\":3,\"save_as\":\"Look left\",\"checkpoint\":false}", 1 },
    }) |case| {
        errdefer std.debug.print("\n{s}\n", .{case[0]});
        var reminder: tools.CheckpointReminder = .{};
        const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), case[0], .{});
        _ = reminder.note("pose_bones", arguments.object, "Model (entity 3)");
        try expectEqual(case[1], reminder.since.load(.monotonic));
    }
}

test "a checkpoint starts the count again" {
    const fixture = try Fixture.init(true);
    defer fixture.deinit();
    for (0..tools.CheckpointReminder.every - 1) |index| _ = try fixture.rename(index);
    const saved = try fixture.call("checkpoint", "{\"summary\":\"Greyboxed the meadow\"}");
    try expect(!reminds(saved));
    try expectEqual(@as(u32, 0), fixture.reminder.since.load(.monotonic));
    for (0..tools.CheckpointReminder.every - 1) |index| try expect(!reminds(try fixture.rename(200 + index)));
    try expect(reminds(try fixture.rename(300)));
}

test "a call with no reminder in its context is answered exactly as before" {
    const fixture = try Fixture.init(false);
    defer fixture.deinit();
    var context = fixture.context();
    context.reminder = null;
    const arena = fixture.arena_state.allocator();
    for (0..tools.CheckpointReminder.every) |index| {
        var line: [128]u8 = undefined;
        const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, try std.fmt.bufPrint(&line, "{{\"entity\":{d},\"name\":\"Ground {d}\"}}", .{ fixture.ground, index }), .{});
        var document: std.Io.Writer.Allocating = .init(arena);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        var problem: []const u8 = "";
        try tools.call(context, "rename", arguments.object, &out, &problem);
        try expect(!reminds(document.written()));
    }
}

test "a Lua chunk that changes the stopped scene counts; one that changes only the running game or nothing does not" {
    // Run 3 of the dogfood game made most of its edits with run_lua, which
    // over MCP makes no checkpoint of its own, and the reminder never fired.
    const fixture = try Fixture.init(false);
    defer fixture.deinit();
    var line: [160]u8 = undefined;
    for (0..tools.CheckpointReminder.every - 1) |index| {
        const code = try std.fmt.bufPrint(&line, "{{\"code\":\"zigame.world.find('Ground'):set('Transform', {{ position = {{ 0, {d}, 0 }} }})\"}}", .{index});
        try expect(!reminds(try fixture.call("run_lua", code)));
    }
    // Reading only touches nothing.
    try expect(!reminds(try fixture.call("run_lua", "{\"code\":\"return 1 + 1\"}")));
    try expectEqual(@as(u32, tools.CheckpointReminder.every - 1), fixture.reminder.since.load(.monotonic));
    try expect(reminds(try fixture.call("run_lua", "{\"code\":\"zigame.world.find('Ground'):set('Transform', { position = { 0, 9, 0 } })\"}")));
}

test "every tool the reminder counts is a real tool that changes the project" {
    for (tools.CheckpointReminder.edits) |name| {
        var found = false;
        for (api.tools) |tool| {
            if (std.mem.eql(u8, tool.name, name)) {
                found = true;
                if (!tool.mutates) std.debug.print("{s} does not mutate\n", .{name});
                try expect(tool.mutates);
            }
        }
        if (!found) std.debug.print("no tool called {s}\n", .{name});
        try expect(found);
    }
}
