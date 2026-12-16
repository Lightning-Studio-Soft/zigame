//! **`ask_person` through the MCP handler** (`ops/ask_ops.zig`):
//! the agent's questions reach the interactive host as
//! the question card's own input, the call answers with the person's choices,
//! a host with nobody at a card says so in a sentence, a read-only turn may
//! ask, and nothing about it is a permission — it is on the default allowlist
//! and never remembered by "Always allow".
const std = @import("std");
const tools = @import("tools.zig");
const api = @import("../ops/api.zig");
const ask_ops = @import("../ops/ask_ops.zig");
const agent_api = @import("../agent/api.zig");
const codex = @import("../agent/codex.zig");
const permissions = @import("../project/permissions.zig");
const StubOps = @import("stub_ops.zig").StubOps;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const questions_json =
    \\{"questions":[
    \\ {"question":"How long should the game be?","header":"Scope","options":[
    \\   {"label":"Three short levels","description":"About five minutes, with a level select","recommended":true},
    \\   {"label":"One level","description":"A single two-minute run"}]},
    \\ {"question":"Where should the art come from?","header":"Assets","options":[
    \\   {"label":"Made for this game","description":"Models made in Blender, sounds synthesised"},
    \\   {"label":"A free CC0 kit","description":"Kenney, Quaternius or KayKit"},
    \\   {"label":"A mix"}]}]}
;

/// The editor's approve bridge, played: records what it was handed and
/// answers as the person's click on the card would.
const FakeCard = struct {
    tool_name: [64]u8 = undefined,
    tool_name_len: usize = 0,
    input: std.ArrayList(u8) = .empty,
    calls: u32 = 0,
    /// What the bridge answers.
    reply: []const u8,

    fn handler(self: *FakeCard) tools.ApproveHandler {
        return .{ .ctx = self, .call = call };
    }

    fn call(ctx: *anyopaque, arena: std.mem.Allocator, request: tools.ApprovalRequest) error{OutOfMemory}![]u8 {
        const self: *FakeCard = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        self.tool_name_len = @min(request.tool_name.len, self.tool_name.len);
        @memcpy(self.tool_name[0..self.tool_name_len], request.tool_name[0..self.tool_name_len]);
        self.input.clearRetainingCapacity();
        try self.input.appendSlice(allocator, request.input_json);
        return arena.dupe(u8, self.reply);
    }

    fn deinit(self: *FakeCard) void {
        self.input.deinit(allocator);
    }
};

const Called = struct {
    text: []const u8,
    is_error: bool,
};

fn callAsk(stub: *StubOps, arena: std.mem.Allocator, approve: ?tools.ApproveHandler, gate: ?tools.ToolGate, arguments_json: []const u8, problem: *[]const u8) !Called {
    const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{});
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    try tools.call(.{ .arena = arena, .io = std.testing.io, .ops = stub.ops(), .approve = approve, .gate = gate }, ask_ops.tool_name, arguments.object, &out, problem);
    const reply = try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{});
    const is_error = if (reply.object.get("isError")) |flag| flag.bool else false;
    return .{ .text = reply.object.get("content").?.array.items[0].object.get("text").?.string, .is_error = is_error };
}

test "ask_person puts the questions on the question card and answers with the person's choices" {
    const stub = try StubOps.create(allocator, std.testing.io);
    defer stub.destroy();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var card: FakeCard = .{ .reply =
        \\{"behavior":"allow","updatedInput":{"questions":[],"answers":{"How long should the game be?":"Three short levels (Recommended)","Where should the art come from?":"A mix — in their own words: a fox I can recognise"}}}
    };
    defer card.deinit();
    var problem: []const u8 = "";
    const called = try callAsk(stub, arena, card.handler(), null, questions_json, &problem);

    // The bridge was handed the card's own question — the shape Claude Code's
    // AskUserQuestion has, so the editor draws the same card for both CLIs.
    try expectEqual(@as(u32, 1), card.calls);
    try expectEqualStrings(ask_ops.card_tool_name, card.tool_name[0..card.tool_name_len]);
    const input = try std.json.parseFromSliceLeaky(std.json.Value, arena, card.input.items, .{});
    const asked = input.object.get("questions").?.array.items;
    try expectEqual(@as(usize, 2), asked.len);
    try expectEqualStrings("Three short levels (Recommended)", asked[0].object.get("options").?.array.items[0].object.get("label").?.string);

    // The person's choices, in words the agent acts on.
    try expect(!called.is_error);
    try expect(std.mem.indexOf(u8, called.text, "[Scope] How long should the game be? -> Three short levels") != null);
    try expect(std.mem.indexOf(u8, called.text, "[Assets] Where should the art come from? -> A mix; in their own words: \"a fox I can recognise\"") != null);
    try expect(std.mem.indexOf(u8, called.text, "DESIGN.md") != null);
}

