//! `ask_ops`: the questions the card can show, the card's own shape, and the
//! person's answer read back — pure, in the fast core tier. The tool through
//! the MCP handler is `mcp/ask_person_tool_tests.zig`; the card in the chat
//! pane for a Codex session is `editor/ask_person_card_tests.zig`.
const std = @import("std");
const ask_ops = @import("ask_ops.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The journey's first questions.
const scope_and_style =
    \\[{"question":"How long should the game be?","header":"Scope","options":[
    \\   {"label":"Three short levels","description":"About five minutes, with a level select","recommended":true},
    \\   {"label":"One level","description":"A single two-minute run"}]},
    \\ {"question":"Which look?","header":"Art style","multi_select":true,"options":[
    \\   {"label":"Low-poly"},{"label":"Toon, with outlines"},{"label":"Pixel art"}]}]
;

fn parseText(arena: std.mem.Allocator, json: []const u8, problem: *[]const u8) ask_ops.ParseError![]const ask_ops.Question {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch return error.InvalidQuestions;
    return ask_ops.parse(arena, value, problem);
}

test "the journey's questions parse with their headers, the recommended first option and multi-select" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: []const u8 = "";
    const questions = try parseText(arena, scope_and_style, &problem);
    try expectEqual(@as(usize, 2), questions.len);
    try expectEqualStrings("Scope", questions[0].header);
    try expect(questions[0].options[0].recommended);
    try expect(!questions[0].multi_select);
    try expect(questions[1].multi_select);
    try expectEqualStrings("Toon, with outlines", questions[1].options[1].label);

    // A question without a header gets the card's own chip; Claude's
    // `multiSelect` spelling is understood too.
    const plain = try parseText(arena,
        \\[{"question":"Music?","multiSelect":true,"options":[{"label":"Calm"},{"label":"Upbeat"}]}]
    , &problem);
    try expectEqualStrings(ask_ops.default_header, plain[0].header);
    try expect(plain[0].multi_select);
}

test "questions the card cannot show are refused with a sentence naming the question and what it needs" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { json: []const u8, says: []const u8 }{
        .{ .json = "[]", .says = "ask 1 to 4 questions at a time; this call has 0" },
        .{ .json = "[{\"question\":\"a?\",\"options\":[{\"label\":\"x\"},{\"label\":\"y\"}]},{\"question\":\"b?\",\"options\":[{\"label\":\"x\"},{\"label\":\"y\"}]},{\"question\":\"c?\",\"options\":[{\"label\":\"x\"},{\"label\":\"y\"}]},{\"question\":\"d?\",\"options\":[{\"label\":\"x\"},{\"label\":\"y\"}]},{\"question\":\"e?\",\"options\":[{\"label\":\"x\"},{\"label\":\"y\"}]}]", .says = "this call has 5" },
        .{ .json = "{\"question\":\"a?\"}", .says = "\"questions\" must be an array" },
        .{ .json = "[{\"options\":[{\"label\":\"x\"},{\"label\":\"y\"}]}]", .says = "question 1 has no \"question\" text" },
        .{ .json = "[{\"question\":\"a?\",\"options\":[{\"label\":\"x\"}]}]", .says = "question 1 needs 2 to 4 options; it has 1" },
        .{ .json = "[{\"question\":\"a?\",\"options\":[{\"label\":\"1\"},{\"label\":\"2\"},{\"label\":\"3\"},{\"label\":\"4\"},{\"label\":\"5\"}]}]", .says = "it has 5" },
        .{ .json = "[{\"question\":\"a?\",\"options\":[{\"label\":\"x\"},{\"label\":\"y\",\"recommended\":true}]}]", .says = "only the first option may be recommended" },
        .{ .json = "[{\"question\":\"a?\",\"header\":\"Art direction!\",\"options\":[{\"label\":\"x\"},{\"label\":\"y\"}]}]", .says = "the card's chip holds 12" },
        .{ .json = "[{\"question\":\"a?\",\"options\":[{\"label\":\"x\"},{\"label\":\"x\"}]}]", .says = "options 1 and 2 have the same label" },
        .{ .json = "[{\"question\":\"a?\",\"options\":[{\"label\":\"x\"},{\"label\":\"y\"}]},{\"question\":\"a?\",\"options\":[{\"label\":\"x\"},{\"label\":\"y\"}]}]", .says = "questions 1 and 2 ask the same thing" },
        .{ .json = "[{\"question\":\"a?\",\"options\":[{\"label\":\"x\"},{\"description\":\"no label\"}]}]", .says = "question 1, option 2 has no \"label\"" },
        .{ .json = "[{\"question\":\"a?\",\"options\":[{\"label\":\"x\"},{\"label\":\"two\\nlines\"}]}]", .says = "must be one short line" },
        .{ .json = "[{\"question\":\"a?\",\"multi_select\":\"yes\",\"options\":[{\"label\":\"x\"},{\"label\":\"y\"}]}]", .says = "\"multi_select\" must be true or false" },
    };
    for (cases) |case| {
        var problem: []const u8 = "";
        if (parseText(arena, case.json, &problem)) |_| {
            std.debug.print("accepted: {s}\n", .{case.json});
            return error.TestExpectedRefusal;
        } else |err| try expectEqual(error.InvalidQuestions, err);
        if (std.mem.indexOf(u8, problem, case.says) == null) {
            std.debug.print("refusal \"{s}\" does not say \"{s}\"\n", .{ problem, case.says });
            return error.TestExpectedSentence;
        }
    }
    var problem: []const u8 = "";
    try std.testing.expectError(error.InvalidQuestions, ask_ops.parse(arena, null, &problem));
    try expectEqualStrings("missing required argument \"questions\"", problem);
}

