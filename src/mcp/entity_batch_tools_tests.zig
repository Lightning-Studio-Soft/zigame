//! **Many entities in one call, as the agent meets it**: `get_entities` and
//! `edit_entities` through `tools.call`, the one line `edit_entities`
//! answers, the `next:` line a loop of single calls hears, the descriptions
//! that name the batch tools, and what 500 single `set_component` calls cost
//! against one batch of the same 500 rows (docs/PROJECT_FORMAT.md → "Many
//! entities in one call"). `ZIGAME_MEASURE_BATCH=1` prints the measurement.
const std = @import("std");
const tools = @import("tools.zig");
const ops_mod = @import("../ops/ops.zig");
const api = @import("../ops/api.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Reminder = tools.CheckpointReminder;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *ops_mod.Session,
    arena_state: std.heap.ArenaAllocator,
    reminder: Reminder = .{},
    /// What the calls answered, all of it: what the agent re-reads.
    answered: usize = 0,
    reminders: usize = 0,
    hints: usize = 0,
    /// The first ball; ball `k` is `first + k` (a new world counts up).
    first: api.Entity = 0,

    fn init(entities: usize) !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        self.* = .{ .tmp = std.testing.tmpDir(.{}), .root = undefined, .session = undefined, .arena_state = .init(allocator) };
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(std.testing.io, &buffer);
        self.root = try std.fs.path.join(allocator, &.{ buffer[0..length], "pool" });
        errdefer allocator.free(self.root);
        var project = try ops_mod.Project.createWithOptions(allocator, self.root, "empty", "Pool", .{ .git = false });
        project.deinit();
        self.session = try ops_mod.Session.open(allocator, std.testing.io, self.root);
        errdefer self.session.deinit();
        try self.session.loadDefaultScene();
        for (0..entities) |index| {
            var name: [32]u8 = undefined;
            const ball = try self.session.ops().spawn(.{ .name = try std.fmt.bufPrint(&name, "Ball {d}", .{index}), .components_json = "{\"Transform\":{}}" });
            if (index == 0) self.first = ball;
            try expectEqual(self.first + @as(api.Entity, @intCast(index)), ball);
        }
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    /// The agent's call, as the server makes it (its door edits the play
    /// snapshot too); answers the reply's text blocks joined by newlines.
    fn call(self: *Fixture, name: []const u8, arguments_json: []const u8) ![]const u8 {
        const arena = self.arena_state.allocator();
        const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{});
        var document: std.Io.Writer.Allocating = .init(arena);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        var problem: []const u8 = "";
        const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = self.session.agentOps(), .project_dir = self.root, .reminder = &self.reminder };
        try tools.call(ctx, name, arguments.object, &out, &problem);
        const reply = try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{});
        var text: std.Io.Writer.Allocating = .init(arena);
        for (reply.object.get("content").?.array.items) |block| {
            if (block.object.get("text")) |said| {
                try text.writer.print("{s}\n", .{said.string});
                if (std.mem.startsWith(u8, said.string, Reminder.marker)) self.reminders += 1;
                if (std.mem.startsWith(u8, said.string, Reminder.run_marker)) self.hints += 1;
            }
        }
        self.answered += document.written().len;
        return text.written();
    }

    /// `call` with its arguments formatted (the balls' ids).
    fn callf(self: *Fixture, name: []const u8, comptime format: []const u8, format_args: anytype) ![]const u8 {
        return self.call(name, try std.fmt.allocPrint(self.arena_state.allocator(), format, format_args));
    }

    fn scene(self: *Fixture) ![]u8 {
        return self.session.ops().sceneJson(self.arena_state.allocator());
    }
};

fn has(text: []const u8, needle: []const u8) bool {
    if (std.mem.indexOf(u8, text, needle) != null) return true;
    std.debug.print("\n\"{s}\" is not in:\n{s}\n", .{ needle, text[0..@min(text.len, 1500)] });
    return false;
}

