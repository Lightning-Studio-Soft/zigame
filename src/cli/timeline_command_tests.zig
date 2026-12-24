//! `zigame timeline`: what a person sees on the terminal for each of its actions, on
//! a real project, and that a change is one checkpoint they can undo.
const std = @import("std");
const args_mod = @import("args.zig");
const ops_mod = @import("../ops/ops.zig");
const timeline_command = @import("timeline_command.zig");
const Painter = @import("../ops/timeline_strip_ops_tests.zig").Painter;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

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
        var project = try ops_mod.Project.createWithOptions(allocator, self.root, "empty", "proj", .{});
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

    /// What `zigame timeline . <words>` prints, and its exit code.
    fn says(self: *Fixture, words: []const []const u8, typed: ?[]const u8, code: u8, expected: []const u8) !void {
        const arena = self.arena_state.allocator();
        const invocation = try args_mod.parse(try std.mem.concat(arena, []const u8, &.{ &.{ "timeline", "." }, words }));
        var out: std.Io.Writer.Allocating = .init(arena);
        const exit = try timeline_command.answer(arena, self.session.ops(), &invocation, typed, &out.writer);
        try expectEqualStrings(expected, out.written());
        try expectEqual(code, exit);
    }
};

test "a time line is made, read, changed, played and drawn from the command line, a checkpoint for each change" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const nobody = "nobody plays it yet: give an entity of its own a Timeline {\"file\": \"timelines/intro.timeline.json\", \"state\": \"playing\"} to begin with the scene, or start it with a play_timeline row or zigame.timeline.play(\"intro\")\n";
    try fixture.says(&.{"ls"}, null, 0, "no time lines, conversations or quests yet: set_timeline makes a time line, from shots in words if you like (docs/STORY.md)\n");
    const made =
        \\timelines/intro.timeline.json: 3.5 s: 2 shots
        \\shots[0] { "at": 0, "note": "wide on the gate, 2 s", "frame": ["Gate"], "size": "wide" }
        \\shots[1] { "at": 2, "note": "back to the player", "blend": 1.5, "camera": "game" }
        \\
    ++ nobody;
    try fixture.says(&.{ "shots", "intro", "wide on the gate, 2 s", "back to the player" }, null, 0, made);
    // The same from the standard input.
    try fixture.says(&.{ "shots", "intro", "-" }, "wide on the gate, 2 s\nback to the player\n", 0, made);
    try fixture.says(&.{ "add", "intro", "keys", "{\"at\": 0, \"entity\": \"Gate\", \"field\": \"Transform.position\"}", "{\"at\": 2, \"entity\": \"Gate\", \"field\": \"Transform.position\", \"value\": [0, 3, 0]}" }, null, 0,
        \\timelines/intro.timeline.json: 3.5 s: 2 shots, 2 keys
        \\keys[0] { "at": 0, "entity": "Gate", "field": "Transform.position", "value": [0, 1, 0] }
        \\keys[1] { "at": 2, "entity": "Gate", "field": "Transform.position", "value": [0, 3, 0] }
        \\
    ++ nobody);
    try fixture.says(&.{ "set", "intro", "keys.1.at", "1", "shots[0].size", "full" }, null, 0,
        \\timelines/intro.timeline.json: 3.5 s: 2 shots, 2 keys
        \\shots[0] { "at": 0, "note": "wide on the gate, 2 s", "frame": ["Gate"], "size": "full" }
        \\keys[1] { "at": 1, "entity": "Gate", "field": "Transform.position", "value": [0, 3, 0] }
        \\
    ++ nobody);
    try fixture.says(&.{ "show", "intro", "0.5" }, null, 0,
        \\timelines/intro.timeline.json. At 0.5 s of 3.5:
        \\  shots[0] is the picture, from 0 to 2 s
        \\  Gate Transform.position = [0, 2, 0]
        \\
    );
    try fixture.says(&.{ "show", "intro", "keys", "--from", "1" }, null, 0,
        \\timelines/intro.timeline.json: 3.5 s: 2 shots, 2 keys
        \\no entity of a scene has it: something starts it by its name, or nothing does
        \\keys[1] { "at": 1, "entity": "Gate", "field": "Transform.position", "value": [0, 3, 0] }
        \\
    );
    try fixture.says(&.{ "rm", "intro", "keys[0]", "keys[1]" }, null, 0, "timelines/intro.timeline.json: 3.5 s: 2 shots\n" ++ nobody);

    // Each change is one step back.
    const history = try fixture.session.ops().history(fixture.arena_state.allocator(), .{ .limit = 6 });
    defer history.deinit();
    for ([_][]const u8{ "Changed timelines/intro.timeline.json (2 rows removed)", "Changed timelines/intro.timeline.json (2 rows)", "Changed timelines/intro.timeline.json (2 rows)", "Made timelines/intro.timeline.json" }, history.checkpoints[0..4]) |caption, *checkpoint| {
        try expectEqualStrings(caption, checkpoint.caption);
    }

    var painter: Painter = .{};
    fixture.session.renderer = painter.renderer();
    try fixture.says(&.{ "play", "intro" }, null, 0,
        \\timelines/intro.timeline.json: 3.5 s: 2 shots
        \\heard:
        \\  0.02 s intro: event timeline_start
        \\  3.50 s intro: event timeline_end
        \\over at 3.50 s; the picture went back to the player
        \\
    );
    try expectEqual(@as(usize, 0), painter.taken);
    try fixture.says(&.{ "strip", "intro", "1", "--size", "64x36" }, null, 0,
        \\timelines/intro.timeline.json: 3.5 s: 2 shots
        \\1: 1.00 s, the shot at 0.00 s from 1.5, 1.3, 2.1; in it Gate middle (51 % tall)
        \\heard:
        \\  0.02 s intro: event timeline_start
        \\  3.50 s intro: event timeline_end
        \\over at 3.50 s; the picture went back to the player
        \\.zigame/timelines/intro.png (72x44)
        \\
    );
    try expectEqual(@as(usize, 1), painter.taken);
}

test "what it can't do it says, with an exit code a script can read" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.says(&.{ "show", "intro" }, null, 1, "zigame: there is no timelines/intro.timeline.json: the project has no time lines yet\n");
    try fixture.says(&.{ "set", "intro", "length", "4", "bars" }, null, 2, "zigame: set takes a path and a value for each change; \"bars\" has none\n");
    try fixture.says(&.{ "strip", "intro", "one" }, null, 2, "zigame: \"one\" is not a moment in seconds\n");
    try fixture.says(&.{ "show", "intro", "--from", "x" }, null, 2, "zigame: --from is the number of a row, not \"x\"\n");
    try fixture.says(&.{ "rm", "intro", "keys[0]", "--json" }, null, 1, "{\"refused\":\"keys[0]: the file has no keys\",\"path\":\"\",\"text\":\"\",\"picture\":\"\",\"width\":0,\"height\":0}\n");
}
