//! `set_input_map` and `get_input_map` on a real session: an agent writes a
//! hold and a context in the words of `project.json`, reads them back with what
//! is on now, and a value nobody can read is an error that says what is wanted.
const std = @import("std");
const tools = @import("tools.zig");
const ops_mod = @import("../ops/ops.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Caller = struct {
    ctx: tools.Context,
    problem: []const u8 = "",

    fn call(self: *Caller, name: []const u8, arguments_json: []const u8) ![]const u8 {
        const arena = self.ctx.arena;
        const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{});
        var document: std.Io.Writer.Allocating = .init(arena);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        try tools.call(self.ctx, name, arguments.object, &out, &self.problem);
        const reply = try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{});
        return reply.object.get("content").?.array.items[0].object.get("text").?.string;
    }

    /// The row whose `key` is `name` in what `get_input_map` answers.
    fn row(self: *Caller, key: []const u8, name: []const u8) !std.json.ObjectMap {
        const rows = try std.json.parseFromSliceLeaky(std.json.Value, self.ctx.arena, try self.call("get_input_map", "{}"), .{});
        for (rows.array.items) |item| {
            const found = item.object.get(key) orelse continue;
            if (std.mem.eql(u8, found.string, name)) return item.object;
        }
        return error.NoSuchRow;
    }
};

/// A project of its own with an agent at it.
const Desk = struct {
    tmp: std.testing.TmpDir,
    session: *ops_mod.Session,
    arena: *std.heap.ArenaAllocator,
    agent: Caller,

    fn init() !Desk {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const arena = try allocator.create(std.heap.ArenaAllocator);
        errdefer allocator.destroy(arena);
        arena.* = .init(allocator);
        errdefer arena.deinit();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = try arena.allocator().dupe(u8, buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)]);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Buttons", .{ .git = false });
        project.deinit();
        const session = try ops_mod.Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .session = session, .arena = arena, .agent = .{ .ctx = .{ .arena = arena.allocator(), .io = std.testing.io, .ops = session.ops(), .project_dir = root } } };
    }

    fn deinit(self: *Desk) void {
        self.session.deinit();
        self.arena.deinit();
        allocator.destroy(self.arena);
        self.tmp.cleanup();
    }
};

test "an agent says what a game's controllers do, one thing at a time, and is told what cannot be" {
    var desk = try Desk.init();
    defer desk.deinit();
    const agent = &desk.agent;
    try expectEqualStrings("Rumble pattern cannon set (input.rumbles).", try agent.call("set_input_map", "{\"rumble\":{\"name\":\"cannon\",\"beats\":[[1,0.6,0.15],[0.4,0.1,0.3]]}}"));
    try expectEqualStrings("2 player(s) have a colour of their own on their controller (input.lights).", try agent.call("set_input_map", "{\"lights\":[\"#2b7bff\",\"#ff4030\"]}"));
    try expectEqualStrings("A lost controller pauses the game (input.lost_controller).", try agent.call("set_input_map", "{\"lost_controller\":\"pause\"}"));
    try expectEqualStrings("Joining during play is on (input.drop_in).", try agent.call("set_input_map", "{\"drop_in\":true}"));
    try expectEqualStrings("Action fire rebound.", try agent.call("set_input_map", "{\"action\":\"fire\",\"axes\":[\"righttrigger\"],\"feel\":{\"kind\":\"weapon\",\"to\":0.7}}"));
    try expectEqual(@as(f64, 0.7), (try agent.row("action", "fire")).get("feel").?.object.get("to").?.float);
    const pads = &desk.session.input_map.pads;
    try expectEqual(@as(usize, 2), pads.rumbles.find("cannon").?.len);
    try expectEqual([3]u8{ 0xff, 0x40, 0x30 }, pads.lights.of(2).?);
    try expect(pads.lost == .pause and pads.drop_in);

    for ([_][2][]const u8{
        .{ "{\"rumble\":{\"name\":\"cannon\",\"beats\":[[7,0,1]]}}", "a beat is" },
        .{ "{\"lights\":[\"blue\"]}", "input.lights is up to 8 colours" },
        .{ "{\"lost_controller\":\"wait\"}", "pause or go_on" },
        .{ "{\"action\":\"fire\",\"feel\":\"soft\"}", "resist, weapon or buzz" },
    }) |case| {
        errdefer std.debug.print("{s}: {s}\n", .{ case[0], agent.problem });
        try std.testing.expectError(error.InvalidParams, agent.call("set_input_map", case[0]));
        try expect(std.mem.indexOf(u8, agent.problem, case[1]) != null);
    }
    try expect(pads.lost == .pause and pads.lights.count == 2);

    // A pattern without beats goes, and the shared sentence says so.
    try expectEqualStrings("Rumble pattern cannon removed (input.rumbles).", try agent.call("set_input_map", "{\"rumble\":{\"name\":\"cannon\",\"beats\":[]}}"));
    try expect(pads.rumbles.find("cannon") == null);
}

