//! The `lane` argument at the MCP door (`lane_route.zig`): what is forwarded,
//! what stays on the main copy, what is refused before anything is sent, and
//! `tools/list`'s schemas. The router here is a stand-in that records the
//! calls; `lanes/forward_tests.zig` sends them to a real endpoint.
const std = @import("std");
const tools = @import("tools.zig");
const lane_route = @import("lane_route.zig");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const git_mod = @import("../history/git.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Records what it was sent; answers `script` in turn, then a plain result.
const FakeRouter = struct {
    sent: u32 = 0,
    last_lane: [64]u8 = undefined,
    last_lane_len: usize = 0,
    last_tool: [64]u8 = undefined,
    last_tool_len: usize = 0,
    last_arguments: [256]u8 = undefined,
    last_arguments_len: usize = 0,
    not_running_first: u32 = 0,

    const vtable: lane_route.Router.VTable = .{ .forward = forward };

    fn router(self: *FakeRouter) lane_route.Router {
        return .{ .ctx = self, .vtable = &vtable };
    }
    fn arguments(self: *const FakeRouter) []const u8 {
        return self.last_arguments[0..self.last_arguments_len];
    }
    fn forward(ctx: *anyopaque, arena: std.mem.Allocator, lane: []const u8, tool: []const u8, arguments_json: []const u8) error{OutOfMemory}!lane_route.Forwarded {
        const self: *FakeRouter = @ptrCast(@alignCast(ctx));
        self.sent += 1;
        self.last_lane_len = copy(&self.last_lane, lane);
        self.last_tool_len = copy(&self.last_tool, tool);
        self.last_arguments_len = copy(&self.last_arguments, arguments_json);
        if (self.not_running_first > 0) {
            self.not_running_first -= 1;
            return .{ .not_running = .{ .crashed = true, .ended = "killed by signal 6" } };
        }
        if (std.mem.eql(u8, tool, "get_entity")) return .{ .rpc_error = .{ .code = lane_route.invalid_params, .message = "argument \"id\" is required" } };
        if (std.mem.eql(u8, tool, "step")) return .{ .failed = "the worker ended during the call" };
        return .{ .result = try std.fmt.allocPrint(arena, "{{\"content\":[{{\"type\":\"text\",\"text\":\"{s} done in {s}\"}}]}}", .{ tool, lane }) };
    }
    fn copy(buffer: []u8, words: []const u8) usize {
        const length = @min(buffer.len, words.len);
        @memcpy(buffer[0..length], words[0..length]);
        return length;
    }
};

/// A lane host that runs nothing (the router above stands in for its calls).
const NoWorkers = struct {
    starts: u32 = 0,
    const vtable: api.LaneWorkers.VTable = .{ .start = start, .stop = stop, .status = status };
    fn workers(self: *NoWorkers) api.LaneWorkers {
        return .{ .ctx = self, .vtable = &vtable };
    }
    fn start(ctx: *anyopaque, _: []const u8, _: []const u8, _: bool) error{ OutOfMemory, SpawnFailed }!void {
        const self: *NoWorkers = @ptrCast(@alignCast(ctx));
        self.starts += 1;
    }
    fn stop(_: *anyopaque, _: []const u8) bool {
        return false;
    }
    fn status(_: *anyopaque, _: std.mem.Allocator, _: []const u8) error{OutOfMemory}!api.LaneWorkerStatus {
        return .{};
    }
};

const ReadOnly = struct {
    fn refuses(_: *anyopaque, name: []const u8) bool {
        return tools.mutates(name);
    }
};

const DeniesSpawn = struct {
    fn denied(_: *anyopaque, name: []const u8) bool {
        return std.mem.eql(u8, name, "spawn");
    }
};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *ops_mod.Session,
    arena_state: std.heap.ArenaAllocator,
    router: FakeRouter = .{},
    workers: NoWorkers = .{},

    fn init(self: *Fixture) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(std.testing.io, &buffer);
        self.root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(self.root);
        var project = try ops_mod.Project.createWithOptions(allocator, self.root, "empty", "proj", .{ .git = true });
        project.deinit();
        var runner: git_mod.Runner = .{ .io = std.testing.io, .root = self.root };
        if (!(runner.succeeds(allocator, &.{ "rev-parse", "--verify", "--quiet", "HEAD" }) catch false)) {
            std.debug.print("git not available in this environment; skipping\n", .{});
            return error.SkipZigTest;
        }
        self.session = try ops_mod.Session.open(allocator, std.testing.io, self.root);
        self.arena_state = .init(allocator);
        self.router = .{};
        self.workers = .{};
        self.session.lanes = .{ .workers = self.workers.workers() };
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ctx(self: *Fixture) tools.Context {
        return .{ .arena = self.arena_state.allocator(), .io = std.testing.io, .ops = self.session.ops(), .project_dir = self.root, .lanes = self.router.router() };
    }

    fn call(self: *Fixture, context: tools.Context, name: []const u8, arguments_json: []const u8, problem: *[]const u8) !std.json.ObjectMap {
        const arena = self.arena_state.allocator();
        const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{});
        var document: std.Io.Writer.Allocating = .init(arena);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        try tools.call(context, name, arguments.object, &out, problem);
        return (try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{})).object;
    }
};

