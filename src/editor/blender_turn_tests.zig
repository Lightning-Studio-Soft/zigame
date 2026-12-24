//! **A turn that makes its models side by side, headless** (docs/ASSETS.md →
//! "Side by side"): the editor of `edit_trail_tests.zig`, a Session with the
//! chat over the stand-in Claude Code and the MCP server it calls, and the fake
//! Blender (`ops/gate23/fixture.zig`), HELD until the test lets it go. The
//! stand-in makes its calls as Claude Code does: one after another, each once
//! the one before is answered.
//!
//! - Eight `blender_stage` calls are answered with every Blender still at work,
//!   and the turn stays open for the person after the agent's last word, until
//!   the models are in: its checkpoint has all of them.
//! - What they came to is on the agent's next answer, and one of them is read
//!   whole by its number.
//! - Stop ends Blender while the agent works and after its last word; an agent
//!   that is gone leaves none; closing does not wait for it. A call that waits
//!   for a history to begin (`ops/history_background.zig`) ends with it.
const std = @import("std");
const harness_mod = @import("pane_test_harness.zig");
const edit_trail_tests = @import("edit_trail_tests.zig");
const stand_in = @import("gate16/agent.zig");
const fixture = @import("../ops/gate23/fixture.zig");
const Request = @import("../ops/mailbox.zig").Mailbox.Request;

const Editor = edit_trail_tests.Editor;
const Harness = harness_mod.Harness;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn stageCall(comptime stage: []const u8, comptime name: []const u8) stand_in.Action {
    return .{ .tool = .{ .name = "blender_stage", .arguments = "{\"stage\":\"" ++ stage ++ "\",\"file\":\"art/" ++ name ++ ".blend\"}", .keep_reply = true } };
}

const names = [_][]const u8{ "rock", "pine", "bush", "lantern", "crystal", "oak", "isle", "fox" };

const making: stand_in.Turn = .{
    .actions = &.{
        stageCall("rock", "rock"),
        stageCall("tree", "pine"),
        stageCall("bush", "bush"),
        stageCall("lantern", "lantern"),
        stageCall("crystal", "crystal"),
        stageCall("tree", "oak"),
        stageCall("island", "isle"),
        stageCall("creature", "fox"),
    },
    .reply = "Eight models for the forest.",
    .total_cost_usd = 0.04,
    .duration_ms = 4_000,
};

const asking: stand_in.Turn = .{
    .actions = &.{
        .{ .tool = .{ .name = "get_state", .keep_reply = true } },
        .{ .tool = .{ .name = "blender_status", .arguments = "{\"job\":2}", .keep_reply = true } },
        .{ .tool = .{ .name = "blender_status", .arguments = "{\"job\":77}", .keep_reply = true } },
    },
    .reply = "The pine is in.",
    .total_cost_usd = 0.05,
    .duration_ms = 500,
};

/// Two models and a wait: the turn is still going.
const halfway: stand_in.Turn = .{
    .actions = &.{ stageCall("rock", "one"), stageCall("rock", "two"), .hold },
    .reply = "Two rocks.",
    .total_cost_usd = 0.06,
    .duration_ms = 500,
};

const one_more: stand_in.Turn = .{
    .actions = &.{stageCall("rock", "last")},
    .reply = "One more rock.",
    .total_cost_usd = 0.07,
    .duration_ms = 500,
};

/// The fake Blender beside the editor's project, held, and the per-user
/// folders the session looks in. The folder's path (owned).
fn holdBlender(editor: *Editor) ![]u8 {
    const root = std.fs.path.dirname(editor.root).?;
    const bin = try std.fs.path.join(allocator, &.{ root, "bin" });
    errdefer allocator.free(bin);
    const fake = try fixture.writeFakeBlender(allocator, bin, .{});
    allocator.free(fake);
    try fixture.saveAs(allocator, bin, "BLENDER-v502 (what the stage saved)");
    try fixture.hold(allocator, bin);
    editor.session.blender_host = .{
        .env = .{ .path = bin, .home = bin, .app_data = bin, .local_app_data = bin, .xdg_config_home = bin, .xdg_data_home = bin, .tools_dir = bin },
        .at_once = 8,
    };
    return bin;
}

