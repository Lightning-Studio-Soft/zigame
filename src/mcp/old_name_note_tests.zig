//! An agent that says an old name (docs/PROJECT_FORMAT.md -> "When a name
//! changes"): the call is served in today's names, wherever it goes, and the
//! answer says each new name once. The renames are made up: `set_component`
//! was `put_component` with its `fields` called `values`, and the component
//! `Grip` was `Clasp`.
const std = @import("std");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const old_name = @import("../ecs/old_name.zig");
const renamed_fixture = @import("../ecs/renamed_fixture.zig");
const tool_table = @import("../ops/api/tool_table.zig");
const lane_route = @import("lane_route.zig");
const tools = @import("tools.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The table's own row of `name`, for a test to rename.
fn rowOf(comptime name: []const u8) api.Tool {
    return comptime row: {
        @setEvalBranchQuota(10_000);
        for (api.tools) |tool| if (std.mem.eql(u8, tool.name, name)) break :row tool;
        unreachable;
    };
}

const renamed = [_]api.Tool{row: {
    var row = rowOf("set_component");
    row.was = &.{.{ .name = "put_component", .since = "1.2.0" }};
    row.old_arguments = &.{.{ .word = "values", .now = "fields", .since = "1.2.0" }};
    break :row row;
}};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *ops_mod.Session,
    arena_state: std.heap.ArenaAllocator,
    told: tools.old_name_note.Told = .{},
    pretended: []const api.Tool,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        const session = try ops_mod.Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try renamed_fixture.register(&session.registry);
        return .{ .tmp = tmp, .session = session, .arena_state = .init(allocator), .pretended = tool_table.pretend(&renamed) };
    }

    fn deinit(self: *Fixture) void {
        _ = tool_table.pretend(self.pretended);
        self.arena_state.deinit();
        self.session.deinit();
        self.tmp.cleanup();
    }

    fn context(self: *Fixture) tools.Context {
        return .{
            .arena = self.arena_state.allocator(),
            .io = std.testing.io,
            .ops = self.session.ops(),
            .project_dir = self.session.project.root,
            .old_names = &self.told,
        };
    }

    /// The text blocks of the answer, each on lines of its own.
    fn call(self: *Fixture, ctx: tools.Context, name: []const u8, comptime arguments: []const u8, values: anytype) ![]const u8 {
        const arena = self.arena_state.allocator();
        const given = try std.json.parseFromSliceLeaky(std.json.Value, arena, try std.fmt.allocPrint(arena, arguments, values), .{});
        var document: std.Io.Writer.Allocating = .init(arena);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        var problem: []const u8 = "";
        tools.call(ctx, name, given.object, &out, &problem) catch |err| {
            if (err != error.InvalidParams) return err;
            return std.fmt.allocPrint(arena, "invalid: {s}\n", .{problem});
        };
        const reply = try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{});
        var words: std.ArrayList(u8) = .empty;
        for (reply.object.get("content").?.array.items) |block| try words.print(arena, "{s}\n", .{block.object.get("text").?.string});
        return words.items;
    }

    fn grip(self: *Fixture, entity: api.Entity) !*const renamed_fixture.Grip {
        return self.session.world.getComponent(entity, renamed_fixture.Grip) orelse error.NoGrip;
    }
};

test "old_name_note: a call that says old names does what today's would, and says the new ones once" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const entity = try fixture.session.world.createNamedEntity("Hand");
    const first = try fixture.call(fixture.context(), "put_component", "{{\"entity\":{d},\"component\":\"Clasp\",\"values\":{{\"range\":3,\"shape\":\"cube\"}}}}", .{entity});
    try expectEqual(@as(f32, 3), (try fixture.grip(entity)).reach);
    try expectEqual(renamed_fixture.Shape.box, (try fixture.grip(entity)).shape);
    const note = first[std.mem.indexOf(u8, first, "zigame: ").?..];
    try expectEqualStrings("zigame: the tool put_component is called set_component since zigame 1.2.0; " ++
        "set_component's argument \"values\" is called \"fields\" since zigame 1.2.0; " ++
        "the component Clasp is called Grip since zigame 1.2.0; " ++
        "Grip.range is called Grip.reach since zigame 1.2.0; " ++
        "shape's word \"cube\" is \"box\" since zigame 1.2.0" ++
        ". The old name still works; use the new one from here on.\n", note);

    // Each is said once by a server, however often it is used; a new one is said.
    const again = try fixture.call(fixture.context(), "put_component", "{{\"entity\":{d},\"component\":\"Clasp\",\"values\":{{\"range\":4}}}}", .{entity});
    try expectEqual(@as(f32, 4), (try fixture.grip(entity)).reach);
    try expect(std.mem.indexOf(u8, again, "zigame: ") == null);
    const other = try fixture.call(fixture.context(), "put_component", "{{\"entity\":{d},\"component\":\"Clasp\",\"values\":{{\"distance\":5}}}}", .{entity});
    try expect(std.mem.endsWith(u8, other, "zigame: Grip.distance is called Grip.reach since zigame 1.1.0. The old name still works; use the new one from here on.\n"));

    // Today's names cost no word.
    const today = try fixture.call(fixture.context(), "set_component", "{{\"entity\":{d},\"component\":\"Grip\",\"fields\":{{\"reach\":6}}}}", .{entity});
    try expect(std.mem.indexOf(u8, today, "since zigame") == null);
}