fn text(reply: std.json.ObjectMap, index: usize) []const u8 {
    return reply.get("content").?.array.items[index].object.get("text").?.string;
}

fn isError(reply: std.json.ObjectMap) bool {
    const flag = reply.get("isError") orelse return false;
    return flag == .bool and flag.bool;
}

test "a call naming a lane is forwarded without its lane, and the worker's answer is the answer" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var problem: []const u8 = "";
    const made = try fixture.session.ops().laneNew(allocator, .{ .name = "sky" });
    made.deinit();

    const reply = try fixture.call(fixture.ctx(), "spawn", "{\"name\":\"Sun\",\"lane\":\"sky\"}", &problem);
    try expectEqualStrings("spawn done in sky", text(reply, 0));
    try expectEqual(@as(u32, 1), fixture.router.sent);
    try expectEqualStrings("{\"name\":\"Sun\"}", fixture.router.arguments());

    // No lane, an empty lane, or a tool about the session: the main copy.
    _ = try fixture.call(fixture.ctx(), "list_entities", "{}", &problem);
    _ = try fixture.call(fixture.ctx(), "list_entities", "{\"lane\":\"\"}", &problem);
    const listed = try fixture.call(fixture.ctx(), "lane_ls", "{\"lane\":\"sky\"}", &problem);
    try std.testing.expectStringStartsWith(text(listed, 0), "1 lane(s):\nsky: ");
    try expectEqual(@as(u32, 1), fixture.router.sent);

    // The worker's own argument check is the call's.
    try std.testing.expectError(error.InvalidParams, fixture.call(fixture.ctx(), "get_entity", "{\"lane\":\"sky\"}", &problem));
    try expectEqualStrings("argument \"id\" is required", problem);
    // A lane that dies during the call: said, and the rest unaffected.
    const died = try fixture.call(fixture.ctx(), "step", "{\"lane\":\"sky\"}", &problem);
    try expect(isError(died));
    try std.testing.expectStringStartsWith(text(died, 0), "lane 'sky' did not answer: the worker ended during the call.");
    // `lane` must be a name.
    try std.testing.expectError(error.InvalidParams, fixture.call(fixture.ctx(), "spawn", "{\"lane\":3}", &problem));
}

test "a lane there is not is named with the lanes there are, and nothing is sent; a stopped or crashed worker is started again and the answer says so" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var problem: []const u8 = "";
    const made = try fixture.session.ops().laneNew(allocator, .{ .name = "sky" });
    made.deinit();
    try expectEqual(@as(u32, 1), fixture.workers.starts);

    fixture.router.not_running_first = 1;
    const unknown = try fixture.call(fixture.ctx(), "spawn", "{\"lane\":\"sea\"}", &problem);
    try expect(isError(unknown));
    try expectEqualStrings("no lane 'sea'; the lanes are: sky", text(unknown, 0));
    try expectEqual(@as(u32, 1), fixture.workers.starts);

    fixture.router.not_running_first = 1;
    const again = try fixture.call(fixture.ctx(), "spawn", "{\"lane\":\"sky\"}", &problem);
    try expect(!isError(again));
    try expectEqualStrings("zigame: lane 'sky''s worker had crashed: killed by signal 6; it was started again for this call (its world starts from the lane's files).", text(again, 0));
    try expectEqualStrings("spawn done in sky", text(again, 1));
    try expectEqual(@as(u32, 2), fixture.workers.starts);
}