fn agentReady(editor: *Editor) bool {
    return editor.agent.status == .ready;
}

/// The agent's last word reached the editor, which keeps the turn open.
fn keptOpen(editor: *Editor) bool {
    return editor.model.finished() and editor.scene.chat.turn_end.waits();
}

fn turnEnded(editor: *Editor) bool {
    return editor.model.finished() and !editor.scene.chat.busy;
}

fn modelHeld(editor: *Editor) bool {
    return editor.model.isHeld();
}

fn blenderDone(editor: *Editor) bool {
    return editor.session.blender_jobs.list.items.len == 0;
}

fn isFile(editor: *Editor, relative: []const u8) bool {
    return editor.session.project.exists(relative);
}

fn contains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("expected to find \"{s}\" in:\n{s}\n", .{ needle, haystack });
    return error.TestExpectedContains;
}

/// One call of the agent's in the line for a history that begins, counted as
/// `Mailbox.submit` counts it.
fn waitForHistory(editor: *Editor, request: *Request) !void {
    request.* = .{ .call = .{ .remove_file = .{ .allocator = allocator, .request = .{ .path = "scripts/old.lua" } } } };
    try editor.session.history_start.waiting.append(editor.session.allocator, request);
    const mailbox = &editor.session.mailbox;
    mailbox.mutex.lockUncancelable(mailbox.io);
    defer mailbox.mutex.unlock(mailbox.io);
    mailbox.pending += 1;
}

fn expectLetGo(editor: *Editor, request: *const Request) !void {
    // Nobody else answers it, and it is gone with the test.
    defer editor.session.history_start.waiting.clearRetainingCapacity();
    try expect(request.done);
    try std.testing.expectError(error.NotSupported, request.call.remove_file.result);
    try expectEqual(@as(usize, 0), editor.session.history_start.waiting.items.len);
}

fn openEditor(harness: *Harness) !*Editor {
    harness.* = try harness_mod.openShared(allocator, 1280, 720);
    errdefer harness.deinit();
    return Editor.init(harness);
}

test "blender turn: eight stages are answered with every Blender at work, the turn stays open until the models are in, and its checkpoint has them all" {
    const harness = try allocator.create(Harness);
    defer allocator.destroy(harness);
    const editor = try openEditor(harness);
    defer harness.deinit();
    defer editor.deinit();
    const bin = try holdBlender(editor);
    defer allocator.free(bin);
    // Let go on any failure too, before the session waits for it.
    defer fixture.release(allocator, bin) catch {};
    try editor.waitFor("the CLI's init", agentReady);
    const chat = &editor.scene.chat;
    const jobs = &editor.session.blender_jobs;

    chat.sendTurn("make the models of a forest");
    try editor.model.start(&making);
    try editor.waitFor("the agent's last word", keptOpen);
    try editor.model.join();
    // It has said all it will, and not one Blender is done.
    try expectEqual(@as(usize, 8), jobs.agentCount());
    try expectEqual(@as(usize, 8), std.mem.count(u8, editor.model.keptReplies(), "\"started\":true"));
    try expect(chat.busy);
    try expectEqual(@as(u32, 0), chat.turn);
    for (chat.convo.entries.items) |*entry| try expect(entry.* != .checkpoint);

    try fixture.release(allocator, bin);
    try editor.waitFor("the turn to end", turnEnded);
    try expectEqual(@as(u32, 1), chat.turn);
    const last = chat.convo.entries.items;
    const checkpoint = for (last) |*entry| {
        if (entry.* == .checkpoint) break &entry.checkpoint;
    } else return error.NoCheckpoint;
    // Each model's file and its `.glb`.
    try expectEqual(@as(u32, 2 * names.len), checkpoint.files_changed);
    for (names) |name| {
        var buffer: [64]u8 = undefined;
        try expect(isFile(editor, try std.fmt.bufPrint(&buffer, "assets/models/{s}.glb", .{name})));
    }

    // The next turn hears of them on its first answer, once.
    const before = editor.model.keptReplies().len;
    chat.sendTurn("is the pine in?");
    try editor.model.start(&asking);
    try editor.waitFor("the second turn to end", turnEnded);
    try editor.model.join();
    const kept = editor.model.keptReplies()[before..];
    try expectEqual(@as(usize, 1), std.mem.count(u8, kept, "[blender] "));
    var line: [96]u8 = undefined;
    for ([_][]const u8{ "rock", "tree", "bush", "lantern", "crystal", "tree", "island", "creature" }, names, 1..) |stage, name, number| {
        try contains(kept, try std.fmt.bufPrint(&line, "Job {d}, {s}, is done (", .{ number, stage }));
        try contains(kept, try std.fmt.bufPrint(&line, "assets/models/{s}.glb", .{name}));
    }
    // One whole, by its number; a number nobody has is refused in words.
    try contains(kept, "\"job\":2");
    try contains(kept, "\"state\":\"done\"");
    try contains(kept, "no Blender job 77");
}