test "edit_entities answers one line, and counts as one edit toward the checkpoint reminder" {
    const fixture = try Fixture.init(3);
    defer fixture.deinit();
    const first = fixture.first;
    const answer = try fixture.callf("edit_entities",
        \\{{"edits":[{{"entity":{d},"component":"Transform","fields":{{"position":[1,0,0]}}}},
        \\ {{"entity":{d},"component":"Transform","fields":{{"position":[2,0,0],"scale":[2,2,2]}}}},
        \\ {{"do":"rename","entity":{d},"name":"Cue ball"}}]}}
    , .{ first, first + 1, first + 2 });
    try expectEqualStrings("set 3 fields, renamed 1 on 3 entities, in 3 rows.\n", answer);
    try expectEqual(@as(u32, 1), fixture.reminder.since.load(.monotonic));

    // A refused row is an error naming it; nothing changed and nothing counted.
    const before = try fixture.scene();
    const refused = try fixture.callf("edit_entities", "{{\"edits\":[{{\"do\":\"rename\",\"entity\":{d},\"name\":\"x\"}},{{\"entity\":9999,\"component\":\"Transform\",\"fields\":{{}}}}]}}", .{first});
    try expect(has(refused, "edits[1]: entity 9999 is not alive"));
    try expect(has(refused, "nothing changed"));
    try expectEqualStrings(before, try fixture.scene());
    try expectEqual(@as(u32, 1), fixture.reminder.since.load(.monotonic));
}

test "the third single get_entity or edit in a row names the batch tool, again every tenth, and any other tool ends the run" {
    const fixture = try Fixture.init(3);
    defer fixture.deinit();
    const first = fixture.first;
    const get = try std.fmt.allocPrint(fixture.arena_state.allocator(), "{{\"entity\":{d}}}", .{first});
    try expect(!hints(try fixture.call("get_entity", get)));
    try expect(!hints(try fixture.call("get_entity", get)));
    const third = try fixture.call("get_entity", get);
    try expect(has(third, "next: 3 get_entity calls in a row. get_entities"));
    for (4..Reminder.run_first + Reminder.run_every) |_| try expect(!hints(try fixture.call("get_entity", get)));
    try expect(has(try fixture.call("get_entity", get), "next: 13 get_entity calls in a row"));

    // A single edit starts a run of its own; set, rename and remove are one run.
    try expect(!hints(try fixture.callf("set_component", "{{\"entity\":{d},\"component\":\"Transform\",\"fields\":{{\"position\":[1,0,0]}}}}", .{first + 1})));
    try expect(!hints(try fixture.callf("rename", "{{\"entity\":{d},\"name\":\"Nine ball\"}}", .{first + 1})));
    const edit = try fixture.callf("set_component", "{{\"entity\":{d},\"component\":\"RigidBody\",\"fields\":{{}}}}", .{first + 2});
    try expect(has(edit, "next: 3 single entity edits in a row. edit_entities"));

    // Another tool ends it: two more singles say nothing.
    _ = try fixture.call("list_entities", "{}");
    try expect(!hints(try fixture.callf("remove_component", "{{\"entity\":{d},\"component\":\"RigidBody\"}}", .{first + 2})));
    try expect(!hints(try fixture.callf("rename", "{{\"entity\":{d},\"name\":\"Ten ball\"}}", .{first + 2})));
    // A new turn too.
    fixture.reminder.reset();
    try expect(!hints(try fixture.callf("rename", "{{\"entity\":{d},\"name\":\"Ten\"}}", .{first + 2})));
    try expect(!hints(try fixture.callf("rename", "{{\"entity\":{d},\"name\":\"Eleven\"}}", .{first + 2})));
    try expect(hints(try fixture.callf("rename", "{{\"entity\":{d},\"name\":\"Twelve\"}}", .{first + 2})));
}

test "a failed single call neither counts toward the run nor ends it" {
    const fixture = try Fixture.init(2);
    defer fixture.deinit();
    const first = fixture.first;
    // Two refused gets: no run yet.
    try expect(!hints(try fixture.call("get_entity", "{\"entity\":9999}")));
    try expect(!hints(try fixture.call("get_entity", "{\"entity\":9998}")));
    try expect(!hints(try fixture.callf("get_entity", "{{\"entity\":{d}}}", .{first})));
    // A refused edit inside a run of edits: the third that worked names the tool.
    try expect(!hints(try fixture.callf("rename", "{{\"entity\":{d},\"name\":\"One\"}}", .{first})));
    try expect(!hints(try fixture.callf("set_component", "{{\"entity\":{d},\"component\":\"Transfrom\",\"fields\":{{}}}}", .{first})));
    try expect(!hints(try fixture.callf("rename", "{{\"entity\":{d},\"name\":\"Two\"}}", .{first + 1})));
    try expect(hints(try fixture.callf("rename", "{{\"entity\":{d},\"name\":\"Three\"}}", .{first})));
}