test "with nobody at a card, ask_person says so in a sentence, and questions the card cannot show are refused" {
    const stub = try StubOps.create(allocator, std.testing.io);
    defer stub.destroy();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // `zigame mcp` and the stub have no interactive host.
    var problem: []const u8 = "";
    const nobody = try callAsk(stub, arena, null, null, questions_json, &problem);
    try expect(!nobody.is_error);
    try expectEqualStrings(ask_ops.no_person_text, nobody.text);

    // A question the card cannot show never reaches it.
    var card: FakeCard = .{ .reply = "{\"behavior\":\"allow\"}" };
    defer card.deinit();
    const one_option = "{\"questions\":[{\"question\":\"Ready?\",\"options\":[{\"label\":\"Yes\"}]}]}";
    try std.testing.expectError(error.InvalidParams, callAsk(stub, arena, card.handler(), null, one_option, &problem));
    try expect(std.mem.indexOf(u8, problem, "needs 2 to 4 options") != null);
    try expectEqual(@as(u32, 0), card.calls);

    // A card that timed out is said plainly, never taken for an answer.
    var late: FakeCard = .{ .reply = "{\"behavior\":\"deny\",\"message\":\"no answer from the editor within 10 minutes\"}" };
    defer late.deinit();
    const unanswered = try callAsk(stub, arena, late.handler(), null, questions_json, &problem);
    try expect(std.mem.indexOf(u8, unanswered.text, "did not answer (no answer from the editor within 10 minutes)") != null);
}

/// The editor's gate during a read-only turn (Explain, or a plan before its
/// Approve): every tool that changes something is refused.
const ReadOnlyGate = struct {
    fn refuses(ctx: *anyopaque, name: []const u8) bool {
        _ = ctx;
        return tools.mutates(name);
    }
};

test "a read-only turn may ask: the gate lets ask_person through, and it changes nothing" {
    const stub = try StubOps.create(allocator, std.testing.io);
    defer stub.destroy();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var gate_state: u8 = 0;
    const gate: tools.ToolGate = .{ .ctx = &gate_state, .refuses = ReadOnlyGate.refuses };
    try expect(!tools.mutates(ask_ops.tool_name));
    var card: FakeCard = .{ .reply = "{\"behavior\":\"allow\",\"updatedInput\":{\"answers\":{\"How long should the game be?\":\"One level\",\"Where should the art come from?\":\"A free CC0 kit\"}}}" };
    defer card.deinit();
    var problem: []const u8 = "";
    const called = try callAsk(stub, arena, card.handler(), gate, questions_json, &problem);
    try expect(!called.is_error);
    try expectEqual(@as(u32, 1), card.calls);
    try expect(std.mem.indexOf(u8, called.text, "-> One level") != null);
}

