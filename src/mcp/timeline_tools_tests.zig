//! `get_timeline`, `set_timeline`, `timeline_strip` and `play_timeline` through the
//! agent's door, on a real session: a scene made from words, looked at, changed and
//! played in a handful of short answers; what is no such call is refused in words.
const std = @import("std");
const tools = @import("tools.zig");
const answer_budget = @import("answer_budget.zig");
const ops_mod = @import("../ops/ops.zig");
const Painter = @import("../ops/timeline_strip_ops_tests.zig").Painter;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Reply = struct {
    /// Its first block, the words.
    text: []const u8,
    failed: bool,
    /// The bytes of the picture beside them, as base64.
    picture: []const u8 = "",
};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *ops_mod.Session,
    arena_state: std.heap.ArenaAllocator,

    fn init(self: *Fixture) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(std.testing.io, &buffer);
        self.root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(self.root);
        var project = try ops_mod.Project.createWithOptions(allocator, self.root, "empty", "proj", .{ .git = false });
        project.deinit();
        self.session = try ops_mod.Session.open(allocator, std.testing.io, self.root);
        errdefer self.session.deinit();
        try self.session.loadDefaultScene();
        self.arena_state = .init(allocator);
        _ = try self.session.ops().spawn(.{ .name = "Gate", .components_json = "{\"Transform\":{\"position\":[0,1,0]},\"MeshRenderer\":{\"mesh\":\"cube\"}}" });
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// The tool as the agent calls it, or the words of an argument that is wrong.
    fn call(self: *Fixture, name: []const u8, arguments_json: []const u8) !Reply {
        const arena = self.arena_state.allocator();
        const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{});
        var document: std.Io.Writer.Allocating = .init(arena);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        var problem: []const u8 = "";
        const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = self.session.agentOps(), .project_dir = self.root };
        tools.call(ctx, name, arguments.object, &out, &problem) catch |err| switch (err) {
            error.InvalidParams => return .{ .text = problem, .failed = true },
            else => return err,
        };
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{});
        const content = parsed.object.get("content").?.array.items;
        return .{
            .text = content[0].object.get("text").?.string,
            .failed = parsed.object.get("isError") != null,
            .picture = if (content.len > 1) content[1].object.get("data").?.string else "",
        };
    }

    fn says(self: *Fixture, name: []const u8, arguments_json: []const u8, words: []const u8) !void {
        const reply = try self.call(name, arguments_json);
        try expectEqualStrings(words, reply.text);
        try expect(!reply.failed);
    }

    fn refuses(self: *Fixture, name: []const u8, arguments_json: []const u8, words: []const u8) !void {
        const reply = try self.call(name, arguments_json);
        try expectEqualStrings(words, reply.text);
        try expect(reply.failed);
    }
};