/// Whether an answer carries the line naming the batch tool.
fn hints(text: []const u8) bool {
    return std.mem.indexOf(u8, text, Reminder.run_marker) != null;
}

test "get_entity and set_component name the batch tools in their descriptions" {
    var named: usize = 0;
    for (api.tools) |tool| {
        if (std.mem.eql(u8, tool.name, "get_entity")) {
            try expect(has(tool.description, "get_entities"));
            named += 1;
        }
        if (std.mem.eql(u8, tool.name, "set_component")) {
            try expect(has(tool.description, "edit_entities"));
            named += 1;
        }
        if (std.mem.eql(u8, tool.name, "edit_entities")) {
            try expect(tool.mutates);
            // A row cannot name what a row above spawned: the agent is told to spawn first.
            try expect(has(tool.description, "spawn first, then edit"));
            named += 1;
        }
        if (std.mem.eql(u8, tool.name, "get_entities")) {
            try expect(!tool.mutates);
            named += 1;
        }
    }
    try expectEqual(@as(usize, 4), named);
}

test "get_entities answers ids, missing ids and only the components asked, through the tool" {
    const fixture = try Fixture.init(3);
    defer fixture.deinit();
    const first = fixture.first;
    _ = try fixture.callf("set_component", "{{\"entity\":{d},\"component\":\"Transform\",\"fields\":{{\"position\":[0,2,0]}}}}", .{first + 1});
    const answer = try fixture.callf("get_entities", "{{\"entities\":[{d},9999,{d}],\"components\":[\"Transform\"]}}", .{ first + 1, first });
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, fixture.arena_state.allocator(), answer, .{});
    const rows = parsed.object.get("entities").?.array.items;
    try expectEqual(@as(usize, 2), rows.len);
    try expectEqual(@as(i64, first + 1), rows[0].object.get("id").?.integer);
    try expectEqualStrings("Ball 1", rows[0].object.get("name").?.string);
    const position = rows[0].object.get("components").?.object.get("Transform").?.object.get("position").?.array.items;
    try expectEqual(@as(f64, 2), switch (position[1]) {
        .integer => |number| @as(f64, @floatFromInt(number)),
        .float => |number| number,
        else => -1,
    });
    // Ball 0 is all defaults: its Transform answers no field.
    try expectEqual(@as(usize, 0), rows[1].object.get("components").?.object.get("Transform").?.object.count());
    try expectEqual(@as(i64, 9999), parsed.object.get("missing").?.array.items[0].integer);
}

/// The rows both doors make: ball `index % entities` moves.
fn moveRow(writer: *std.Io.Writer, first: api.Entity, index: usize, entities: usize) !void {
    const x = @as(f32, @floatFromInt(index)) * 0.25;
    try writer.print("{{\"entity\":{d},\"component\":\"Transform\",\"fields\":{{\"position\":[{d},1,0]}}}}", .{ first + index % entities, x });
}

const Cost = struct {
    nanoseconds: u64,
    answered: usize,
    reminders: usize,
    hints: usize,
};

fn singles(fixture: *Fixture, count: usize, entities: usize) !Cost {
    var line: [256]u8 = undefined;
    const started = std.Io.Timestamp.now(std.testing.io, .awake);
    for (0..count) |index| {
        var writer: std.Io.Writer = .fixed(&line);
        try moveRow(&writer, fixture.first, index, entities);
        _ = try fixture.call("set_component", writer.buffered());
    }
    const ended = std.Io.Timestamp.now(std.testing.io, .awake);
    return .{ .nanoseconds = @intCast(ended.nanoseconds - started.nanoseconds), .answered = fixture.answered, .reminders = fixture.reminders, .hints = fixture.hints };
}

