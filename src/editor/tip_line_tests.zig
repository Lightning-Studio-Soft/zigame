//! **The line over the composer that offers a feature**, in the real window: it
//! comes when the thing it waits for happens, once, with nothing else going on and
//! nothing waiting for an answer; its words and both buttons fit the narrowest
//! chat; and "Show me" shows the feature and starts nothing.
//!
//! `ZIGAME_TOUR_SHOTS=<folder>` writes a picture of each offer.
const std = @import("std");
const api = @import("../ops/api.zig");
const publish_json = @import("../ops/publish_json.zig");
const tips = @import("tips.zig");
const tip_line = @import("tip_line.zig");
const history_cards = @import("history_cards.zig");
const chat_pane = @import("chat_pane.zig");
const settings = @import("settings.zig");
const tour_steps = @import("tour_steps.zig");
const ui_dump = @import("ui_dump.zig");
const Editor = @import("tour_pane_tests.zig").Editor;
const Footprint = @import("tour_pane_tests.zig").Footprint;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const asking = "@assets/fox.png make a 3D model of it";

/// Nobody adds to the words in the chat box any more.
fn rest(editor: *Editor) !void {
    // They are seen, and then time goes by.
    try editor.frames(2);
    editor.scene.chat.tip_watch.words_since -= tip_line.resting_time;
}

/// `words` in the chat box, in the place of what is there.
fn write(editor: *Editor, words: []const u8) !void {
    const chat = &editor.scene.chat;
    @memset(&chat.composer_buffer, 0);
    chat.fillComposer(words);
    try expectEqualStrings(words, editor.typedIn());
}

/// Make `moment` happen, by the way the chat hears of it.
fn bring(editor: *Editor, moment: tips.Moment) !void {
    const chat = &editor.scene.chat;
    switch (moment) {
        .model_asked => {
            chat.fillComposer(asking);
            try rest(editor);
        },
        .model_undone => {
            tip_line.noteTool(chat, "blender_export", "{\"ok\":true}", false);
            tip_line.noteUndo(chat);
        },
        .long_turn => tip_line.noteEnd(chat, tips.long_turn_ms),
        .tests_passed => tip_line.noteTool(chat, "run_tests", "{\"ok\":true,\"passed\":3}", false),
        .ten_checkpoints => {
            const row: history_cards.Row = .{
                .id = "0000000",
                .short = "0000000",
                .kind = .agent_turn,
                .caption = "a step",
                .files_text = "",
                .files_detail = "",
                .file_count = 0,
                .is_head = false,
                .was_head = null,
                .is_current = false,
                .newer_than_current = false,
                .versions = &.{},
                .forks = &.{},
                .when = "",
                .thumb_path = "",
            };
            const many: [tips.many_checkpoints]history_cards.Row = @splat(row);
            const kept = chat.history.rows;
            defer chat.history.rows = kept;
            chat.history.rows = &many;
            tip_line.noteEnd(chat, 0);
        },
        .built => tip_line.noteBuilt(chat),
    }
}

fn open(width: f32, height: f32, scale: f32, state: *tips.State) !*Editor {
    const editor = try Editor.create("sandbox3d", width, height, scale);
    errdefer editor.destroy();
    editor.scene.chat.tip_watch.state = state;
    editor.endTurn();
    try editor.frames(ui_dump.Run.settle_frames);
    return editor;
}

fn shown(editor: *Editor) ?[]const u8 {
    if (editor.physical(tip_line.line_tag) == null) return null;
    return if (editor.scene.chat.tip_watch.shown) |tip| tip.feature else null;
}

/// Every offer in one window: its words whole, its buttons in the chat, and
/// nothing for the layout lint to say.
fn measure(width: f32, height: f32, scale: f32) !void {
    var state: tips.State = .{};
    const editor = try open(width, height, scale, &state);
    defer editor.destroy();
    const chat = &editor.scene.chat;
    var wrong: usize = 0;
    for (&tips.all) |*tip| {
        // Everything else had: this one is due.
        state = .{};
        for (&tips.all) |*other| if (other != tip) state.seen.add(other.feature);
        chat.tip_watch = .{ .state = &state };
        @memset(&chat.composer_buffer, 0);
        try bring(editor, tip.on[0]);
        try editor.frames(30);
        try expectEqualStrings(tip.feature, shown(editor) orelse "nothing");
        const line = editor.physical(tip_line.line_tag).?;
        for ([_][]const u8{ tip_line.show_tag, tip_line.close_tag }) |name| {
            const button = editor.physical(name) orelse return error.NoButton;
            if (button.x < line.x - 0.5 or button.x + button.w > line.x + line.w + 0.5) {
                std.debug.print("{s}: \"{s}\" leaves its line\n", .{ tip.feature, name });
                wrong += 1;
            }
        }
        wrong += try findings(editor, tip.feature);
        var file: [64]u8 = undefined;
        try editor.picture(try std.fmt.bufPrint(&file, "tip-{s}", .{tip.feature}));
    }
    try expectEqual(0, wrong);
}