test "the card's input is AskUserQuestion's shape, the recommended option marked once" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: []const u8 = "";
    const questions = try parseText(arena, scope_and_style, &problem);
    const card = try ask_ops.cardInputJson(arena, questions);
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, card, .{});
    const first = root.object.get("questions").?.array.items[0].object;
    try expectEqualStrings("How long should the game be?", first.get("question").?.string);
    try expectEqualStrings("Scope", first.get("header").?.string);
    try expectEqual(false, first.get("multiSelect").?.bool);
    const options = first.get("options").?.array.items;
    try expectEqualStrings("Three short levels (Recommended)", options[0].object.get("label").?.string);
    try expectEqualStrings("About five minutes, with a level select", options[0].object.get("description").?.string);
    try expectEqualStrings("One level", options[1].object.get("label").?.string);
    try expectEqual(true, root.object.get("questions").?.array.items[1].object.get("multiSelect").?.bool);

    // An agent that wrote the mark itself does not get it twice.
    try expectEqualStrings("Yes (Recommended)", try ask_ops.cardLabel(arena, .{ .label = "Yes (Recommended)", .recommended = true }));
}

test "the person's answer reads back: the options they picked, their own words, and labels with commas in them" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: []const u8 = "";
    const questions = try parseText(arena, scope_and_style, &problem);

    // What the chat pane answers: the card's labels (the recommended one
    // marked), two picks joined by ", ", and the box's text after the joiner.
    const reply =
        \\{"behavior":"allow","updatedInput":{"questions":[],"answers":{
        \\  "How long should the game be?":"Three short levels (Recommended)",
        \\  "Which look?":"Low-poly, Toon, with outlines — in their own words: like a picture book"}}}
    ;
    const outcome = try ask_ops.readReply(arena, questions, reply);
    const answers = outcome.answered;
    try expectEqual(@as(usize, 1), answers[0].chosen.len);
    try expectEqualStrings("Three short levels", answers[0].chosen[0]);
    try expectEqualStrings("", answers[0].own_words);
    try expectEqual(@as(usize, 2), answers[1].chosen.len);
    try expectEqualStrings("Low-poly", answers[1].chosen[0]);
    try expectEqualStrings("Toon, with outlines", answers[1].chosen[1]);
    try expectEqualStrings("like a picture book", answers[1].own_words);

    const text = try ask_ops.answerText(arena, questions, outcome);
    try expect(std.mem.startsWith(u8, text, ask_ops.answered_lead));
    try expect(std.mem.indexOf(u8, text, "1. [Scope] How long should the game be? -> Three short levels\n") != null);
    try expect(std.mem.indexOf(u8, text, "2. [Art style] Which look? -> Low-poly, Toon, with outlines; in their own words: \"like a picture book\"") != null);
    try expect(std.mem.indexOf(u8, text, "DESIGN.md") != null);

    // Nothing picked, only words: all of it is theirs.
    const typed = try ask_ops.splitAnswer(arena, questions[0], "Two levels and a boss");
    try expectEqual(@as(usize, 0), typed.chosen.len);
    try expectEqualStrings("Two levels and a boss", typed.own_words);
}

test "no answer is said plainly: no person at a card, a card that timed out, a reply nobody can read" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: []const u8 = "";
    const questions = try parseText(arena, scope_and_style, &problem);

    const nobody = try ask_ops.answerText(arena, questions, .no_person);
    try expect(std.mem.indexOf(u8, nobody, "Nobody can answer") != null);
    try expect(std.mem.indexOf(u8, nobody, "zigame mcp") != null);

    const late = try ask_ops.readReply(arena, questions, "{\"behavior\":\"deny\",\"message\":\"no answer from the editor within 10 minutes\"}");
    try expectEqualStrings("no answer from the editor within 10 minutes", late.unanswered);
    const said = try ask_ops.answerText(arena, questions, late);
    try expect(std.mem.indexOf(u8, said, "did not answer (no answer from the editor within 10 minutes)") != null);
    try expect(std.mem.indexOf(u8, said, "Do not assume") != null);

    const garbled = try ask_ops.readReply(arena, questions, "not json");
    try expect(garbled == .unanswered);
}

test "a card left open when the wait ended tells the agent to end its turn: the answers come as the person's next message" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: []const u8 = "";
    const questions = try parseText(arena, scope_and_style, &problem);
    const reply = try std.fmt.allocPrint(arena, "{{\"behavior\":\"deny\",\"message\":\"{s}\"}}", .{ask_ops.left_open_message});
    const outcome = try ask_ops.readReply(arena, questions, reply);
    const said = try ask_ops.answerText(arena, questions, outcome);
    try expectEqualStrings(ask_ops.left_open_text, said);
    try expect(std.mem.indexOf(u8, said, "next message") != null);
    try expect(std.mem.indexOf(u8, said, "End your turn") != null);
}
