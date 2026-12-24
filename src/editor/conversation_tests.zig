const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;
const conversation = @import("conversation.zig");
const Conversation = conversation.Conversation;
const ConsoleProcess = conversation.ConsoleProcess;

const is_windows = builtin.os.tag == .windows;

test "conversation appends entries in order" {
    var convo = Conversation.init(std.testing.allocator);
    defer convo.deinit();
    try convo.appendUser("hello");
    try convo.appendAssistant("hi");
    try convo.appendSystem("note");
    try expect(convo.count() == 3);
    try expect(convo.entries.items[0] == .user);
    try expect(convo.entries.items[1] == .assistant);
    try expect(convo.entries.items[2] == .system);
}

test "user text is copied, not borrowed" {
    var convo = Conversation.init(std.testing.allocator);
    defer convo.deinit();
    var buffer: [8]u8 = "typed\x00\x00\x00".*;
    try convo.appendUser(std.mem.sliceTo(&buffer, 0));
    @memset(&buffer, 0);
    try expectEqualStrings("typed", convo.entries.items[0].user.text);
}

test "streaming reveals whole code points" {
    var convo = Conversation.init(std.testing.allocator);
    defer convo.deinit();
    const index = try convo.appendAssistantStreaming("héllo");
    const assistant = convo.assistantAt(index).?;
    try expect(assistant.streaming);
    try expectEqualStrings("", assistant.shown());
    try expect(assistant.revealOne());
    try expectEqualStrings("h", assistant.shown());
    try expect(assistant.revealOne());
    try expectEqualStrings("hé", assistant.shown());
    try expect(assistant.revealOne());
    try expect(assistant.revealOne());
    try expect(assistant.revealOne());
    try expect(!assistant.streaming);
    try expect(!assistant.revealOne());
    try expectEqualStrings("héllo", assistant.shown());
    try expect(!convo.isStreaming());
}

test "assistantAt rejects other kinds" {
    var convo = Conversation.init(std.testing.allocator);
    defer convo.deinit();
    try convo.appendUser("x");
    try expect(convo.assistantAt(0) == null);
    try expect(convo.assistantAt(7) == null);
}

test "clear empties the conversation and its arena keeps working afterwards" {
    var convo = Conversation.init(std.testing.allocator);
    defer convo.deinit();
    try convo.appendUser("hello");
    try convo.appendAssistantOwned("hi");
    try expect(convo.count() == 2);
    convo.clear();
    try expect(convo.count() == 0);
    // The arena is still usable (reset, not deinited) for whatever comes next.
    try convo.appendSystem("cleared");
    try expect(convo.count() == 1);
    try expectEqualStrings("cleared", convo.entries.items[0].system.text);
}

// ─── Console cards ──────────────────────────────────────

test "a console entry owns its process: clear (and deinit) stops and frees it" {
    var convo = Conversation.init(std.testing.allocator);
    defer convo.deinit();
    const argv: []const []const u8 = if (is_windows) &.{ "cmd.exe", "/c", "echo hi" } else &.{ "sh", "-c", "echo hi" };
    const process = try ConsoleProcess.start(std.testing.allocator, argv, ".", "echo hi");
    const index = try convo.appendConsole(process, .blender_setup, "Blender", "");
    try expect(index == 0);
    try expect(convo.entries.items[0] == .console);
    try expectEqualStrings("Blender", convo.entries.items[0].console.provider_name);
    try expect(convo.entries.items[0].console.purpose == .blender_setup);
    try expect(!convo.entries.items[0].console.handled_exit);

    // `clear` releases the entry, which must stop and destroy the process
    // rather than leaking it — nothing to assert on `process` afterwards
    // (it is freed), but a leak would fail the test allocator's check.
    convo.clear();
    try expect(convo.count() == 0);
}

// ─── Script failures → error cards ────────────────

const World = @import("../ecs/world.zig").World;
const ScriptError = conversation.ScriptError;
const ScriptErrorFeed = conversation.ScriptErrorFeed;

/// A failure shaped like the ones `src/scripting/runtime.zig` records: the
/// message still carries the `path:line:` prefix Lua puts in front of it.
fn failure(path: []const u8, line: ?u32, phase: conversation.Phase, tail: []const u8, traceback: []const u8) ScriptError {
    return .{
        .entity = 0,
        .path = path,
        .phase = phase,
        .message = tail,
        .line = line,
        .traceback = traceback,
    };
}

test "stripLocationPrefix drops the path Lua repeats, and nothing else" {
    const strip = conversation.stripLocationPrefix;
    try expectEqualStrings("boom", strip("scripts/coin.lua:12: boom", "scripts/coin.lua"));
    try expectEqualStrings("boom", strip("scripts/coin.lua: boom", "scripts/coin.lua"));
    // A different file, no prefix at all, and a prefix-only message stay whole.
    try expectEqualStrings("scripts/other.lua:3: boom", strip("scripts/other.lua:3: boom", "scripts/coin.lua"));
    try expectEqualStrings("boom", strip("boom", "scripts/coin.lua"));
    try expectEqualStrings("scripts/coin.lua:12: ", strip("scripts/coin.lua:12: ", "scripts/coin.lua"));
}