test "asking is never a permission: on the default allowlist for both CLIs, never remembered by Always allow" {
    // No approval card in front of a question card.
    var listed = false;
    for (agent_api.engine_tool_names) |name| {
        if (std.mem.eql(u8, name, ask_ops.tool_name)) listed = true;
    }
    try expect(listed);
    var claude_listed = false;
    for (agent_api.default_allowed_tools) |name| {
        if (std.mem.eql(u8, name, "mcp__zigame__" ++ ask_ops.tool_name)) claude_listed = true;
    }
    try expect(claude_listed);
    // Codex is told per tool what runs without asking.
    try expect(std.mem.indexOf(u8, codex.mcp_tools_override, ask_ops.tool_name ++ " = {approval_mode = \"approve\"}") != null);
    // The row: read-only, no person-only flag (that would put a card first).
    const row = for (api.tools) |tool| {
        if (std.mem.eql(u8, tool.name, ask_ops.tool_name)) break tool;
    } else return error.NoRow;
    try expect(!row.mutates);
    try expect(!row.requires_user_interaction);
    // "Always allow" never applies, by any name a CLI gives it.
    try expect(!permissions.isRememberable(permissions.Key.of(ask_ops.tool_name)));
    try expect(!permissions.isRememberable(permissions.Key.of("mcp__zigame__" ++ ask_ops.tool_name)));
    try expect(!permissions.isRememberable(permissions.Key.of("zigame__" ++ ask_ops.tool_name)));
}

test "ask_person's description reaches the agent with the card as it is: Other… on every question, the choices past four named in the question, asked first" {
    // Fox run 5 (2026-10-18): the art style offered three of the eight looks
    // and nothing said the rest exist, while the description still promised
    // one box for the person's words under the last question.
    const row = for (api.tools) |tool| {
        if (std.mem.eql(u8, tool.name, ask_ops.tool_name)) break tool;
    } else return error.NoRow;
    for ([_][]const u8{
        "Other…", // every question's own box (the card's label)
        "name the rest in the question", // more choices than four options hold
        "first", // a new game's first engine call
    }) |needle| {
        if (std.mem.indexOf(u8, row.description, needle) == null) {
            std.debug.print("ask_person's description does not say \"{s}\":\n{s}\n", .{ needle, row.description });
            return error.DescriptionMissing;
        }
    }
    try expect(std.mem.indexOf(u8, row.description, "always adds a box") == null);
}

test "ask_person's schema states every length the handler refuses past, so the agent never sends a question it will be told off for" {
    // The first-hour walk (2026-12-05, F13): a 340-byte question came back
    // refused, and the person saw a red failed row and "1 errors" — the
    // schema had said nothing about a limit the handler enforces.
    const row = for (api.tools) |tool| {
        if (std.mem.eql(u8, tool.name, ask_ops.tool_name)) break tool;
    } else return error.NoRow;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, row.input_schema, .{});
    defer parsed.deinit();
    const question = parsed.value.object.get("properties").?.object.get("questions").?.object.get("items").?.object;
    const fields = question.get("properties").?.object;
    const option = fields.get("options").?.object.get("items").?.object.get("properties").?.object;
    for ([_]struct { field: std.json.ObjectMap, name: []const u8, limit: usize }{
        .{ .field = fields, .name = "question", .limit = ask_ops.max_question_bytes },
        .{ .field = fields, .name = "header", .limit = ask_ops.max_header_bytes },
        .{ .field = option, .name = "label", .limit = ask_ops.max_label_bytes },
        .{ .field = option, .name = "description", .limit = ask_ops.max_description_bytes },
    }) |case| {
        const property = case.field.get(case.name).?.object;
        const stated = property.get("maxLength") orelse {
            std.debug.print("ask_person's \"{s}\" has no maxLength; the handler refuses past {d} bytes\n", .{ case.name, case.limit });
            return error.LimitNotStated;
        };
        try expectEqual(@as(i64, @intCast(case.limit)), stated.integer);
        // …and its description says it in words, for a CLI that drops the keyword.
        var words_buffer: [32]u8 = undefined;
        const words = try std.fmt.bufPrint(&words_buffer, "{d}", .{case.limit});
        const description = property.get("description").?.string;
        if (std.mem.indexOf(u8, description, words) == null) {
            std.debug.print("ask_person's \"{s}\" description does not say {s}: {s}\n", .{ case.name, words, description });
            return error.LimitNotSaid;
        }
    }
}
