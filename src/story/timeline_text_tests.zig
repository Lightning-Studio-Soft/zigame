//! Tests for how a time line is written back to its file (`timeline_text.zig`).
const std = @import("std");
const testing = std.testing;
const file_mod = @import("timeline_file.zig");
const story_json = @import("story_json.zig");
const timeline_text = @import("timeline_text.zig");

const Value = std.json.Value;

fn written(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var diag: story_json.Diag = .{};
    const value = try story_json.parseText(arena, text, file_mod.max_bytes, &diag);
    var out: std.Io.Writer.Allocating = .init(arena);
    try timeline_text.write(&out.writer, &value.object);
    return out.written();
}

fn line(arena: std.mem.Allocator, value: Value) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try timeline_text.writeInline(&out.writer, value);
    return out.written();
}

test "a file is a line a row, in the order of the format, and is written the same again" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try written(arena,
        \\{"keys":[{"entity":"Gate","at":1.50,"field":"Transform.position","value":[0,3.25,1e2]},{"at":2,"entity":"Gate","field":"Transform.position","value":[0,0,0],"ease":"in_out"}],
        \\ "bars":2.39,"shots":[],"hud":true,"length":12.0,"note":"The \"yard\",\nat dusk"}
    );
    try testing.expectEqualStrings(
        \\{
        \\  "note": "The \"yard\",\nat dusk",
        \\  "length": 12,
        \\  "bars": 2.39,
        \\  "hud": true,
        \\  "shots": [],
        \\  "keys": [
        \\    { "entity": "Gate", "at": 1.5, "field": "Transform.position", "value": [0, 3.25, 100] },
        \\    { "at": 2, "entity": "Gate", "field": "Transform.position", "value": [0, 0, 0], "ease": "in_out" }
        \\  ]
        \\}
        \\
    , text);
    try testing.expectEqualStrings(text, try written(arena, text));
    try testing.expectEqualStrings("{}\n", try written(arena, "{}"));
}

test "a row of the engine's own is written with what it says beside the defaults, and reads as itself" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const shot: file_mod.Shot = .{ .at = 4, .frame = &.{ "Guard", "Hero" }, .size = .wide, .position = .{ 0, 1.23456, -0.1 }, .fov = 35, .focus = "Guard", .blur = 0.6 };
    const value = try timeline_text.valueOf(arena, file_mod.Shot, &shot);
    try testing.expectEqualStrings(
        \\{ "at": 4, "position": [0, 1.235, -0.1], "frame": ["Guard", "Hero"], "size": "wide", "fov": 35, "focus": "Guard", "blur": 0.6 }
    , try line(arena, value));
    var diag: story_json.Diag = .{};
    var reader: story_json.Reader = .{ .arena = arena, .diag = &diag };
    const back = try reader.readValue(file_mod.Shot, value, null);
    try testing.expectEqualDeep(shot.frame, back.frame);
    try testing.expectEqual(shot.blur, back.blur);
    try testing.expectEqualStrings("{ \"at\": 0 }", try line(arena, try timeline_text.valueOf(arena, file_mod.Shot, &.{})));

    // What a key holds, whatever kind it is.
    const kinds = [_]struct { file_mod.KeyValue, []const u8 }{
        .{ .{ .number = 0.5 }, "0.5" },
        .{ .{ .flag = true }, "true" },
        .{ .{ .text = "idle" }, "\"idle\"" },
        .{ .{ .lanes = .{ .values = .{ 1, 2.5, 0, 9 }, .count = 3 } }, "[1, 2.5, 0]" },
        // A fog is this thick, and a thousandth would say nothing of it.
        .{ .{ .number = 0.0014 }, "0.0014" },
        .{ .{ .number = @as(f32, 0.0014) }, "0.0014" },
        .{ .{ .lanes = .{ .values = .{ 0.00125, 4, -2.1, 0 }, .count = 3 } }, "[0.00125, 4, -2.1]" },
        .{ .{ .number = -0.03333333 }, "-0.0333333" },
        .{ .{ .number = 99.99999999 }, "100" },
        .{ .{ .number = 1234.5674 }, "1234.567" },
        .{ .{ .number = 1e-320 }, "0" },
        .{ .{ .number = 0 }, "0" },
    };
    for (kinds) |kind| {
        const key: file_mod.Key = .{ .at = 1, .entity = "Gate", .field = "Light.intensity", .value = kind[0] };
        const row = try timeline_text.valueOf(arena, file_mod.Key, &key);
        try testing.expectEqualStrings(kind[1], try line(arena, row.object.get("value").?));
        _ = try reader.readValue(file_mod.Key, row, null);
    }
}
