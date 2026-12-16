const std = @import("std");
const jsonrpc = @import("jsonrpc.zig");

fn parseOne(arena: std.mem.Allocator, body: []const u8) !jsonrpc.Incoming {
    const parsed = try jsonrpc.parse(arena, body);
    try std.testing.expect(!parsed.is_batch);
    try std.testing.expectEqual(1, parsed.items.len);
    return parsed.items[0];
}

test "a request with an integer id parses into a message with that id" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const item = try parseOne(arena_state.allocator(), "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"ping\",\"params\":{}}");
    try std.testing.expectEqualStrings("ping", item.message.method);
    try std.testing.expectEqual(7, item.message.id.?.integer);
    try std.testing.expect(item.message.params.? == .object);
}

test "a string id is kept verbatim and a missing id makes a notification" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const with_string = try parseOne(arena, "{\"jsonrpc\":\"2.0\",\"id\":\"req-1\",\"method\":\"ping\"}");
    try std.testing.expectEqualStrings("req-1", with_string.message.id.?.string);
    const notification = try parseOne(arena, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
    try std.testing.expect(notification.message.id == null);
    try std.testing.expect(notification.message.params == null);
}

test "a JSON array is a batch with one item per member" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const parsed = try jsonrpc.parse(arena_state.allocator(), "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"a\"},{\"jsonrpc\":\"2.0\",\"method\":\"b\"}]");
    try std.testing.expect(parsed.is_batch);
    try std.testing.expectEqual(2, parsed.items.len);
    try std.testing.expectEqualStrings("a", parsed.items[0].message.method);
    try std.testing.expect(parsed.items[1].message.id == null);
}

test "malformed members are classified invalid with the id echoed when readable" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { body: []const u8, id: jsonrpc.Id }{
        .{ .body = "42", .id = .null },
        .{ .body = "{\"jsonrpc\":\"1.0\",\"id\":3,\"method\":\"ping\"}", .id = .{ .integer = 3 } },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":\"x\"}", .id = .{ .string = "x" } },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":5}", .id = .{ .integer = 4 } },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"ping\"}", .id = .null },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"ping\"}", .id = .null },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"ping\",\"params\":\"no\"}", .id = .{ .integer = 6 } },
        .{ .body = "[]", .id = .null },
    };
    for (cases) |case| {
        const item = try parseOne(arena, case.body);
        try std.testing.expect(item == .invalid);
        switch (case.id) {
            .null => try std.testing.expect(item.invalid.id == .null),
            .integer => |expected| try std.testing.expectEqual(expected, item.invalid.id.integer),
            .string => |expected| try std.testing.expectEqualStrings(expected, item.invalid.id.string),
        }
    }
}

test "a JSON-RPC response object is accepted and ignored" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const item = try parseOne(arena_state.allocator(), "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{}}");
    try std.testing.expect(item == .response);
}

test "a body that is not JSON is a parse error" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectError(error.ParseError, jsonrpc.parse(arena_state.allocator(), "{not json"));
}

test "error and result responses render the JSON-RPC 2.0 envelope" {
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    var out: std.json.Stringify = .{ .writer = &writer };
    try jsonrpc.writeError(&out, .{ .integer = 7 }, .method_not_found, "Method not found: x", null);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-32601,\"message\":\"Method not found: x\"}}",
        writer.buffered(),
    );

    var data_writer: std.Io.Writer = .fixed(&buffer);
    var data_out: std.json.Stringify = .{ .writer = &data_writer };
    try jsonrpc.writeError(&data_out, .null, .resource_not_found, "Resource not found", "{\"uri\":\"x://y\"}");
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32002,\"message\":\"Resource not found\",\"data\":{\"uri\":\"x://y\"}}}",
        data_writer.buffered(),
    );

    var result_writer: std.Io.Writer = .fixed(&buffer);
    var result_out: std.json.Stringify = .{ .writer = &result_writer };
    try jsonrpc.beginResult(&result_out, .{ .string = "a" });
    try result_out.beginObject();
    try result_out.endObject();
    try jsonrpc.endResponse(&result_out);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"result\":{}}", result_writer.buffered());
}