fn batch(fixture: *Fixture, count: usize, entities: usize) !Cost {
    var rows: std.Io.Writer.Allocating = .init(allocator);
    defer rows.deinit();
    try rows.writer.writeAll("{\"edits\":[");
    for (0..count) |index| {
        if (index > 0) try rows.writer.writeByte(',');
        try moveRow(&rows.writer, fixture.first, index, entities);
    }
    try rows.writer.writeAll("]}");
    const started = std.Io.Timestamp.now(std.testing.io, .awake);
    const answer = try fixture.call("edit_entities", rows.written());
    const ended = std.Io.Timestamp.now(std.testing.io, .awake);
    try expect(has(answer, "set 500 fields"));
    return .{ .nanoseconds = @intCast(ended.nanoseconds - started.nanoseconds), .answered = fixture.answered, .reminders = fixture.reminders, .hints = fixture.hints };
}

/// The same single edits straight through the agent's op, without the tool
/// layer: what one `set_component` costs the engine itself.
fn opAlone(count: usize, entities: usize, playing: bool) !u64 {
    const fixture = try Fixture.init(entities);
    defer fixture.deinit();
    if (playing) try fixture.session.ops().setPlayState(.playing);
    const door = fixture.session.agentOps();
    var line: [128]u8 = undefined;
    const started = std.Io.Timestamp.now(std.testing.io, .awake);
    for (0..count) |index| {
        const fields = try std.fmt.bufPrint(&line, "{{\"position\":[{d},1,0]}}", .{@as(f32, @floatFromInt(index)) * 0.25});
        try door.setComponent(.{ .entity = fixture.first + @as(api.Entity, @intCast(index % entities)), .component = "Transform", .fields_json = fields });
    }
    const ended = std.Io.Timestamp.now(std.testing.io, .awake);
    return @intCast(ended.nanoseconds - started.nanoseconds);
}
fn measuring() bool {
    const text = std.testing.environ.getAlloc(allocator, "ZIGAME_MEASURE_BATCH") catch return false;
    defer allocator.free(text);
    return std.mem.eql(u8, std.mem.trim(u8, text, " \r\n"), "1");
}

test "500 single set_component calls and one edit_entities of the same 500 rows leave the same scene; the batch costs one call" {
    const count = 500;
    const entities = 140;
    for ([_]bool{ false, true }) |playing| {
        const one_by_one = try Fixture.init(entities);
        defer one_by_one.deinit();
        const at_once = try Fixture.init(entities);
        defer at_once.deinit();
        if (playing) {
            try one_by_one.session.ops().setPlayState(.playing);
            try at_once.session.ops().setPlayState(.playing);
        }
        const slow = try singles(one_by_one, count, entities);
        const fast = try batch(at_once, count, entities);

        // The same world, and (after Stop) the same scene.
        try expectEqual(one_by_one.session.stateDigest(), at_once.session.stateDigest());
        if (playing) {
            try one_by_one.session.ops().setPlayState(.stopped);
            try at_once.session.ops().setPlayState(.stopped);
        }
        try expectEqualStrings(try one_by_one.scene(), try at_once.scene());

        // The counted work: 500 answers, 20 reminders and the batch hints
        // against one answer, no reminder and no hint.
        try expectEqual(@as(usize, count / Reminder.every), slow.reminders);
        try expectEqual(@as(usize, 1 + (count - Reminder.run_first) / Reminder.run_every), slow.hints);
        try expectEqual(@as(usize, 0), fast.reminders);
        try expectEqual(@as(usize, 0), fast.hints);
        try expect(fast.answered * 50 < slow.answered);
        try expectEqual(@as(u32, 1), at_once.reminder.since.load(.monotonic));

        if (measuring()) {
            const alone = try opAlone(count, entities, playing);
            std.debug.print(
                \\
                \\edit_entities measurement ({s}, {d} entities): {d} single set_component calls vs one batch of {d}
                \\  singles: {d:.2} ms in all, {d:.1} us a call ({d:.1} us of it the op alone); {d} answer bytes, {d} reminders, {d} next: lines
                \\  batch:   {d:.2} ms; {d} answer bytes, {d} reminders, {d} next: lines
                \\
            , .{
                if (playing) "playing" else "stopped",
                entities,
                count,
                count,
                @as(f64, @floatFromInt(slow.nanoseconds)) / 1e6,
                @as(f64, @floatFromInt(slow.nanoseconds)) / 1e3 / count,
                @as(f64, @floatFromInt(alone)) / 1e3 / count,
                slow.answered,
                slow.reminders,
                slow.hints,
                @as(f64, @floatFromInt(fast.nanoseconds)) / 1e6,
                fast.answered,
                fast.reminders,
                fast.hints,
            });
        }
    }
}