fn findings(editor: *Editor, name: []const u8) !usize {
    var dump = try editor.measured(.chat);
    defer dump.deinit();
    var found = try dump.lint(allocator, .{});
    defer found.deinit();
    var count: usize = 0;
    for (found.items) |finding| {
        if (!std.mem.eql(u8, finding.src_file, "tip_line.zig")) continue;
        std.debug.print("{s}: {s}:{d} {s}: {s}\n", .{ name, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        count += 1;
    }
    return count;
}

test "tip_line: every offer fits the chat, in a 1280 x 720 window at 100 and 175 %" {
    try measure(1280, 720, 1);
    try measure(1280.0 / 1.75, 720.0 / 1.75, 1.75);
}

test "tip_line: every offer fits the chat of the smallest window at 100 and 175 %" {
    try measure(642, 360, 1);
    try measure(642, 360, 1.75);
}

// ─── When one comes ─────────────────────────────────────────────────────────

test "tip_line: one in a session, none while a turn runs, and none twice" {
    var state: tips.State = .{};
    const editor = try open(1280, 720, 1, &state);
    defer editor.destroy();
    const chat = &editor.scene.chat;
    try expectEqual(null, shown(editor));

    // The tests pass while the turn still runs: the line waits for its end.
    editor.startTurn();
    try bring(editor, .tests_passed);
    try editor.frames(4);
    try expectEqual(null, shown(editor));
    editor.endTurn();
    try editor.frames(4);
    try expectEqualStrings("record", shown(editor) orelse "nothing");
    // Said is said, whatever becomes of it.
    try expect(state.seen.has("record"));
    try editor.click(tip_line.close_tag);
    try editor.frames(4);
    try expectEqual(null, shown(editor));
    try bring(editor, .built);
    try editor.frames(4);
    try expectEqual(null, shown(editor));

    // The project is opened again: the crossed one stays away, another comes.
    chat.tip_watch = .{ .state = &state };
    try bring(editor, .tests_passed);
    try editor.frames(4);
    try expectEqual(null, shown(editor));
    try bring(editor, .built);
    try editor.frames(4);
    try expectEqualStrings("itch", shown(editor) orelse "nothing");
    // Read: the next message takes it away for good.
    chat.tip_watch.since -= 10 * std.time.ns_per_s;
    tip_line.noteStart(chat);
    try editor.frames(4);
    try expectEqual(null, shown(editor));
}

test "tip_line: one that Enter took away before it could be read is back after the turn, once" {
    var state: tips.State = .{};
    const editor = try open(1280, 720, 1, &state);
    defer editor.destroy();
    const chat = &editor.scene.chat;
    // "model" is the last word, and Enter comes soon after it.
    try bring(editor, .model_asked);
    try editor.frames(4);
    try expectEqualStrings("tripo", shown(editor) orelse "nothing");
    @memset(&chat.composer_buffer, 0);
    tip_line.noteStart(chat);
    editor.startTurn();
    try editor.frames(8);
    try expectEqual(null, shown(editor));
    editor.endTurn();
    try editor.frames(4);
    try expectEqualStrings("tripo", shown(editor) orelse "nothing");
    // Sent away as fast again: then it is enough.
    tip_line.noteStart(chat);
    try editor.frames(8);
    try expectEqual(null, shown(editor));
}

test "tip_line: a question that was left too long has no offer under it, and one that waited comes once it is answered" {
    var state: tips.State = .{};
    const editor = try open(1280, 720, 1, &state);
    defer editor.destroy();
    const chat = &editor.scene.chat;
    // Nobody was there for ten minutes: the agent stopped waiting and its turn is
    // over, and the card can still be answered.
    try editor.ask(.question);
    chat.convo.entries.items[chat.convo.entries.items.len - 1].question.expired = true;
    tip_line.noteEnd(chat, 10 * std.time.ms_per_min);
    try editor.frames(12);
    try editor.picture("no-offer-under-a-question");
    try expectEqual(null, shown(editor));
    // The turn was not long: it waited.
    editor.answerCards();
    try editor.frames(12);
    try expectEqual(null, shown(editor));

    // Whatever else happened meanwhile is not lost.
    for ([_]Editor.Card{ .question, .approval }) |card| {
        errdefer std.debug.print("under the {s}\n", .{@tagName(card)});
        state = .{};
        chat.tip_watch = .{ .state = &state };
        try editor.ask(card);
        try bring(editor, .tests_passed);
        try editor.frames(12);
        try expectEqual(null, shown(editor));
        try expectEqual(0, state.seen.count);
        editor.answerCards();
        try editor.frames(12);
        try expectEqualStrings("record", shown(editor) orelse "nothing");
    }
}

test "tip_line: nothing comes with the switch off, over a card, or while the tour is up" {
    var state: tips.State = .{ .on = false };
    const editor = try open(1280, 720, 1, &state);
    defer editor.destroy();
    const chat = &editor.scene.chat;
    try bring(editor, .tests_passed);
    try editor.frames(4);
    try expectEqual(null, shown(editor));
    try expectEqual(0, state.seen.count);

    // On, with a card that waits for an answer: after it.
    state.on = true;
    chat.update_question = true;
    try editor.frames(4);
    try expectEqual(null, shown(editor));
    chat.update_question = false;
    // The shell takes the place away while the tour is up.
    chat.tip_watch.state = null;
    try editor.frames(4);
    try expectEqual(null, shown(editor));
    chat.tip_watch.state = &state;
    try editor.frames(4);
    try expectEqualStrings("record", shown(editor) orelse "nothing");
    // Switched off while it stands there: gone.
    state.on = false;
    try editor.frames(4);
    try expectEqual(null, shown(editor));
}

test "tip_line: with two windows open, what one said the other does not say, and off in one is off in both" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const file = try std.fs.path.join(allocator, &.{ buffer[0..length], "editor.json" });
    defer allocator.free(file);
    // Both were opened before anything was said.
    var here: settings.Store = .loadPath(allocator, file);
    defer here.deinit();
    var there: settings.Store = .loadPath(allocator, file);
    defer there.deinit();
    const editor = try open(1280, 720, 1, &here.current.tips);
    defer editor.destroy();
    const chat = &editor.scene.chat;
    chat.settings_store = &here;

    there.current.tips.seen.add("record");
    there.save();
    try bring(editor, .tests_passed);
    try editor.frames(4);
    try expectEqual(null, shown(editor));
    // Something else is still worth a line.
    try bring(editor, .built);
    try editor.frames(4);
    try expectEqualStrings("itch", shown(editor) orelse "nothing");

    chat.tip_watch = .{ .state = &here.current.tips };
    there.current.tips.on = false;
    there.save();
    try bring(editor, .ten_checkpoints);
    try editor.frames(4);
    try expectEqual(null, shown(editor));
    try expect(!here.current.tips.on);

    // Turned on again here, before that is in the file: it stays on.
    here.save();
    here.current.tips.on = true;
    try editor.frames(4);
    try expectEqualStrings("history", shown(editor) orelse "nothing");
    try expect(here.current.tips.on);
}

// ─── Tripo ──────────────────────────────────────────────────────────────────

test "tip_line: a model asked for offers Tripo before it is sent, and Show me sends nothing" {
    var state: tips.State = .{};
    const editor = try open(1280, 720, 1, &state);
    defer editor.destroy();
    try bring(editor, .model_asked);
    try editor.frames(4);
    try expectEqualStrings("tripo", shown(editor) orelse "nothing");
    const before = try Footprint.of(editor);
    try editor.click(tip_line.show_tag);
    try editor.settleStep();
    try expectEqualStrings("tripo", editor.scene.tour.step().?.feature);
    try expect(editor.scene.tour.last_target != null);
    try expect(editor.scene.preview.settings_sheet.open);
    try expectEqual(null, shown(editor));
    // What was written is still there, unsent.
    try expectEqualStrings(asking, editor.typedIn());
    try expectEqual(before, try Footprint.of(editor));
}

test "tip_line: words count once they rest: a character that becomes a character select screen is no model" {
    var state: tips.State = .{};
    const editor = try open(1280, 720, 1, &state);
    defer editor.destroy();
    // A pause in the middle of the sentence, and it goes on.
    try write(editor, "make a character");
    try editor.frames(8);
    try expectEqual(null, shown(editor));
    try write(editor, "make a character select screen");
    try rest(editor);
    try editor.frames(4);
    try expectEqual(null, shown(editor));
    // A command is not for the agent.
    try write(editor, "/help make a character");
    try rest(editor);
    try editor.frames(4);
    try expectEqual(null, shown(editor));
    try write(editor, "make a character");
    try rest(editor);
    try editor.frames(4);
    try expectEqualStrings("tripo", shown(editor) orelse "nothing");
}

test "tip_line: a model asked for in a sentence that was sent at once is offered after the turn" {
    var state: tips.State = .{};
    const editor = try open(1280, 720, 1, &state);
    defer editor.destroy();
    try editor.click(chat_pane.composer_tag);
    try editor.typeText("make me a statue of a dragon");
    try editor.key(.enter);
    try expect(editor.scene.chat.composerIsEmpty());
    try editor.frames(4);
    try expectEqual(null, shown(editor));
    editor.endTurn();
    try editor.frames(4);
    try expectEqualStrings("tripo", shown(editor) orelse "nothing");
}

// ─── What a tool answers ────────────────────────────────────────────────────

/// `publish`'s answer about a game that was built for Windows.
fn builtAnswer() ![]u8 {
    const arena = try allocator.create(std.heap.ArenaAllocator);
    arena.* = .init(allocator);
    var report: api.PublishReport = .{
        .arena = arena,
        .name = "SkyJumper",
        .version = "0.1.0",
        .previous_version = "",
        .tag = "v0.1.0",
        .checkpoint = "",
        .folder = "/games/sky-jumper/dist/releases/0.1.0",
        .changelog = &.{},
        .launcher = "",
        .launcher_mode = "ReleaseFast",
        .artefacts = &.{},
        .skipped = &.{},
        .warnings = &.{},
    };
    defer report.deinit();
    report.artefacts = try arena.allocator().dupe(api.PublishArtefact, &.{.{
        .kind = .share_zip,
        .target = .windows,
        .path = "/games/sky-jumper/dist/releases/0.1.0/SkyJumper-0.1.0-windows.zip",
        .size = 48_000_000,
        .uploads = true,
    }});
    var document: std.Io.Writer.Allocating = .init(allocator);
    errdefer document.deinit();
    var json: std.json.Stringify = .{ .writer = &document.writer };
    try publish_json.writeReport(&json, &report);
    return document.toOwnedSlice();
}

test "tip_line: a game the agent built brings the offer too, and only an answer that says it went well does" {
    var state: tips.State = .{};
    const editor = try open(1280, 720, 1, &state);
    defer editor.destroy();
    const chat = &editor.scene.chat;
    const built = try builtAnswer();
    defer allocator.free(built);
    const cases = [_]struct { tool: []const u8, answer: []const u8, failed: bool = false, undone: bool = false, offer: ?[]const u8 = null }{
        .{ .tool = "publish", .answer = built, .offer = "itch" },
        .{ .tool = "publish", .answer = built, .failed = true },
        .{ .tool = "publish", .answer = "{\"name\":\"SkyJumper\",\"artefacts\":[],\"skipped\":[]}" },
        .{ .tool = "plan_publish", .answer = built },
        .{ .tool = "run_tests", .answer = "{\"ok\":true,\"passed\":3}", .offer = "record" },
        .{ .tool = "run_tests", .answer = "{\"ok\":true,\"passed\":0}" },
        .{ .tool = "run_tests", .answer = "{\"ok\":false,\"passed\":2,\"failed\":1}" },
        .{ .tool = "run_tests", .answer = "there are no tests" },
        .{ .tool = "blender_export", .answer = "{\"ok\":true,\"path\":\"assets/fox.glb\"}\n[image]", .undone = true, .offer = "tripo" },
        .{ .tool = "blender_export", .answer = "{\"ok\":false,\"error\":\"nothing to export\"}", .undone = true },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s} answers {s}\n", .{ case.tool, case.answer });
        state = .{};
        chat.tip_watch = .{ .state = &state };
        tip_line.noteTool(chat, case.tool, case.answer, case.failed);
        if (case.undone) tip_line.noteUndo(chat);
        try editor.frames(4);
        if (case.offer) |offer| {
            try expectEqualStrings(offer, shown(editor) orelse "nothing");
        } else try expectEqual(null, shown(editor));
    }
}

test "tip_line: an offer shows the place its words speak of" {
    var wrong: usize = 0;
    for (&tips.all) |*tip| for ([_][]const u8{ "itch.io", "Tripo", "certificate" }) |name| {
        if (std.mem.indexOf(u8, tip.text, name) == null) continue;
        const step = tour_steps.stepFor(tour_steps.find(tip.feature).?, 0);
        if (std.mem.indexOf(u8, step.title, name) != null or std.mem.indexOf(u8, step.text, name) != null) continue;
        std.debug.print("\"{s}\" shows \"{s}: {s}\"\n", .{ tip.text, step.title, step.text });
        wrong += 1;
    };
    try expectEqual(0, wrong);
}
