const std = @import("std");
const zlua = @import("zlua");
const lua_json = @import("lua_json.zig");
const test_support = @import("test_support.zig");

const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

/// Run `source` (an expression) in the harness's state and turn its value into JSON.
fn jsonOf(harness: *test_support.Harness, source: []const u8, refusal: *lua_json.Refusal) ![]u8 {
    const lua = harness.runtime.lua;
    const top = lua.getTop();
    defer lua.setTop(top);
    var buffer: [512]u8 = undefined;
    const chunk = try std.fmt.bufPrint(&buffer, "return {s}", .{source});
    try lua.loadBuffer(chunk, "=test", .text);
    // The scripts' own environment, where `zigame` lives.
    harness.runtime.pushRef(harness.runtime.base_ref);
    _ = try lua.setUpvalue(-2, 1);
    try lua.protectedCall(.{ .args = 0, .results = 1 });
    return lua_json.stringify(allocator, lua, -1, harness.runtime.entity_meta_ref, refusal);
}

test "Lua values become JSON: arrays, sorted objects, numbers, strings, nil" {
    var harness: test_support.Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    var refusal: lua_json.Refusal = .{};
    const cases = [_][2][]const u8{
        .{ "nil", "null" },
        .{ "true", "true" },
        .{ "42", "42" },
        .{ "2.5", "2.5" },
        .{ "'hi'", "\"hi\"" },
        .{ "{ 1, 2, 3 }", "[1,2,3]" },
        .{ "{ b = 1, a = { x = true }, [3] = 'three' }", "{\"3\":\"three\",\"a\":{\"x\":true},\"b\":1}" },
        .{ "{}", "{}" },
        .{ "{ 1, nil, 3 }", "{\"1\":1,\"3\":3}" },
        .{ "{ spawned = { 'a', 'b' }, count = 2 }", "{\"count\":2,\"spawned\":[\"a\",\"b\"]}" },
    };
    for (cases) |case| {
        const text = try jsonOf(&harness, case[0], &refusal);
        defer allocator.free(text);
        expectEqualStrings(case[1], text) catch |err| {
            std.debug.print("lua: {s}\n", .{case[0]});
            return err;
        };
    }
}

test "an entity handle is its id, and a table with a hostile metatable runs nothing" {
    var harness: test_support.Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    const player = try harness.world.createNamedEntity("Player");
    var refusal: lua_json.Refusal = .{};
    const handle = try jsonOf(&harness, "zigame.world.find('Player')", &refusal);
    defer allocator.free(handle);
    var expected: [16]u8 = undefined;
    try expectEqualStrings(try std.fmt.bufPrint(&expected, "{d}", .{player}), handle);

    const hostile = try jsonOf(&harness, "setmetatable({ a = 1 }, { __index = function() error('ran') end, __pairs = function() error('ran') end })", &refusal);
    defer allocator.free(hostile);
    try expectEqualStrings("{\"a\":1}", hostile);
}

test "what has no JSON spelling is refused with the reason" {
    var harness: test_support.Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    const refused = [_][2][]const u8{
        .{ "function() end", "function" },
        .{ "0/0", "not finite" },
        .{ "{ [1.5] = 1 }", "fractional" },
        .{ "string.char(255)", "UTF-8" },
        .{ "(function() local t = {} t.self = t return t end)()", "deep" },
    };
    for (refused) |case| {
        var refusal: lua_json.Refusal = .{};
        try std.testing.expectError(error.Refused, jsonOf(&harness, case[0], &refusal));
        expect(std.mem.indexOf(u8, refusal.message(), case[1]) != null) catch |err| {
            std.debug.print("{s}: {s}\n", .{ case[0], refusal.message() });
            return err;
        };
    }
}

test "JSON becomes a Lua table the handler can read, and a refused build is words" {
    var harness: test_support.Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    const lua = harness.runtime.lua;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"count\":3,\"kind\":\"slime\",\"at\":[1,2.5,null],\"flags\":{\"boss\":true},\"skip\":null}", .{});
    defer parsed.deinit();
    var refusal: lua_json.Refusal = .{};
    const top = lua.getTop();
    defer lua.setTop(top);
    try lua_json.pushProtected(lua, &parsed.value, &refusal);
    // Round trip it back: the same object, minus the null.
    const text = try lua_json.stringify(allocator, lua, -1, zlua.no_ref, &refusal);
    defer allocator.free(text);
    try expectEqualStrings("{\"at\":[1,2.5],\"count\":3,\"flags\":{\"boss\":true},\"kind\":\"slime\"}", text);
}