test "blender turn: Stop ends Blender while the agent works and after its last word, an agent that is gone leaves none, and closing does not wait" {
    const harness = try allocator.create(Harness);
    defer allocator.destroy(harness);
    const editor = try openEditor(harness);
    defer harness.deinit();
    defer editor.deinit();
    const bin = try holdBlender(editor);
    defer allocator.free(bin);
    defer fixture.release(allocator, bin) catch {};
    try editor.waitFor("the CLI's init", agentReady);
    const chat = &editor.scene.chat;
    const jobs = &editor.session.blender_jobs;

    // While the agent works.
    chat.sendTurn("make two rocks");
    try editor.model.start(&halfway);
    try editor.waitFor("the agent to wait mid-turn", modelHeld);
    try expectEqual(@as(usize, 2), jobs.agentCount());
    var request: Request = undefined;
    try waitForHistory(editor, &request);
    chat.interrupt();
    try expectLetGo(editor, &request);
    try expectEqual(@as(usize, 0), jobs.agentCount());
    try editor.waitFor("the Blenders to be gone", blenderDone);
    editor.model.release();
    try editor.waitFor("the stopped turn to end", turnEnded);
    try editor.model.join();

    // After its last word: Blender was all there was to stop.
    chat.sendTurn("one more");
    try editor.model.start(&one_more);
    try editor.waitFor("the agent's last word", keptOpen);
    try editor.model.join();
    try expect(chat.busy);
    chat.interrupt();
    try editor.waitFor("the turn to end", turnEnded);
    try editor.waitFor("the Blender to be gone", blenderDone);

    // Closing: the chat has the turn's end at once, with Blender at work.
    chat.sendTurn("and another");
    try editor.model.start(&one_more);
    try editor.waitFor("the agent's last word", keptOpen);
    try editor.model.join();
    chat.keepLast();
    try expect(!chat.busy);
    try expectEqual(@as(usize, 1), jobs.agentCount());

    // The agent is gone: nobody is left to use what Blender makes.
    try waitForHistory(editor, &request);
    try chat.foldEventForTest(.{ .exited = .{ .code = 1 } });
    try expectLetGo(editor, &request);
    try expectEqual(@as(usize, 0), jobs.agentCount());
    try editor.waitFor("the Blender to be gone", blenderDone);
    for ([_][]const u8{ "art/one.blend", "art/two.blend", "art/last.blend", "assets/models/last.glb" }) |path| try expect(!isFile(editor, path));
}
