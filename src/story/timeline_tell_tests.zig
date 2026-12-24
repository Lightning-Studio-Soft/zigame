//! Tests for a time line in words (`timeline_tell.zig`).
const std = @import("std");
const testing = std.testing;
const file_mod = @import("timeline_file.zig");
const plan_mod = @import("timeline_plan.zig");
const story_json = @import("story_json.zig");
const timeline_tell = @import("timeline_tell.zig");

const look =
    \\{ "length": 12, "bars": 2.39,
    \\  "lines": [ { "at": 3.5, "for": 2, "who": "Gatekeeper", "text": "Nobody goes through." } ],
    \\  "fades": [ { "at": 5.5, "for": 0.5, "from": 0, "to": 0.7 }, { "at": 0, "from": 1, "to": 0 } ],
    \\  "shots": [ { "at": 6, "name": "close", "frame": ["Guard"], "blend": 1 }, { "at": 0, "position": [4, 5, 11] } ],
    \\  "keys": [ { "at": 2, "entity": "Gate", "field": "Transform.position", "value": [0, 0, 0], "ease": "linear" },
    \\            { "at": 4, "entity": "Gate", "field": "Transform.position", "value": [0, 3, 0], "ease": "linear" } ],
    \\  "sounds": [ { "at": 2, "sound": "sounds/gate.wav" } ] }
;

const Read = struct {
    written: std.json.Value,
    file: file_mod.File,
    plan: *plan_mod.Plan,

    fn init(arena: std.mem.Allocator, text: []const u8) !Read {
        var diag: story_json.Diag = .{};
        const written = try story_json.parseText(arena, text, file_mod.max_bytes, &diag);
        const file = try file_mod.parse(arena, text, &diag);
        const loader: plan_mod.Loader = .{ .ctx = undefined, .load = nothing };
        return .{ .written = written, .file = file, .plan = try plan_mod.build(arena, loader, "timelines/look.timeline.json", &file, &diag) };
    }

    fn nothing(_: *anyopaque, _: []const u8, _: *plan_mod.Diag) plan_mod.Error!*const file_mod.File {
        return error.InvalidField;
    }
};

test "the rows of every list in the order of time, by the names a change takes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const read: Read = try .init(arena, look);
    var out: std.Io.Writer.Allocating = .init(arena);
    try timeline_tell.summary(&out.writer, &read.file, read.plan.length);
    try testing.expectEqualStrings("12 s, bars 2.39: 2 shots, 2 keys, 1 sound, 1 line, 2 fades", out.written());

    out.clearRetainingCapacity();
    const all = try timeline_tell.rows(arena, &out.writer, &read.written.object, .{});
    try testing.expectEqual(timeline_tell.Written{ .all = 8, .done = 8 }, all);
    try testing.expectEqualStrings(
        \\shots[1] { "at": 0, "position": [4, 5, 11] }
        \\fades[1] { "at": 0, "from": 1, "to": 0 }
        \\keys[0] { "at": 2, "entity": "Gate", "field": "Transform.position", "value": [0, 0, 0], "ease": "linear" }
        \\sounds[0] { "at": 2, "sound": "sounds/gate.wav" }
        \\lines[0] { "at": 3.5, "for": 2, "who": "Gatekeeper", "text": "Nobody goes through." }
        \\keys[1] { "at": 4, "entity": "Gate", "field": "Transform.position", "value": [0, 3, 0], "ease": "linear" }
        \\fades[0] { "at": 5.5, "for": 0.5, "from": 0, "to": 0.7 }
        \\shots[0] { "at": 6, "name": "close", "frame": ["Guard"], "blend": 1 }
        \\
    , out.written());

    // One list; from a row on; and only so much of it.
    out.clearRetainingCapacity();
    try testing.expectEqual(timeline_tell.Written{ .all = 2, .done = 2 }, try timeline_tell.rows(arena, &out.writer, &read.written.object, .{ .list = "keys", .from = 1 }));
    try testing.expect(std.mem.startsWith(u8, out.written(), "keys[1]"));
    try testing.expectEqual(timeline_tell.Written{ .all = 8, .done = 3 }, try timeline_tell.rows(arena, &out.writer, &read.written.object, .{ .from = 1, .budget = 60 }));
    try testing.expectEqual(timeline_tell.Written{ .all = 8, .done = 8 }, try timeline_tell.rows(arena, &out.writer, &read.written.object, .{ .from = 99 }));
}

test "a moment says what is on: the shot, the words, the sound, and what each key holds" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const read: Read = try .init(arena, look);
    const cases = [_]struct { f64, []const u8 }{
        .{
            3.5,
            \\At 3.5 s of 12:
            \\  shots[1] is the picture, from 0 to 6 s
            \\  Gate Transform.position = [0, 2.25, 0]
            \\  lines[0] { "at": 3.5, "for": 2, "who": "Gatekeeper", "text": "Nobody goes through." }
            \\
        },
        .{
            6.5,
            \\At 6.5 s of 12:
            \\  shots[0] "close" is the picture, gliding over from shots[1], from 6 to 12 s
            \\  Gate Transform.position = [0, 3, 0]
            \\  the picture is 70 % covered
            \\
        },
        .{
            2.25,
            \\At 2.25 s of 12:
            \\  shots[1] is the picture, from 0 to 6 s
            \\  Gate Transform.position = [0, 0.375, 0]
            \\  sounds[0] { "at": 2, "sound": "sounds/gate.wav" }
            \\
        },
    };
    for (cases) |case| {
        var out: std.Io.Writer.Allocating = .init(arena);
        try timeline_tell.moment(arena, &out.writer, &read.written.object, &read.file, read.plan, case[0]);
        try testing.expectEqualStrings(case[1], out.written());
    }
    const empty: Read = try .init(arena, "{ \"length\": 2, \"events\": [ { \"at\": 1, \"event\": \"open\" } ] }");
    var out: std.Io.Writer.Allocating = .init(arena);
    try timeline_tell.moment(arena, &out.writer, &empty.written.object, &empty.file, empty.plan, 9);
    try testing.expectEqualStrings("At 2 s of 2:\n  nothing is on\n", out.written());
}