test "old_name_note: what is wrong with a call by old names is said with the new ones" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const answer = try fixture.call(fixture.context(), "put_component", "{{\"entity\":1,\"component\":\"Grip\",\"values\":3}}", .{});
    try expect(std.mem.startsWith(u8, answer, "invalid: "));
    try expect(std.mem.indexOf(u8, answer, "\"fields\"") != null);
    try expect(std.mem.indexOf(u8, answer, "set_component's argument \"values\" is called \"fields\"") != null);
}

test "old_name_note: a gate knows a tool by its name of today, whatever the call says" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const Gate = struct {
        fn refuses(_: *anyopaque, name: []const u8) bool {
            return tools.mutates(name);
        }
        fn denied(_: *anyopaque, name: []const u8) bool {
            return std.mem.eql(u8, name, "set_component");
        }
    };
    try expect(tools.mutates("put_component"));
    try expect(tools.isTool("put_component"));
    try expect(!tools.isTool("put_components"));
    const entity = try fixture.session.world.createNamedEntity("Hand");
    var ctx = fixture.context();
    ctx.gate = .{ .ctx = &fixture, .refuses = Gate.refuses };
    const read_only = try fixture.call(ctx, "put_component", "{{\"entity\":{d},\"component\":\"Grip\",\"fields\":{{}}}}", .{entity});
    try expect(std.mem.startsWith(u8, read_only, tools.read_only_turn_refusal));
    ctx.gate.?.denied = Gate.denied;
    const denied = try fixture.call(ctx, "put_component", "{{\"entity\":{d},\"component\":\"Grip\",\"fields\":{{}}}}", .{entity});
    try expect(std.mem.startsWith(u8, denied, "the person always denies set_component"));
    try expect(!fixture.session.world.hasComponent(entity, renamed_fixture.Grip));
}

test "old_name_note: a lane's worker is asked in today's names, and its answer says them" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const Router = struct {
        sent: []const u8 = "",

        fn forward(raw: *anyopaque, arena: std.mem.Allocator, lane: []const u8, tool: []const u8, arguments_json: []const u8) error{OutOfMemory}!lane_route.Forwarded {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.sent = try std.fmt.allocPrint(arena, "{s} {s} {s}", .{ lane, tool, arguments_json });
            return .{ .result = "{\"content\":[{\"type\":\"text\",\"text\":\"done\"}]}" };
        }
    };
    var router: Router = .{};
    var ctx = fixture.context();
    ctx.lanes = .{ .ctx = &router, .vtable = &.{ .forward = Router.forward } };
    const answer = try fixture.call(ctx, "put_component", "{{\"lane\":\"red\",\"entity\":1,\"component\":\"Clasp\",\"values\":{{}}}}", .{});
    // The component is the worker's to know: it has the project.
    try expectEqualStrings("red set_component {\"entity\":1,\"component\":\"Clasp\",\"fields\":{}}", router.sent);
    try expect(std.mem.startsWith(u8, answer, "done\nzigame: the tool put_component is called set_component"));
}

test "old_name_note: a permission answer is one JSON text, whatever it was asked about" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const answer = try fixture.call(fixture.context(), "approve", "{{\"tool_name\":\"mcp__zigame__put_component\",\"input\":{{}}}}", .{});
    try expectEqualStrings(tools.approve_no_host_reply ++ "\n", answer);
}

test "old_name_note: past what one server remembers a name is said again, never kept quiet" {
    var told: tools.old_name_note.Told = .{ .known = @splat(0), .len = tools.old_name_note.Told.max };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var heard: old_name.Heard = .{};
    _ = heard.add(.{ .kind = .tool, .was = "put_component", .now = "set_component", .since = "1.2.0" });
    for (0..2) |_| try expect(try tools.old_name_note.text(arena_state.allocator(), std.testing.io, &told, &heard) != null);
}