test "a script failure becomes an error card with title, phase, entity and traceback" {
    var convo = Conversation.init(std.testing.allocator);
    defer convo.deinit();
    try convo.appendScriptError(
        failure("scripts/coin.lua", 12, .update, "scripts/coin.lua:12: attempt to index a nil value (local 'nothing')", "stack traceback:\n  [C]: in ?"),
        "Coin",
    );
    try expect(convo.count() == 1);
    const card = convo.entries.items[0].err;
    try expectEqualStrings("scripts/coin.lua:12", card.location.?);
    try expectEqualStrings("on_update · Coin", card.context);
    try expectEqualStrings("attempt to index a nil value (local 'nothing')", card.message);
    try expectEqualStrings("stack traceback:\n  [C]: in ?", card.details);
    try expect(card.grouped == 0);
    try expect(!card.expanded);
}

test "a tab-indented Lua traceback is detabbed for the mono block" {
    var convo = Conversation.init(std.testing.allocator);
    defer convo.deinit();
    // Lua indents every traceback line with a tab; the mono font has no glyph for it.
    const tabbed = "stack traceback:\n\t[C]: in metamethod index";
    try convo.appendScriptError(failure("s.lua", 2, .event, "s.lua:2: boom", tabbed), "");
    const card = convo.entries.items[0].err;
    try expectEqualStrings("stack traceback:\n  [C]: in metamethod index", card.details);
    try expect(std.mem.indexOfScalar(u8, card.prompt, '\t') == null);
}

test "an unnamed entity and a missing line leave the card readable" {
    var convo = Conversation.init(std.testing.allocator);
    defer convo.deinit();
    try convo.appendScriptError(failure("scripts/boot.lua", null, .load, "scripts/boot.lua: syntax error near 'end'", ""), "");
    const card = convo.entries.items[0].err;
    try expectEqualStrings("scripts/boot.lua", card.location.?);
    try expectEqualStrings("load", card.context);
    try expectEqualStrings("syntax error near 'end'", card.message);
    try expectEqualStrings("", card.details);
}

test "Fix it sends the failure as one fenced block with the traceback" {
    var convo = Conversation.init(std.testing.allocator);
    defer convo.deinit();
    try convo.appendScriptError(
        failure("scripts/coin.lua", 12, .update, "scripts/coin.lua:12: attempt to index a nil value (local 'nothing')", "stack traceback:\n  [C]: in ?"),
        "Coin",
    );
    try expectEqualStrings(
        \\Fix this script error:
        \\```
        \\scripts/coin.lua:12: on_update: attempt to index a nil value (local 'nothing')
        \\stack traceback:
        \\  [C]: in ?
        \\```
        \\Read the script, fix the cause, then play and check.
    , convo.entries.items[0].err.prompt);
}

test "a failure without a traceback still gets a prompt" {
    var convo = Conversation.init(std.testing.allocator);
    defer convo.deinit();
    try convo.appendScriptError(failure("scripts/boot.lua", null, .timer, "scripts/boot.lua: bad callback", ""), "");
    try expectEqualStrings(
        \\Fix this script error:
        \\```
        \\scripts/boot.lua: timer: bad callback
        \\```
        \\Read the script, fix the cause, then play and check.
    , convo.entries.items[0].err.prompt);
}

test "the feed shows each failure once, however often it is polled" {
    var convo = Conversation.init(std.testing.allocator);
    defer convo.deinit();
    var feed: ScriptErrorFeed = .{};
    const failures = [_]ScriptError{
        failure("a.lua", 1, .update, "a.lua:1: one", ""),
        failure("b.lua", 2, .update, "b.lua:2: two", ""),
    };
    try feed.poll(&convo, &failures, null);
    try feed.poll(&convo, &failures, null);
    try feed.poll(&convo, failures[0..2], null);
    try expect(convo.count() == 2);
    try expect(feed.shown == 2);
    // A third failure appends only itself.
    const more = [_]ScriptError{ failures[0], failures[1], failure("c.lua", 3, .start, "c.lua:3: three", "") };
    try feed.poll(&convo, &more, null);
    try expect(convo.count() == 3);
    try expectEqualStrings("c.lua:3", convo.entries.items[2].err.location.?);
}

test "a count that dropped is Stop or a scene load: the feed starts over" {
    var convo = Conversation.init(std.testing.allocator);
    defer convo.deinit();
    var feed: ScriptErrorFeed = .{};
    const failures = [_]ScriptError{
        failure("a.lua", 1, .update, "a.lua:1: one", ""),
        failure("b.lua", 2, .update, "b.lua:2: two", ""),
        failure("c.lua", 3, .update, "c.lua:3: three", ""),
    };
    try feed.poll(&convo, &failures, null);
    try expect(convo.count() == 3);
    // Stop cleared the engine's list; the next play fails once.
    try feed.poll(&convo, failures[0..0], null);
    try expect(feed.shown == 0);
    try expect(feed.cards == 0);
    try feed.poll(&convo, failures[0..1], null);
    try expect(convo.count() == 4);
    try expect(feed.shown == 1);
    // `reset` is the same rule when the host sees the Stop first.
    feed.reset();
    try expect(feed.shown == 0);
    try expect(feed.group == null);
}