test "an agent writes a hold in a context, reads both back with what is on, and is told what a bad value wants" {
    var desk = try Desk.init();
    defer desk.deinit();
    const agent = &desk.agent;
    // A map with no context lists its actions and nothing else.
    try expect(std.mem.indexOf(u8, try agent.call("get_input_map", "{}"), "\"context\"") == null);

    try expectEqualStrings("Context on_foot set (input.contexts).", try agent.call("set_input_map", "{\"context\":{\"name\":\"on_foot\",\"on\":true}}"));
    _ = try agent.call("set_input_map", "{\"context\":{\"name\":\"driving\",\"priority\":1,\"alone\":true}}");
    try expectEqualStrings("Action throw rebound.", try agent.call("set_input_map",
        \\{"action":"throw","keys":["E"],"trigger":"hold","seconds":0.4,"contexts":["on_foot"],"label":"@throw"}
    ));
    const throw = try agent.row("action", "throw");
    try expectEqualStrings("hold", throw.get("trigger").?.string);
    try expectEqual(@as(f64, 0.4), throw.get("seconds").?.float);
    try expectEqualStrings("on_foot", throw.get("contexts").?.array.items[0].string);
    try expectEqualStrings("@throw", throw.get("label").?.string);
    // An action that uses none of it says none of it.
    try expect((try agent.row("action", "jump")).get("trigger") == null);
    const on_foot = try agent.row("context", "on_foot");
    try expect(on_foot.get("on_now").?.bool and on_foot.get("on").?.bool);
    const driving = try agent.row("context", "driving");
    try expect(!driving.get("on_now").?.bool and driving.get("alone").?.bool);
    try expectEqual(@as(i64, 1), driving.get("priority").?.integer);

    try std.testing.expectError(error.InvalidParams, agent.call("set_input_map", "{\"action\":\"throw\",\"trigger\":\"twice\"}"));
    try expect(std.mem.indexOf(u8, agent.problem, "double_tap") != null);
    try std.testing.expectError(error.InvalidParams, agent.call("set_input_map", "{\"context\":\"driving\"}"));
    try expect(std.mem.indexOf(u8, agent.problem, "\"name\"") != null);
    try expectEqualStrings("hold", (try agent.row("action", "throw")).get("trigger").?.string);

    // The one with an action in it stays; the other goes.
    try expect(std.mem.indexOf(u8, try agent.call("set_input_map", "{\"context\":{\"name\":\"on_foot\"},\"remove\":true}"), "removed") == null);
    try expectEqualStrings("Context driving removed (input.contexts).", try agent.call("set_input_map", "{\"context\":{\"name\":\"driving\"},\"remove\":true}"));
    _ = try agent.row("context", "on_foot");
    try std.testing.expectError(error.NoSuchRow, agent.row("context", "driving"));
}

test "an agent names the controls a player has, reads them back, and is told of one that is no action" {
    var desk = try Desk.init();
    defer desk.deinit();
    const agent = &desk.agent;
    try expectEqualStrings("2 action(s) are the player's controls; their page and a touch screen leave out the rest (input.controls).", try agent.call("set_input_map", "{\"controls\":[\"Horizontal\",\"jump\"]}"));
    try expect(!(try agent.row("action", "fire")).get("player").?.bool);
    try expect((try agent.row("action", "jump")).get("player") == null);
    // With an action of the same call, which is there by then.
    try expectEqualStrings("Action dash rebound.", try agent.call("set_input_map", "{\"action\":\"dash\",\"keys\":[\"E\"],\"controls\":[\"jump\",\"dash\"]}"));
    try expect((try agent.row("action", "dash")).get("player") == null);
    try expect(!(try agent.row("action", "Horizontal")).get("player").?.bool);
    const refused = try agent.call("set_input_map", "{\"controls\":[\"jump\",\"roll\"]}");
    try expect(std.mem.indexOf(u8, refused, "roll") != null or std.mem.indexOf(u8, refused, "NotFound") != null);
    try expect(desk.session.input_map.find("dash").?.player);
    try expectEqualStrings("Every action is a control of the player's again (input.controls).", try agent.call("set_input_map", "{\"controls\":[]}"));
    try expect((try agent.row("action", "fire")).get("player") == null);
}
