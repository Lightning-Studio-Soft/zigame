//! `schema_summary`: a field's line from its JSON Schema, and the filter.
const std = @import("std");
const summary = @import("schema_summary.zig");

const expect = std.testing.expect;

fn line(arena: std.mem.Allocator, field_json: []const u8) ![]const u8 {
    const field = try std.json.parseFromSliceLeaky(std.json.Value, arena, field_json, .{ .parse_numbers = false });
    return summary.fieldLine(arena, field);
}

test "a field's line says its kind, its default and what it does" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expect(std.mem.eql(u8, "number 0..1; default 0.5. How rough.", try line(arena, "{\"description\":\"How rough.\",\"type\":\"number\",\"minimum\":0,\"maximum\":1,\"default\":0.5}")));
    // An integer's bound that is only its type's is left out.
    try expect(std.mem.eql(u8, "integer >= 0; default 7", try line(arena, "{\"type\":\"integer\",\"minimum\":0,\"maximum\":4294967295,\"default\":7}")));
    try expect(std.mem.eql(u8, "text up to 47 chars; default \"\"", try line(arena, "{\"type\":\"string\",\"maxLength\":47,\"default\":\"\"}")));
    try expect(std.mem.eql(u8, "blend|cutout|opaque; default blend", try line(arena, "{\"type\":\"string\",\"enum\":[\"blend\",\"cutout\",\"opaque\"],\"default\":\"blend\"}")));
    try expect(std.mem.eql(u8, "[3-4 numbers]; default [1,1,1,1]", try line(arena, "{\"type\":\"array\",\"items\":{\"type\":\"number\"},\"minItems\":3,\"maxItems\":4,\"default\":[1,1,1,1]}")));
    try expect(std.mem.eql(u8, "entity id or null; default null", try line(arena, "{\"type\":[\"integer\",\"null\"],\"minimum\":0,\"maximum\":4294967294,\"default\":null}")));
    try expect(std.mem.eql(u8, "true|false; default false", try line(arena, "{\"type\":\"boolean\",\"default\":false}")));
    try expect(std.mem.eql(u8, "rows, at most 8. The path.", try line(arena, "{\"description\":\"The path.\",\"type\":\"array\",\"maxItems\":8,\"items\":{\"type\":\"object\",\"properties\":{}}}")));
}

test "a filter keeps the fields it names, a row table's rows with the table, and says what matched nothing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const schema = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"description":"Moves.","properties":{"speed":{"type":"number","default":2},
        \\"points":{"type":"array","maxItems":8,"items":{"type":"object","properties":{"position":{"type":"array","items":{"type":"number"},"minItems":3,"maxItems":3}}}}}}
    , .{ .parse_numbers = false });

    var document: std.Io.Writer.Allocating = .init(arena);
    var jws: std.json.Stringify = .{ .writer = &document.writer };
    var missing: std.ArrayList([]const u8) = .empty;
    try expect(3 == try summary.writeComponent(arena, &jws, schema, .{}, &missing));
    try expect(std.mem.indexOf(u8, document.written(), "\"about\":\"Moves.\"") != null);
    try expect(std.mem.indexOf(u8, document.written(), "\"points[].position\":\"[3 numbers]\"") != null);
    try expect(missing.items.len == 0);

    var narrow: std.Io.Writer.Allocating = .init(arena);
    var narrow_jws: std.json.Stringify = .{ .writer = &narrow.writer };
    try expect(2 == try summary.writeComponent(arena, &narrow_jws, schema, .{ .names = &.{ "points", "spede" } }, &missing));
    try expect(std.mem.indexOf(u8, narrow.written(), "\"speed\"") == null);
    try expect(std.mem.indexOf(u8, narrow.written(), "\"about\"") == null);
    try expect(missing.items.len == 1 and std.mem.eql(u8, missing.items[0], "spede"));
}