test "past the fifth card the rest collapse into one growing row" {
    var convo = Conversation.init(std.testing.allocator);
    defer convo.deinit();
    var feed: ScriptErrorFeed = .{};
    var failures: [8]ScriptError = undefined;
    for (&failures, 0..) |*item, index| {
        item.* = failure("loop.lua", @intCast(index + 1), .update, "loop.lua: broke", "");
    }
    try feed.poll(&convo, &failures, null);
    // Five cards plus one grouped row.
    try expect(convo.count() == conversation.max_error_cards + 1);
    const row = convo.entries.items[conversation.max_error_cards].err;
    try expect(row.grouped == 3);
    try expect(row.location == null);
    try expectEqualStrings("3 more script errors", row.message);
    try expect(std.mem.count(u8, row.details, "\n") == 2);
    try expect(std.mem.startsWith(u8, row.prompt, "Fix these script errors:\n```\nloop.lua:6: on_update: broke\n"));
    // The row grows in place rather than adding a second one.
    var one_more: [9]ScriptError = undefined;
    @memcpy(one_more[0..8], &failures);
    one_more[8] = failure("loop.lua", 9, .update, "loop.lua: broke", "");
    try feed.poll(&convo, &one_more, null);
    try expect(convo.count() == conversation.max_error_cards + 1);
    try expectEqualStrings("4 more script errors", convo.entries.items[conversation.max_error_cards].err.message);
}

test "the entity name on the card comes from the world" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const coin = try world.createNamedEntity("Coin");
    var convo = Conversation.init(std.testing.allocator);
    defer convo.deinit();
    var feed: ScriptErrorFeed = .{};
    var failures = [_]ScriptError{failure("scripts/coin.lua", 4, .start, "scripts/coin.lua:4: nope", "")};
    failures[0].entity = coin;
    try feed.poll(&convo, &failures, &world);
    try expectEqualStrings("on_start · Coin", convo.entries.items[0].err.context);
}

// ─── Thinking and plan cards ──

test "a thinking card's title is its first line without markdown, its body the rest" {
    const text = "**Planning the change**\n\nI will look at the scene first.";
    try expectEqualStrings("Planning the change", conversation.thinkingTitle(text));
    try expectEqualStrings("I will look at the scene first.", conversation.thinkingBody(text));
    // A one-line thought is its own body, so opening the card shows something.
    try expectEqualStrings("Just this", conversation.thinkingTitle("## Just this"));
    try expectEqualStrings("## Just this", conversation.thinkingBody("## Just this"));
    try expectEqualStrings("", conversation.thinkingTitle("  \n\n "));
}

test "a thinking card with a known id takes new text in place and stays open or shut" {
    var convo = Conversation.init(std.testing.allocator);
    defer convo.deinit();
    const first = try convo.upsertThinking("item_1", "**One**\nfirst");
    try convo.appendSystem("between");
    convo.thinkingById("item_1").?.expanded = true;
    try std.testing.expectEqual(first, try convo.upsertThinking("item_1", "**One**\nfirst, then more"));
    try std.testing.expectEqual(@as(usize, 2), convo.count());
    const thinking = convo.thinkingById("item_1").?;
    try expectEqualStrings("first, then more", thinking.body);
    try expect(thinking.expanded);
    // Another id, or none at all, is another card.
    _ = try convo.upsertThinking("item_2", "two");
    _ = try convo.upsertThinking("", "three");
    _ = try convo.upsertThinking("", "four");
    try std.testing.expectEqual(@as(usize, 5), convo.count());
}

test "a plan with a known id replaces its whole list in place" {
    var convo = Conversation.init(std.testing.allocator);
    defer convo.deinit();
    var buffer: [16]u8 = undefined;
    @memcpy(buffer[0..3], "one");
    const started = [_]conversation.TodoItem{ .{ .text = buffer[0..3], .done = false }, .{ .text = "two", .done = false } };
    try expect(try convo.upsertTodo("item_2", &started));
    // The caller's buffer is reused: the card copied its strings.
    @memcpy(buffer[0..3], "XXX");
    const updated = [_]conversation.TodoItem{ .{ .text = "one", .done = true }, .{ .text = "two", .done = true } };
    try expect(!try convo.upsertTodo("item_2", &updated));
    try std.testing.expectEqual(@as(usize, 1), convo.count());
    const todo = convo.todoById("item_2").?;
    try expectEqualStrings("one", todo.items[0].text);
    try std.testing.expectEqual(@as(usize, 2), todo.doneCount());
}