test "a time line is made from words, looked at, changed and played in a few short answers" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.says("get_timeline", "{}", "no time lines, conversations or quests yet: set_timeline makes a time line, from shots in words if you like (docs/STORY.md)");
    // A list of shots is as good as a text with a line for each.
    try fixture.says("set_timeline", "{\"name\":\"intro\",\"shots\":[\"wide on the gate, 2 s\",\"back to the player\"]}",
        \\timelines/intro.timeline.json: 3.5 s: 2 shots
        \\shots[0] { "at": 0, "note": "wide on the gate, 2 s", "frame": ["Gate"], "size": "wide" }
        \\shots[1] { "at": 2, "note": "back to the player", "blend": 1.5, "camera": "game" }
        \\nobody plays it yet: give an entity of its own a Timeline {"file": "timelines/intro.timeline.json", "state": "playing"} to begin with the scene, or start it with a play_timeline row or zigame.timeline.play("intro")
    );
    try fixture.says("set_timeline", "{\"name\":\"intro\",\"edits\":[{\"op\":\"add\",\"path\":\"keys\",\"value\":{\"at\":0,\"entity\":\"Gate\",\"field\":\"Transform.position\"}},{\"op\":\"add\",\"path\":\"keys\",\"value\":{\"at\":2,\"entity\":\"Gate\",\"field\":\"Transform.position\",\"value\":[0,3,0]}},{\"path\":\"shots[0].size\",\"value\":\"full\"}]}",
        \\timelines/intro.timeline.json: 3.5 s: 2 shots, 2 keys
        \\shots[0] { "at": 0, "note": "wide on the gate, 2 s", "frame": ["Gate"], "size": "full" }
        \\keys[0] { "at": 0, "entity": "Gate", "field": "Transform.position", "value": [0, 1, 0] }
        \\keys[1] { "at": 2, "entity": "Gate", "field": "Transform.position", "value": [0, 3, 0] }
        \\nobody plays it yet: give an entity of its own a Timeline {"file": "timelines/intro.timeline.json", "state": "playing"} to begin with the scene, or start it with a play_timeline row or zigame.timeline.play("intro")
    );
    try fixture.says("get_timeline", "{\"name\":\"intro\",\"at\":1}",
        \\timelines/intro.timeline.json. At 1 s of 3.5:
        \\  shots[0] is the picture, from 0 to 2 s
        \\  Gate Transform.position = [0, 2, 0]
    );

    // The strip's picture is in the answer, and its file in the project.
    var painter: Painter = .{};
    fixture.session.renderer = painter.renderer();
    const strip = try fixture.call("timeline_strip", "{\"name\":\"intro\",\"at\":[1,3],\"width\":64,\"height\":36}");
    try expect(!strip.failed);
    try expect(std.mem.endsWith(u8, strip.text, "\n.zigame/timelines/intro.png (140x44)"));
    try expect(std.mem.startsWith(u8, strip.picture, "iVBORw0KGgo"));
    try expectEqual(@as(usize, 2), painter.taken);
    const told = try fixture.call("timeline_strip", "{\"name\":\"intro\",\"pictures\":false}");
    try expect(!told.failed);
    try expectEqualStrings("", told.picture);
    try expectEqual(@as(usize, 2), painter.taken);

    try fixture.refuses("play_timeline", "{\"name\":\"intro\"}", "the game is not running: play it first, or look at pictures of the time line (timeline_strip)");
    try fixture.session.ops().setPlayState(.playing);
    try fixture.says("play_timeline", "{\"name\":\"intro\",\"at\":1,\"speed\":2}", "timelines/intro.timeline.json on \"intro\": playing at 1.00 s of 3.50, speed 2");
    try fixture.says("play_timeline", "{\"name\":\"intro\",\"action\":\"pause\"}", "timelines/intro.timeline.json on \"intro\": paused at 1.00 s of 3.50, speed 2");
}

test "a call that is none is refused in words, and changes nothing" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const refusals = [_][3][]const u8{
        .{ "get_timeline", "{\"name\":\"intro\",\"at\":\"two\"}", "argument \"at\" must be a number" },
        .{ "get_timeline", "{\"name\":\"intro\"}", "Nothing to read: there is no timelines/intro.timeline.json: the project has no time lines yet" },
        .{ "set_timeline", "{\"name\":\"intro\",\"shots\":[1]}", "argument \"shots\" is words, one shot a line" },
        .{ "set_timeline", "{\"name\":\"intro\",\"edits\":{}}", "argument \"edits\" must be a list of {\"op\", \"path\", \"value\"}" },
        .{ "set_timeline", "{\"name\":\"intro\",\"edits\":[{\"op\":\"move\",\"path\":\"keys\"}]}", "edits[0].op is set, add or remove, not \"move\"" },
        .{ "set_timeline", "{\"name\":\"intro\",\"edits\":[{\"path\":\"length\"}]}", "edits[0] needs a value (null takes a setting off)" },
        .{ "set_timeline", "{\"name\":\"intro\",\"edits\":[{\"op\":\"add\",\"value\":{}}]}", "edits[0] needs a path (keys[3].at)" },
        .{ "set_timeline", "{\"name\":\"intro\",\"shots\":\"close on nobody at all\"}", "Nothing was changed: \"close on nobody at all\" names nobody to film; the scene has Camera, Gate" },
        .{ "timeline_strip", "{\"name\":\"intro\",\"at\":[\"one\"]}", "argument \"at\" must be a list of seconds ([1, 2.5])" },
        .{ "play_timeline", "{\"name\":\"intro\",\"action\":\"rewind\"}", "argument \"action\" is play, pause, resume, skip, stop or seek, not \"rewind\"" },
    };
    for (refusals) |refusal| try fixture.refuses(refusal[0], refusal[1], refusal[2]);
    try expect(!fixture.session.project.exists("timelines/intro.timeline.json"));
}

