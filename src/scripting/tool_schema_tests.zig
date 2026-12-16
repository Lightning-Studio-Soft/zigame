const std = @import("std");
const tool_schema = @import("tool_schema.zig");

const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

const wave_schema =
    \\{"type":"object","properties":{
    \\  "count":{"type":"integer","minimum":1,"maximum":50,"description":"How many"},
    \\  "kind":{"type":"string","enum":["slime","bat"]},
    \\  "at":{"type":"array","items":{"type":"number"}},
    \\  "boss":{"type":"boolean"},
    \\  "name":{"type":"string","maxLength":8}
    \\},"required":["count"]}
;

fn parse(text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, text, .{});
}

fn problemWith(schema_text: []const u8, arguments_text: []const u8) !?[]const u8 {
    const schema = try parse(schema_text);
    defer schema.deinit();
    const arguments = try parse(arguments_text);
    defer arguments.deinit();
    var words: tool_schema.Words = .{};
    try expect(tool_schema.check(schema.value, &words));
    if (tool_schema.validate(schema.value, arguments.value, &words)) return null;
    return try allocator.dupe(u8, words.message());
}

fn expectProblem(arguments_text: []const u8, needle: []const u8) !void {
    const problem = (try problemWith(wave_schema, arguments_text)) orelse {
        std.debug.print("expected a problem for {s}\n", .{arguments_text});
        return error.NoProblem;
    };
    defer allocator.free(problem);
    expect(std.mem.indexOf(u8, problem, needle) != null) catch |err| {
        std.debug.print("{s}: {s}\n", .{ arguments_text, problem });
        return err;
    };
}

test "arguments that fit the schema pass; each way of not fitting is named" {
    try expect((try problemWith(wave_schema, "{\"count\":3,\"kind\":\"bat\",\"at\":[1,2.5],\"boss\":true,\"name\":\"Gob\"}")) == null);
    try expect((try problemWith(wave_schema, "{\"count\":3.0}")) == null);
    try expectProblem("{}", "missing required argument \"count\"");
    try expectProblem("{\"count\":\"three\"}", "argument \"count\" must be a whole number");
    try expectProblem("{\"count\":2.5}", "argument \"count\" must be a whole number");
    try expectProblem("{\"count\":0}", "argument \"count\" must be at least 1");
    try expectProblem("{\"count\":51}", "at most 50");
    try expectProblem("{\"count\":1,\"kind\":\"dragon\"}", "must be one of \"slime\", \"bat\"");
    try expectProblem("{\"count\":1,\"at\":[1,\"x\"]}", "argument \"at[1]\" must be a number");
    try expectProblem("{\"count\":1,\"boss\":1}", "true or false");
    try expectProblem("{\"count\":1,\"name\":\"Longer than eight\"}", "at most 8 bytes");
    try expectProblem("{\"count\":1,\"cuont\":2}", "unknown argument \"cuont\"");
    try expectProblem("[1]", "the arguments must be one JSON object");
}

test "a misspelt required argument is named as the typo it is, and a null one is missing" {
    // Found through `zigame tool . spawn_wave '{"cuont":2}'`, which answered
    // "missing required argument" and never named the typo.
    try expectProblem("{\"cuont\":2}", "unknown argument \"cuont\" (this tool takes");
    // A JSON null is an absent argument (docs/SCRIPTING.md -> "Project tools"),
    // so it cannot satisfy `required`: the handler would see nil.
    try expectProblem("{\"count\":null}", "missing required argument \"count\"");
}

test "a schema with a keyword the engine would not enforce is refused at registration" {
    const cases = [_][2][]const u8{
        .{ "{\"type\":\"array\"}", "the root's type is \"object\"" },
        .{ "{\"properties\":{\"x\":{\"type\":\"string\",\"pattern\":\"^a\"}}}", "\"pattern\" is not a keyword" },
        .{ "{\"properties\":{\"x\":{\"type\":\"thing\"}}}", "type \"thing\"" },
        .{ "{\"properties\":{\"x\":{\"description\":\"no type\"}}}", "needs a \"type\"" },
        .{ "{\"properties\":{\"x\":{\"type\":\"string\",\"minimum\":1}}}", "\"minimum\" is for a number" },
        .{ "{\"properties\":{\"x\":{\"type\":\"string\",\"enum\":[1]}}}", "every \"enum\" value must be a string" },
        .{ "{\"properties\":{},\"required\":[\"x\"]}", "\"x\" is required but not in \"properties\"" },
        .{ "[1]", "must be a table" },
    };
    for (cases) |case| {
        const schema = try parse(case[0]);
        defer schema.deinit();
        var words: tool_schema.Words = .{};
        try expect(!tool_schema.check(schema.value, &words));
        expect(std.mem.indexOf(u8, words.message(), case[1]) != null) catch |err| {
            std.debug.print("{s}: {s}\n", .{ case[0], words.message() });
            return err;
        };
    }
    // No schema at all is a tool that takes no arguments.
    var words: tool_schema.Words = .{};
    try expect(tool_schema.check(null, &words));
    const empty = try parse("{}");
    defer empty.deinit();
    try expect(tool_schema.validate(null, empty.value, &words));
    const extra = try parse("{\"x\":1}");
    defer extra.deinit();
    try expect(!tool_schema.validate(null, extra.value, &words));
    try expect(std.mem.indexOf(u8, words.message(), "no arguments") != null);
}

test "the rendered schema is an MCP inputSchema: object type, additionalProperties spelled" {
    const schema = try parse("{\"properties\":{\"count\":{\"type\":\"integer\",\"minimum\":1}},\"required\":[\"count\"]}");
    defer schema.deinit();
    const text = try tool_schema.render(allocator, schema.value);
    defer allocator.free(text);
    try expectEqualStrings("{\"type\":\"object\",\"properties\":{\"count\":{\"type\":\"integer\",\"minimum\":1}},\"required\":[\"count\"],\"additionalProperties\":false}", text);
    const none = try tool_schema.render(allocator, null);
    defer allocator.free(none);
    try expectEqualStrings("{\"type\":\"object\",\"properties\":{},\"additionalProperties\":false}", none);
}