test "zigame scene edit takes its rows as JSON, a file or standard input, and scene read takes ids and narrowing flags" {
    const args = @import("../cli/args.zig");
    const edit = try args.parse(&.{ "scene", "demo", "edit", "-" });
    try expectEqual(args.SceneAction.edit, edit.scene_action.?);
    try expectEqualStrings("-", edit.rest()[0]);
    try std.testing.expectError(error.MissingArgument, args.parse(&.{ "scene", "demo", "edit" }));
    const all = try args.parse(&.{ "scene", "demo", "read" });
    try expectEqual(args.SceneAction.read, all.scene_action.?);
    try expectEqual(@as(usize, 0), all.rest().len);
    const some = try args.parse(&.{ "scene", "demo", "read", "3,4", "--filter", "ball", "--component", "RigidBody", "--components", "Transform,Collider" });
    try expectEqualStrings("3,4", some.rest()[0]);
    try expectEqualStrings("ball", some.filter.?);
    try expectEqualStrings("RigidBody", some.component.?);
    try expectEqualStrings("Transform,Collider", some.components.?);

    // The rows: the JSON itself, or a file that holds them.
    const rows_input = @import("../cli/rows_input.zig");
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var said: std.Io.Writer.Allocating = .init(arena);
    const inline_rows = "[{\"do\":\"destroy\",\"entity\":3}]";
    try expectEqualStrings(inline_rows, (try rows_input.readRows(std.testing.io, arena, inline_rows, &said.writer)).?);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "rows.json", .data = inline_rows });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const path = try std.fs.path.join(arena, &.{ buffer[0..length], "rows.json" });
    try expectEqualStrings(inline_rows, (try rows_input.readRows(std.testing.io, arena, path, &said.writer)).?);
    const missing = try std.fs.path.join(arena, &.{ buffer[0..length], "nope.json" });
    try expect((try rows_input.readRows(std.testing.io, arena, missing, &said.writer)) == null);
    try expect(has(said.written(), "could not read the rows from"));
}

test "edits or fields nested deeper than 64 levels are refused before they are written back, in any form" {
    const fixture = try Fixture.init(1);
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const deep = 300;
    const opens: [deep]u8 = @splat('[');
    const closes: [deep]u8 = @splat(']');
    // The list as a string: the op refuses it before parsing it.
    const as_text = try fixture.call("edit_entities", "{\"edits\":\"[" ++ opens ++ closes ++ "]\"}");
    try expect(has(as_text, "edits nest arrays and objects deeper than 64 levels; nothing changed"));
    // A `/` row's word and a test's arguments reach the handler unchecked
    // (the MCP server refuses such a body before parsing it).
    const cases = [_][]const u8{
        "{\"edits\":[" ++ opens ++ closes ++ "]}",
        "{\"entity\":0,\"component\":\"Transform\",\"fields\":{\"position\":" ++ opens ++ closes ++ "}}",
    };
    const tool_names = [_][]const u8{ "edit_entities", "set_component" };
    for (cases, tool_names) |text, name| {
        const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
        var document: std.Io.Writer.Allocating = .init(arena);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        var problem: []const u8 = "";
        const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = fixture.session.agentOps(), .project_dir = fixture.root };
        try std.testing.expectError(error.InvalidParams, tools.call(ctx, name, arguments.object, &out, &problem));
        try expect(has(problem, "deeper than 64 levels"));
    }
}

test "get_entities reads only the page it answers, and an id asked twice once" {
    const fixture = try Fixture.init(300);
    defer fixture.deinit();
    const first = fixture.first;
    const page = try fixture.call("get_entities", "{\"filter\":\"Ball\",\"all_fields\":true,\"offset\":10}");
    try expect(has(page, "\"matched\":300"));
    try expect(has(page, "\"offset\":10"));
    try expect(has(page, "offset "));
    const twice = try fixture.callf("get_entities", "{{\"entities\":[{d},{d}],\"components\":[\"Transform\",\"Transform\"]}}", .{ first, first });
    try expect(has(twice, "\"matched\":1"));
    try expectEqual(@as(usize, 1), std.mem.count(u8, twice, "\"Transform\""));
}