test "a long time line, a long list of them and a noisy game all answer under the ceiling, and say how to read on" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    // Three hundred keys, every tenth of somebody else who is not there.
    var text: std.Io.Writer.Allocating = .init(arena);
    try text.writer.writeAll("{\"keys\":[");
    for (0..300) |index| {
        const name = if (index % 10 == 9) try std.fmt.allocPrint(arena, "Nobody number {d}", .{index}) else "Gate";
        try text.writer.print("{s}{{\"at\":{d},\"entity\":\"{s}\",\"field\":\"Transform.position\",\"value\":[0,{d},0]}}", .{ if (index > 0) "," else "", index, name, index });
    }
    try text.writer.writeAll("]}");
    try fixture.session.project.writeFile("timelines/long.timeline.json", text.written());
    const lean = try fixture.call("get_timeline", "{\"name\":\"long\"}");
    try isLean(lean);
    try expect(contains(lean, " more: `zigame check` says all\n"));
    const said = "of 300: from=";
    const at = std.mem.find(u8, lean.text, said).? + said.len;
    const next = try std.fmt.parseInt(usize, lean.text[at..][0..std.mem.findScalar(u8, lean.text[at..], ' ').?], 10);
    try expect(next > 5);
    const rest = try fixture.call("get_timeline", try std.fmt.allocPrint(arena, "{{\"name\":\"long\",\"from\":{d}}}", .{next}));
    try expect(contains(rest, try std.fmt.allocPrint(arena, "\nkeys[{d}] ", .{next})));
    const whole = try fixture.call("get_timeline", "{\"name\":\"long\",\"detail\":true}");
    try expect(contains(whole, "\nkeys[299] "));

    // Every key changed at once.
    var edits: std.Io.Writer.Allocating = .init(arena);
    try edits.writer.writeAll("{\"name\":\"long\",\"edits\":[");
    for (0..300) |index| try edits.writer.print("{s}{{\"path\":\"keys[{d}].value\",\"value\":[1,{d},0]}}", .{ if (index > 0) "," else "", index, index });
    try edits.writer.writeAll("]}");
    const changed = try fixture.call("set_timeline", edits.written());
    try isLean(changed);
    try expect(contains(changed, " more changed\n"));

    for (0..60) |index| try fixture.session.project.writeFile(try std.fmt.allocPrint(arena, "timelines/part_{d}.timeline.json", .{index}), "{\"length\":3,\"shots\":[{\"at\":0,\"position\":[0,2,9],\"look_at\":\"Gate\"}]}");
    const all = try fixture.call("get_timeline", "{}");
    try isLean(all);
    try expect(contains(all, " more in timelines/, talks/ and quests/"));

    // Twenty-four shots of three people each, over a script that says something else at every step.
    try fixture.session.project.writeFile("scripts/noise.lua",
        \\local count = 0
        \\function on_update(self, dt)
        \\  count = count + 1
        \\  zigame.emit("something_happened_number_" .. count)
        \\end
        \\
    );
    _ = try fixture.session.ops().spawn(.{ .name = "Noise", .components_json = "{\"Script\":{\"path\":\"scripts/noise.lua\"}}" });
    for ([_][]const u8{ "The old guard", "The young guard" }) |name| _ = try fixture.session.ops().spawn(.{ .name = name, .components_json = "{\"Transform\":{\"position\":[1,1,0]},\"MeshRenderer\":{\"mesh\":\"cube\"}}" });
    var shots: std.Io.Writer.Allocating = .init(arena);
    try shots.writer.writeAll("{\"length\":12,\"keys\":[{\"at\":0,\"entity\":\"The young guard\",\"field\":\"Transform.position\",\"value\":[-1,1,0]}],\"shots\":[");
    for (0..24) |index| try shots.writer.print("{s}{{\"at\":{d},\"name\":\"picture number {d}\",\"position\":[0,2,9],\"look_at\":\"Gate\",\"focus\":\"The old guard\",\"handheld\":0.5}}", .{ if (index > 0) "," else "", @as(f64, @floatFromInt(index)) * 0.5, index });
    try shots.writer.writeAll("]}");
    try fixture.session.project.writeFile("timelines/noisy.timeline.json", shots.written());
    var painter: Painter = .{};
    fixture.session.renderer = painter.renderer();
    const strip = try fixture.call("timeline_strip", "{\"name\":\"noisy\",\"width\":64,\"height\":36}");
    try isLean(strip);
    try expectEqual(@as(usize, 24), painter.taken);
    try expect(contains(strip, "\n24: "));
    try expect(contains(strip, "\nover at 12.00 s"));
}

/// It answered, in as many characters as an agent can carry about.
fn isLean(reply: Reply) !void {
    if (!reply.failed and reply.text.len < answer_budget.ceiling) return;
    std.debug.print("\n{s} in {d} characters:\n{s}\n", .{ if (reply.failed) "a refusal" else "an answer", reply.text.len, reply.text });
    return error.NotLean;
}

fn contains(reply: Reply, words: []const u8) bool {
    if (std.mem.find(u8, reply.text, words) != null) return true;
    std.debug.print("\n\"{s}\" is not in:\n{s}\n", .{ words, reply.text[0..@min(reply.text.len, 2500)] });
    return false;
}