test "a tool the person always denies is refused before a lane's call is sent, a read-only turn's writes are not (they change only the copy), and a host with no router serves no lanes" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var problem: []const u8 = "";
    var context = fixture.ctx();
    var unused: u8 = 0;
    context.gate = .{ .ctx = &unused, .refuses = ReadOnly.refuses, .denied = DeniesSpawn.denied };
    const refused = try fixture.call(context, "spawn", "{\"lane\":\"sky\"}", &problem);
    try expect(isError(refused));
    try expect(std.mem.startsWith(u8, text(refused, 0), "the person always denies spawn"));
    try expectEqual(@as(u32, 0), fixture.router.sent);
    // : in a read-only or plan turn the
    // agent may try things in a copy; only the main copy stays untouched.
    context.gate = .{ .ctx = &unused, .refuses = ReadOnly.refuses };
    const sent = try fixture.call(context, "set_component", "{\"lane\":\"sky\",\"entity\":1}", &problem);
    try expect(!isError(sent));
    try expectEqual(@as(u32, 1), fixture.router.sent);
    try std.testing.expectError(error.UnknownTool, fixture.call(fixture.ctx(), "no_such_tool", "{\"lane\":\"sky\"}", &problem));

    context = fixture.ctx();
    context.lanes = null;
    const none = try fixture.call(context, "spawn", "{\"lane\":\"sky\"}", &problem);
    try expectEqualStrings(lane_route.no_lanes_sentence, text(none, 0));
}

test "a lane's call leaves the main copy's edit trail alone: no window on it, its note kept for the main copy's next answer" {
    const edit_trail_ops = @import("../ops/edit_trail_ops.zig");
    const marker = @import("../ops/edit_trail.zig").EditTrail.marker;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var problem: []const u8 = "";
    const made = try fixture.session.ops().laneNew(allocator, .{ .name = "sky" });
    made.deinit();
    var context = fixture.ctx();
    context.edit_trail = &fixture.session.edit_trail;
    edit_trail_ops.recordPerson(fixture.session, .{ .key = 7, .name = "Ground", .component = "Transform", .field = "position", .old = "(0, 0, 0)", .new = "(3, 0, 1)" });
    edit_trail_ops.recordPerson(fixture.session, .{ .caption = "Moved Ground", .key = 7 });

    // The lane's agent hears its own lane's trail, from its worker: not this one.
    const routed = try fixture.call(context, "list_scenes", "{\"lane\":\"sky\"}", &problem);
    for (routed.get("content").?.array.items) |block| try expect(std.mem.indexOf(u8, block.object.get("text").?.string, marker) == null);
    try expect(fixture.session.edit_trail.hasUntold());
    // Its call was not a window on the main copy: a file changing now is the person's.
    try expect(!fixture.session.edit_trail.isAgentActing(nowMs()));

    // The main copy's next answer says it.
    const main = try fixture.call(context, "list_scenes", "{}", &problem);
    const blocks = main.get("content").?.array.items;
    try expect(std.mem.indexOf(u8, blocks[blocks.len - 1].object.get("text").?.string, marker) != null);
    try expect(!fixture.session.edit_trail.hasUntold());
    try expect(fixture.session.edit_trail.isAgentActing(nowMs()));
}

test "tools/list offers lane on every routable tool's top-level properties, and only on a host that serves lanes" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    for ([_]bool{ true, false }) |served| {
        var context = fixture.ctx();
        if (!served) context.lanes = null;
        var document: std.Io.Writer.Allocating = .init(arena);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        try tools.writeToolListWith(context, &out);
        const listed = try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{});
        try expectEqual(api.tools.len, listed.array.items.len);
        var with_lane: usize = 0;
        for (listed.array.items) |tool| {
            const name = tool.object.get("name").?.string;
            const properties = tool.object.get("inputSchema").?.object.get("properties").?.object;
            const lane = properties.get("lane");
            if (lane != null) {
                with_lane += 1;
                try expectEqualStrings("string", lane.?.object.get("type").?.string);
            }
            try expectEqual(served and lane_route.routable(name), lane != null);
        }
        try expectEqual(if (served) api.tools.len - lane_route.unroutable.len else 0, with_lane);
    }
}

test "the schema's top-level properties are found past nested ones and strings" {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try lane_route.writeSchemaWithLane(&writer, "{\"type\":\"object\",\"oneOf\":[{\"properties\":{\"a\":{}}}],\"description\":\"\\\"properties\\\":{\",\"properties\":{}}");
    try expectEqualStrings("{\"type\":\"object\",\"oneOf\":[{\"properties\":{\"a\":{}}}],\"description\":\"\\\"properties\\\":{\",\"properties\":{\"lane\":{\"type\":\"string\"}}}", writer.buffered());
    writer = .fixed(&buffer);
    try lane_route.writeSchemaWithLane(&writer, "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"object\",\"properties\":{}}}}");
    try expectEqualStrings("{\"type\":\"object\",\"properties\":{\"lane\":{\"type\":\"string\"},\"x\":{\"type\":\"object\",\"properties\":{}}}}", writer.buffered());
    try expect(lane_route.topLevelProperties("{\"type\":\"object\"}") == null);
}

/// Wall-clock milliseconds, as the edit trail measures them.
fn nowMs() i64 {
    return @intCast(@divFloor(std.Io.Timestamp.now(std.testing.io, .real).nanoseconds, std.time.ns_per_ms));
}
