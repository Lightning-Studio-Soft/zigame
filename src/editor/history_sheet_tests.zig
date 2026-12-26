//! The `/history` sheet driven by a mouse, in a real dvui frame, over a real
//! project: click the row's **Fork from here** and a git branch exists; click
//! **Compare with current** and a comparison card is in the chat.
//!
//! Why this exists rather than another model test. Every model behind those
//! buttons passed for two whole gate runs while the buttons themselves were
//! DEAD: the sheet was a panel drawn after the message list, dvui gives an
//! event to the first widget that matches in DRAW order, and the chat's own
//! text layouts took the press (and the mouse capture) before the sheet's
//! buttons ever saw it. Nothing but a press at a real point in a real frame
//! can tell "wired up" from "reachable" — `pane_test_harness_tests.zig` proves
//! the dvui rule in twenty lines; this proves the pane obeys it.
const std = @import("std");
const dvui = @import("dvui");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const chat_history_actions = @import("chat_history_actions.zig");
const chat_pane = @import("chat_pane.zig");
const context_mod = @import("context.zig");
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const headless = @import("../gpu/headless.zig");
const git_process = @import("../util/git_process.zig");
const Patience = @import("../harness/patience.zig").Patience;
const Transform = @import("../math/transform.zig").Transform;
const Shell = @import("shell.zig").Shell;

const ChatPane = chat_pane.ChatPane;
const Context = context_mod.Context;
const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Enough text to fill a 520x700 column, so every part of the sheet has a
/// press-claiming widget under it.
const cover_text = "a reply from the agent, wrapped over the whole chat column, and over the sheet's rows, again and again and again, until every button in the sheet has text of its own underneath it, exactly as a real conversation does.";

/// A project with three checkpoints, a session over it, and the demo chat pane
/// (whose scripted conversation fills the message list — the widgets that ate
/// the clicks).
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    pane: ChatPane,
    ctx: Context,
    /// Draw the message-list stand-in under the sheet (see `drawCover`).
    cover: bool = true,

    fn init() !Fixture {
        return over(true);
    }

    /// A project that was made while git was not installed: the crate and the
    /// lamp are in it, and no checkpoint.
    fn withoutHistory() !Fixture {
        return over(false);
    }

    fn over(git: bool) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = git });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();

        const ops = session.ops();
        _ = try ops.spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{\"position\":[1,2,3]}}" });
        if (git) {
            const first = try ops.checkpoint(allocator, .{ .summary = "add a crate", .kind = .agent_turn });
            Session.freeCheckpointResult(allocator, first);
        }
        _ = try ops.spawn(.{ .name = "Lamp", .components_json = "{\"Transform\":{\"position\":[0,4,0]}}" });
        if (git) {
            const second = try ops.checkpoint(allocator, .{ .summary = "nudge the lamp", .kind = .direct_edit });
            Session.freeCheckpointResult(allocator, second);
        }

        var pane = try ChatPane.initDemo(allocator, session);
        errdefer pane.deinit();
        pane.sheet = .{ .tab = .checkpoints };
        return .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .pane = pane,
            // The chat pane reads exactly one field of the context (`now`);
            // the window pointer is never dereferenced by it.
            .ctx = .{
                .window = undefined,
                .now = 1.0,
                .dt = 0.016,
                .settle_pass = true,
                .text_input_active = false,
                .fps = 60,
                .frame_ms = 16,
            },
        };
    }

    fn deinit(self: *Fixture) void {
        self.pane.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// One frame of the real pane WITHOUT the shell's top-of-frame pump — the
    /// condition every history op the preview pane performs is in, because the
    /// preview draws after the chat.
    pub fn drawUnpumped(self: *Fixture) void {
        var stack = dvui.overlay(@src(), .{ .expand = .both });
        defer stack.deinit();
        self.drawCover();
        self.pane.draw(&self.ctx);
    }

    /// One frame of the real pane, history refreshed first (what the shell does).
    pub fn draw(self: *Fixture) void {
        self.pane.pumpAgent();
        // One overlay holding both, so the stand-in and the pane are stacked
        // (each gets the whole rect) rather than laid out one after the other:
        // two `.expand = .both` siblings in the window root leave the second
        // one no room, and dvui says so ("rectFor() got child … after expanded
        // child") while the pane draws invisibly.
        var stack = dvui.overlay(@src(), .{ .expand = .both });
        defer stack.deinit();
        self.drawCover();
        self.pane.draw(&self.ctx);
    }

    /// The condition the live editor is in and a two-message demo project is
    /// not: **a column full of text under the sheet**. Every chat message is a
    /// `dvui.textLayout`, which claims `.press` (and the mouse capture) for its
    /// selection, and dvui hands an event to the first widget that matches in
    /// DRAW order — so anything drawn BEFORE the sheet and under it takes the
    /// click. Standing in for the message list here makes the test
    /// deterministic instead of dependent on where a demo message happens to
    /// land; without it the sheet's buttons pass even as a plain panel.
    fn drawCover(self: *Fixture) void {
        if (!self.cover) return;
        var layout = dvui.textLayout(@src(), .{ .break_lines = true }, .{ .expand = .both });
        layout.addText(cover_text, .{});
        layout.deinit();
    }

    fn forkCount(self: *Fixture) !usize {
        const list = try self.session.ops().listForks(allocator);
        defer list.deinit();
        return list.items.len;
    }

    fn versionCount(self: *Fixture) !usize {
        const list = try self.session.ops().listVersions(allocator);
        defer list.deinit();
        return list.items.len;
    }

    fn comparisonCards(self: *Fixture) usize {
        var found: usize = 0;
        for (self.pane.convo.entries.items) |entry| {
            if (entry == .comparison) found += 1;
        }
        return found;
    }
};

/// A machine with no `git` cannot run these; skip rather than fail.
fn hasGit() bool {
    const result = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

/// Click the tagged button, in one frame: settle the layout first (a widget's
/// rect is its size from the previous frame), then press and release on it.
fn clickTag(harness: *harness_mod.Harness, fixture: *Fixture, tag: []const u8) !void {
    try harness.settle(fixture, 4);
    try harness.open();
    try harness.moveToTag(tag);
    try harness.press();
    try harness.release();
    fixture.draw();
    try harness.close();
    // The op runs in `applyFollowups` at the end of the same frame; one more
    // frame lets the model catch up with what it did.
    try harness.settle(fixture, 1);
}

test "Fork from here fires with the pointer, over a chat full of messages, and asks for the fork's name" {
    // The Phase 16 gate: "fork from turn four, NAME the fork". The button
    // used to fork at once under the checkpoint's caption, with no way to
    // give the fork a name of the person's own; it now opens the same inline
    // field Save version does.
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 520, 700);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();

    try expectEqual(@as(usize, 0), try fixture.forkCount());
    try clickTag(&harness, &fixture, "history_row_fork");
    // Nothing yet: the click asked for a name.
    try expectEqual(@as(usize, 0), try fixture.forkCount());
    const sheet = &fixture.pane.sheet.?;
    try expect(sheet.naming != null);
    try expectEqualStrings("nudge the lamp", std.mem.sliceTo(&sheet.name, 0));
    // The keyboard is in it with the caption selected: typing replaces it.
    try harness.settle(&fixture, 2);
    try expect(sheet.name_focused);
    try harness.open();
    try harness.typeText("try the boss");
    fixture.draw();
    try harness.close();
    try harness.open();
    try harness.pressKey(.enter);
    fixture.draw();
    try harness.close();
    try harness.settle(&fixture, 1);
    // A branch in git is the proof, named as typed; a system note in the chat
    // would only say the code ran.
    const forks = try fixture.session.ops().listForks(allocator);
    defer forks.deinit();
    try expectEqual(@as(usize, 1), forks.items.len);
    try expectEqualStrings("try the boss", forks.items[0].name);
    try expectEqualStrings("try-the-boss", forks.items[0].slug);
    try expect(fixture.pane.sheet.?.naming == null);
    // No version was made on the way.
    try expectEqual(@as(usize, 0), try fixture.versionCount());
}

test "Compare with current fires, and answers with a card" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 520, 700);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();

    try expectEqual(@as(usize, 0), fixture.comparisonCards());
    try clickTag(&harness, &fixture, "history_row_compare");
    try expectEqual(@as(usize, 1), fixture.comparisonCards());
    // Comparing closes the sheet: the answer is IN the chat, so the sheet
    // that covers the chat gets out of the way.
    try expect(fixture.pane.sheet == null);
}

test "Save version opens a field that already has the keyboard, and typing replaces the caption" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 520, 700);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();

    try clickTag(&harness, &fixture, "history_row_version");
    const sheet = &fixture.pane.sheet.?;
    try expect(sheet.naming != null);
    // It opens holding the checkpoint's own caption…
    try expectEqualStrings("nudge the lamp", std.mem.sliceTo(&sheet.name, 0));

    // …and it has the keyboard, with that caption SELECTED: one typed letter
    // replaces it rather than landing in front of it.
    try harness.settle(&fixture, 2);
    try expect(sheet.name_focused);
    try harness.open();
    try harness.typeText("boss");
    fixture.draw();
    try harness.close();
    try expectEqualStrings("boss", std.mem.sliceTo(&sheet.name, 0));

    // Enter commits: the tag is in git, named by what was typed.
    try harness.open();
    try harness.pressKey(.enter);
    fixture.draw();
    try harness.close();
    try harness.settle(&fixture, 1);
    try expectEqual(@as(usize, 1), try fixture.versionCount());
    try expect(fixture.pane.sheet.?.naming == null);
}

test "Esc closes the name field first, then the sheet" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 520, 700);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();

    try clickTag(&harness, &fixture, "history_row_version");
    try expect(fixture.pane.sheet.?.naming != null);

    try harness.open();
    try harness.pressKey(.escape);
    fixture.draw();
    try harness.close();
    // The field closed; the sheet is still up.
    try expect(fixture.pane.sheet != null);
    try expect(fixture.pane.sheet.?.naming == null);

    try harness.open();
    try harness.pressKey(.escape);
    fixture.draw();
    try harness.close();
    try expect(fixture.pane.sheet == null);
}

test "Keep tells the agent's context what the person did, not just the file" {
    // The ring the chat pane puts in front of every turn is how "what did I
    // just do" is answered without a tool call. It held the drags and the
    // field edits and not the KEEP — so a person who tuned the ball's bounce
    // while playing, kept it, and asked, was answered from a list that did not
    // mention the one thing they had just done (gate run 2026-09-04).
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 520, 700);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.pane.sheet = null;
    fixture.cover = false;

    // One real play-mode edit, on an entity the fixture's project has.
    var crate: ?context_mod.Entity = null;
    var iterator = fixture.session.world.entityIterator();
    while (iterator.next()) |entity| {
        const name = fixture.session.world.getName(entity) orelse continue;
        if (std.mem.eql(u8, name, "Crate")) crate = entity;
    }
    // Recorded where the drawer and the gizmo record it: the Session's list,
    // which the card settles through `keep_play_changes`.
    fixture.session.play_changes.record(crate.?, "Transform", "{\"position\":[9,2,3]}");
    var ring: context_mod.DirectEdits = .{};
    fixture.pane.direct_edits = &ring;
    fixture.pane.offerKeepChanges(1);

    try clickTag(&harness, &fixture, ChatPane.keep_button_tag);

    try expectEqualStrings("Kept 1 play-mode change", ring.get(0).?);
    // And it really was kept: the edit-mode world has the tuned value.
    const kept = fixture.session.world.getComponent(crate.?, Transform).?;
    try std.testing.expectApproxEqAbs(@as(f32, 9), kept.position[0], 1e-5);
}

test "the strip has the checkpoint on the frame it was made, not the frame after" {
    // The revision is read once, at the TOP of the frame, before either pane
    // draws — and `Ctrl+Z`, `Ctrl+Y`, a rollback and a checkpoint all happen in
    // the PREVIEW's draw, which runs after the chat's. So the frame that
    // performed a history op drew its strip from the model as it was BEFORE the
    // op, and the new row appeared a frame later at the earliest.
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 520, 700);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();

    try harness.settle(&fixture, 3);
    const before = fixture.pane.history.rows.len;
    try expect(before > 0);

    // The op, mid-frame, exactly as the preview pane makes it.
    _ = try fixture.session.ops().spawn(.{ .name = "Lamp_2", .components_json = "{}" });
    const made = try fixture.session.ops().checkpoint(allocator, .{ .summary = "one more crate", .kind = .direct_edit });
    Session.freeCheckpointResult(allocator, made);

    // ONE frame, with no pump in front of it: the strip must already have it.
    try harness.open();
    fixture.drawUnpumped();
    try harness.close();

    try expectEqual(before + 1, fixture.pane.history.rows.len);
    try expectEqualStrings("one more crate", fixture.pane.history.rows[0].caption);
}

test "a checkpoint made by another process reaches the strip once the watcher has seen it" {
    // The live run of 2026-09-04: a checkpoint made by the CLI (or a terminal
    // agent's `zigame version save`) never reached the strip, because the
    // revision it polls moved only on THIS session's history ops. The watcher
    // reads the refs now, and the shell's top-of-frame pump applies what it saw.
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 520, 700);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.pane.sheet = null;
    try harness.settle(&fixture, 3);
    const before = fixture.pane.history.rows.len;
    try expect(before > 0);

    // Another process: its own Session over the same folder, as `zigame` is.
    {
        const other = try Session.open(allocator, std.testing.io, fixture.root);
        defer other.deinit();
        try other.loadDefaultScene();
        _ = try other.ops().spawn(.{ .name = "From the CLI", .components_json = "{}" });
        const made = try other.ops().checkpoint(allocator, .{ .summary = "made by the CLI", .kind = .agent_turn });
        Session.freeCheckpointResult(allocator, made);
    }

    // The watcher's two scans (a change is reported once it held still for an
    // interval), the shell's pump, one frame.
    const watcher = fixture.session.watcher orelse return error.NoWatcher;
    watcher.scanOnce();
    watcher.scanOnce();
    fixture.session.applyFileChanges();
    try harness.settle(&fixture, 1);
    try expectEqual(before + 1, fixture.pane.history.rows.len);
    try expectEqualStrings("made by the CLI", fixture.pane.history.rows[0].caption);
    // The row is the tree's current checkpoint: the strip rings it.
    try expect(fixture.pane.history.rows[0].is_current);
}

test "the strip's re-list is ONE ops call; the sheet's three are the sheet's" {
    // Measured live 2026-09-05 with an instrumented build: a full re-list is
    // 1.2–1.7 s (ops.history 320–650 ms, then roughly 400 ms each for the
    // versions, the forks and the kept-aside sets) while the undo it reacts to
    // takes 75–151 ms — every one of those calls opens the history and
    // re-checks the repository first, so it is ~12 `git` processes. Nothing but
    // the sheet draws the other three, so they are not on the strip's path.
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 520, 700);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.pane.sheet = null;

    const named = try fixture.session.ops().saveVersion(allocator, .{ .name = "before the boss fight", .at = null });
    allocator.free(named);

    // The sheet is closed: the checkpoints are current, the versions are not
    // fetched at all.
    try harness.settle(&fixture, 2);
    try expect(fixture.pane.history.rows.len > 0);
    try expectEqual(@as(usize, 0), fixture.pane.versions.len);

    // Opening it fetches them, on the frame it opens.
    fixture.pane.sheet = .{ .tab = .versions };
    try harness.settle(&fixture, 1);
    try expectEqual(@as(usize, 1), fixture.pane.versions.len);
}

test "a history that cannot be read names git on a computer without it, and the state it is in on any other" {
    const refusals = [_]anyerror{ error.NotARepository, error.GitFailed };
    for (refusals) |refusal| {
        try expectEqualStrings(chat_history_actions.no_git, chat_history_actions.whyNoHistory(refusal, false));
        for ([_]?bool{ true, null }) |has_git| {
            try expectEqualStrings(chat_history_actions.historyProblemText(refusal), chat_history_actions.whyNoHistory(refusal, has_git));
        }
    }
}

test "a strip re-list after an undo is one git process" {
    // The ~0.7 s the strip still lagged an undo by:
    // `ops.history` re-opened the repository and re-checked its health on
    // every call — nine `git` processes at ~80 ms apiece inside the editor.
    // The strip needs the log and nothing else; everything the log does not
    // say is read from the git dir or remembered by the session.
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.pane.sheet = null;
    fixture.pane.pumpAgent();
    const rows = fixture.pane.history.rows.len;
    try expect(rows > 0);

    const undone = try fixture.session.undoLastCheckpoint(allocator);
    Session.freeUndoResult(allocator, undone);

    const before = git_process.spawnCount();
    fixture.pane.pumpAgent();
    try expectEqual(@as(usize, 1), git_process.spawnCount() - before);
    // …and it is the real list: the undo is the newest row.
    try expectEqual(rows + 1, fixture.pane.history.rows.len);
    try expectEqualStrings("", fixture.pane.history_problem);

    // A frame where nothing happened costs nothing at all.
    const idle = git_process.spawnCount();
    fixture.pane.pumpAgent();
    try expectEqual(idle, git_process.spawnCount());
}

/// Click the visible widget showing exactly `text`.
fn clickText(harness: *harness_mod.Harness, fixture: *Fixture, text: []const u8) !void {
    try harness.settle(fixture, 3);
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    var found: ?@import("ui_lint.zig").Rect = null;
    for (lint.dump.frame.widgets) |widget| {
        if (widget.visible and std.mem.eql(u8, widget.text, text)) found = widget.physical;
    }
    const rect = found orelse {
        std.debug.print("@{d}: nothing shows \"{s}\"\n", .{ harness.scale, text });
        return error.NoSuchText;
    };
    try harness.clickAt(fixture, rect.x + rect.w / 2, rect.y + rect.h / 2);
    try harness.settle(fixture, 2);
}

/// Whether a visible widget of the frame says `words`.
fn shows(harness: *harness_mod.Harness, fixture: *Fixture, words: []const u8) !bool {
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    for (lint.dump.frame.widgets) |widget| {
        if (widget.visible and std.mem.indexOf(u8, widget.text, words) != null) return true;
    }
    return false;
}

/// The chat's newest note.
fn lastSystem(fixture: *Fixture) []const u8 {
    var newest: []const u8 = "";
    for (fixture.pane.convo.entries.items) |entry| switch (entry) {
        .system => |system| newest = system.text,
        else => {},
    };
    return newest;
}

const no_history = "This project has no history yet.";

test "a project without a history says so on the sheet and in the timeline, and Start one begins it" {
    if (!hasGit()) return error.SkipZigTest;
    // The sheet in the chat column of the smallest window, the timeline over a larger one.
    const smallest = [2]f32{ Shell.chat_min_width, Shell.min_window_height - 36 };
    for ([_]bool{ true, false }) |sheet| for ([_]f32{ 1, 1.75 }) |scale| {
        const size: [2]f32 = if (sheet) smallest else .{ 560, 760 };
        var harness = try harness_mod.openShared(allocator, @intFromFloat(size[0] * scale), @intFromFloat(size[1] * scale));
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.withoutHistory();
        defer fixture.deinit();
        fixture.cover = false;
        fixture.pane.history_popover_open = !sheet;
        if (!sheet) fixture.pane.sheet = null;
        try fixture.session.project.writeFile(".gemini/settings.json", "{}");

        try harness.settle(&fixture, 3);
        try expect(try shows(&harness, &fixture, no_history));
        try expectEqual(@as(usize, 0), try sheetFindings(&harness, &fixture, "no history yet"));
        try clickTag(&harness, &fixture, if (sheet) chat_pane.history_start_tag else chat_pane.history_popover_start_tag);

        // The list is where the button was, with what is there now in it.
        try expect(!try shows(&harness, &fixture, no_history));
        try expectEqualStrings("", fixture.pane.history_problem);
        try expectEqual(@as(usize, 1), fixture.pane.history.rows.len);
        try expect(fixture.pane.history.rows[0].is_current);
        try expectEqualStrings("Kept out: .gemini (it can hold keys)", lastSystem(&fixture));
        const scene = try fixture.session.project.readFile(allocator, fixture.session.scene_path.?, 1 << 20);
        defer allocator.free(scene);
        try expect(std.mem.indexOf(u8, scene, "\"Lamp\"") != null);
    };
}

test "while a history begins the sheet and the timeline say so in the button's place, and the turn that ends says it has no checkpoint" {
    if (!hasGit()) return error.SkipZigTest;
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(Shell.chat_min_width * scale), @intFromFloat((Shell.min_window_height - 36) * scale));
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.withoutHistory();
        defer fixture.deinit();
        fixture.cover = false;
        try fixture.session.project.writeFile(".gemini/settings.json", "{}");
        // A host that pumps, as the editor. No frame below does it again, so
        // git may be done long before anybody has looked.
        _ = fixture.session.pump();
        try clickTag(&harness, &fixture, chat_pane.history_start_tag);
        try expect(fixture.session.history_start.busy());
        try harness.settle(&fixture, 2);
        const begins = "This project's history is beginning.";
        try expect(try shows(&harness, &fixture, begins));
        try expect(!try shows(&harness, &fixture, "Start one"));
        try expectEqual(@as(usize, 0), try sheetFindings(&harness, &fixture, "a history begins"));

        _ = try fixture.pane.checkpointTurn("Painted the crate", "");
        try expect(fixture.pane.latest_checkpoint == null);

        var patience: Patience = .start(std.testing.io, "the history");
        while (fixture.session.history_start.busy()) {
            _ = patience.due();
            _ = fixture.session.pump();
            std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake) catch {};
        }
        try harness.settle(&fixture, 3);
        try expect(!try shows(&harness, &fixture, begins));
        try expectEqual(@as(usize, 1), fixture.pane.history.rows.len);
        try expectEqualStrings("Kept out: .gemini (it can hold keys)", lastSystem(&fixture));
    }
}

test "a history that cannot begin says why under its button, and one that cannot be read has none" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 560, 760);
    defer harness.deinit();
    var fixture = try Fixture.withoutHistory();
    defer fixture.deinit();
    fixture.cover = false;
    // Git is told to leave everything out, so there is nothing for a checkpoint.
    try fixture.session.project.writeFile(".gitignore", "*\n");
    try clickTag(&harness, &fixture, chat_pane.history_start_tag);
    try harness.settle(&fixture, 2);
    try expect(try shows(&harness, &fixture, "Git could not make the first checkpoint"));
    try expectEqual(@as(usize, 0), try sheetFindings(&harness, &fixture, "it could not begin"));

    // The project is as it was, so the next click begins anew.
    try fixture.session.project.writeFile(".gitignore", ".zigame/\n");
    try clickTag(&harness, &fixture, chat_pane.history_start_tag);
    try expectEqual(@as(usize, 1), fixture.pane.history.rows.len);

    // Somebody's history is in there, so nothing offers to begin another.
    const head = try std.fs.path.join(allocator, &.{ fixture.root, ".git", "HEAD" });
    defer allocator.free(head);
    try std.Io.Dir.cwd().deleteFile(std.testing.io, head);
    fixture.pane.history_revision = null;
    try harness.settle(&fixture, 3);
    try expect(!fixture.pane.history_missing);
    try expect(try shows(&harness, &fixture, "git could not read the history"));
}

test "a rollback card that deletes a file lints clean at 1.0 and 1.75, before and after its choice" {
    // The Phase 16 gate was the first test to lint this card with a deletion
    // on it, and found its two rows of buttons measured as a column against
    // the header's title (`ui_lint.column`: "Keep them aside" 66.86 px and the
    // footer's spacer 44 px off the title's edge at 175 %).
    if (!hasGit()) return error.SkipZigTest;
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(560 * scale), @intFromFloat(760 * scale));
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init();
        defer fixture.deinit();
        fixture.cover = false;
        // A script the later checkpoint added, so rolling back past it deletes it.
        try fixture.session.project.writeFile("scripts/spin.lua", "function on_update(self, dt) end\n");
        const added = try fixture.session.ops().checkpoint(allocator, .{ .summary = "add a script", .kind = .agent_turn });
        Session.freeCheckpointResult(allocator, added);

        // Filter to "add a crate", press its Roll back.
        try clickTag(&harness, &fixture, ChatPane.history_filter_tag);
        try harness.open();
        try harness.typeText("crate");
        fixture.draw();
        try harness.close();
        try clickText(&harness, &fixture, "Roll back");
        var card_index: ?usize = null;
        for (fixture.pane.convo.entries.items, 0..) |entry, index| {
            if (entry == .history_confirm) card_index = index;
        }
        const card = &fixture.pane.convo.entries.items[card_index orelse return error.NoCard].history_confirm;
        try expect(card.needs_deleted);

        for ([_]bool{ false, true }) |chosen| {
            if (chosen) try clickText(&harness, &fixture, "Keep them aside");
            try harness.open();
            try harness.moveTo(1, 1);
            fixture.draw();
            try harness.close();
            try harness.settle(&fixture, 3);
            var lint = try harness.lintUi(&fixture, allocator);
            defer lint.findings.deinit();
            defer lint.dump.deinit();
            var ours: usize = 0;
            for (lint.findings.items) |finding| {
                if (!chat_pane.ownsSourceFile(finding.src_file)) continue;
                std.debug.print("rollback card @{d} (chosen: {}): {s}:{d} {s}: {s}\n", .{ scale, chosen, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
                ours += 1;
            }
            try expectEqual(@as(usize, 0), ours);
        }
        try expect(card.ready());
    }
}

/// The findings of one frame of the sheet, leaving out the `column` findings
/// the sheet's rows have always carried (`checkpoint_summary_tests.zig` says
/// why), printed with their lines.
fn sheetFindings(harness: *harness_mod.Harness, fixture: *Fixture, label: []const u8) !usize {
    try harness.open();
    try harness.moveTo(1, 1);
    fixture.draw();
    try harness.close();
    try harness.settle(fixture, 3);
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    var counted: usize = 0;
    for (lint.findings.items) |finding| {
        const known_column = finding.rule == .column and (chat_pane.ownsSourceFile(finding.src_file) or std.mem.endsWith(u8, finding.src_file, "tabs.zig"));
        if (known_column) continue;
        std.debug.print("{s} @{d}: {s}:{d} {s}: {s}\n", .{ label, harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        counted += 1;
    }
    // And every sentence on the sheet is whole (`ui_lint.wordsCut`): the Forks
    // tab's explanations were labels, cut with "…" in the 560 px chat at 13 px.
    for (lint.dump.frame.widgets) |*widget| {
        if (!widget.visible) continue;
        const cut = @import("ui_lint.zig").wordsCut(lint.dump.frame.widgets, widget);
        if (cut == 0) continue;
        std.debug.print("{s} @{d}: \"{s}\" at {s}:{d} is cut by {d:.2} px\n", .{ label, harness.scale, widget.text[0..@min(widget.text.len, 60)], widget.src_file, widget.src_line, cut });
        counted += 1;
    }
    return counted;
}

test "the kept-aside row and the inline name field sit on their rows' centre lines at 1.0 and 1.75" {
    // Neither had been linted before the Phase 16 gate opened both: the aside
    // row's Restore sat 11.71 px above its row's centre, the name field's
    // check and cross 4 px above theirs (at 175 %).
    if (!hasGit()) return error.SkipZigTest;
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(560 * scale), @intFromFloat(760 * scale));
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init();
        defer fixture.deinit();
        fixture.cover = false;
        const ops = fixture.session.ops();
        // A kept-aside set: a script, then a rollback past it that keeps it.
        try fixture.session.project.writeFile("scripts/spin.lua", "function on_update(self, dt) end\n");
        const added = try ops.checkpoint(allocator, .{ .summary = "add a script", .kind = .agent_turn });
        Session.freeCheckpointResult(allocator, added);
        {
            const log = try ops.history(allocator, .{});
            defer log.deinit();
            var target: ?[]const u8 = null;
            for (log.checkpoints) |checkpoint| {
                if (std.mem.eql(u8, checkpoint.caption, "add a crate")) target = checkpoint.id;
            }
            const rolled = try ops.rollback(allocator, .{ .id = target orelse return error.NoCrate, .choices = .{ .deleted = .keep_aside } });
            rolled.deinit();
        }
        fixture.pane.sheet = .{ .tab = .checkpoints };
        try harness.settle(&fixture, 3);
        try expect(fixture.pane.aside.len == 1);
        try expectEqual(@as(usize, 0), try sheetFindings(&harness, &fixture, "the kept-aside row"));

        try clickTag(&harness, &fixture, "history_row_version");
        try expect(fixture.pane.sheet.?.naming != null);
        try expectEqual(@as(usize, 0), try sheetFindings(&harness, &fixture, "the name field"));
    }
}

test "the Versions and Forks tabs sit on the 4 px grid at 1.0 and 1.75, on the main line and on a fork" {
    // No test had linted either tab before the Phase 16 gate opened Forks:
    // each row stacked its lines 2 px apart (`space_3xs`), 1.71 and 2.29 px
    // off the grid at 175 %.
    if (!hasGit()) return error.SkipZigTest;
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(560 * scale), @intFromFloat(760 * scale));
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init();
        defer fixture.deinit();
        fixture.cover = false;
        const ops = fixture.session.ops();
        const named = try ops.saveVersion(allocator, .{ .name = "before the boss fight", .at = null });
        allocator.free(named);
        const slug = try ops.fork(allocator, .{ .name = "try it", .from = null });
        allocator.free(slug);

        fixture.pane.sheet = .{ .tab = .versions };
        try harness.settle(&fixture, 3);
        try expectEqual(@as(usize, 0), try sheetFindings(&harness, &fixture, "Versions"));
        fixture.pane.sheet = .{ .tab = .forks };
        try harness.settle(&fixture, 3);
        try expectEqual(@as(usize, 0), try sheetFindings(&harness, &fixture, "Forks, on the main line"));
        const onto = try ops.switchTo(allocator, .{ .fork = "try-it", .choices = .{} });
        onto.deinit();
        try harness.settle(&fixture, 3);
        try expectEqual(@as(usize, 0), try sheetFindings(&harness, &fixture, "Forks, on the fork"));
    }
}

/// The label of the sheet's tab that says `caption` (the design system's
/// `tabs.zig` draws it).
fn tabLabel(dump: *const ui_dump.Dump, caption: []const u8) !*const ui_lint.Widget {
    for (dump.frame.widgets) |*widget| {
        if (std.mem.eql(u8, widget.src_file, "tabs.zig") and std.mem.eql(u8, widget.text, caption)) return widget;
    }
    return error.TabMissing;
}

/// Whether the whole of the tab that says `caption` is inside the viewport
/// of the scroll area its row is drawn in.
fn tabInView(dump: *const ui_dump.Dump, caption: []const u8) !bool {
    const widgets = dump.frame.widgets;
    const tab = widgets[(try tabLabel(dump, caption)).parent.?];
    var at = tab.parent;
    const viewport = while (at) |index| : (at = widgets[index].parent) {
        if (std.mem.eql(u8, widgets[index].name, "ScrollContainer")) break widgets[index].physical;
    } else return error.TabsDoNotScroll;
    return tab.physical.x >= viewport.x - 0.5 and tab.physical.right() <= viewport.right() + 0.5;
}

test "in a column narrower than its tabs, every tab's caption is whole and Tab brings Forks into view" {
    // At 1.0 with the interface at 150 % the chat column was 4 px short of
    // the three tabs and "Forks" read "For…" (`ui_lint.wordsCut`,
    // 2026-12-11). A 240 px column is far shorter than the row.
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 240, 700);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.cover = false;
    try harness.settle(&fixture, 3);

    var forks_tab: u64 = 0;
    {
        var lint = try harness.lintUi(&fixture, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        for ([_][]const u8{ "Checkpoints", "Versions", "Forks" }) |caption| {
            const label = try tabLabel(&lint.dump, caption);
            try expectEqual(@as(f32, 0), ui_lint.wordsCut(lint.dump.frame.widgets, label));
        }
        const forks = try tabLabel(&lint.dump, "Forks");
        forks_tab = lint.dump.frame.widgets[forks.parent.?].id;
        // Whole, but past the column's edge until the row scrolls.
        try expect(!try tabInView(&lint.dump, "Forks"));
    }

    // Tab walks the sheet's stops until Forks has the keyboard…
    var presses: usize = 0;
    while (presses < 40) : (presses += 1) {
        const focused = harness.window().subwindows.focused() orelse return error.NoFocusedSubwindow;
        if (focused.focused_widget_id) |id| {
            if (id.asU64() == forks_tab) break;
        }
        try harness.open();
        try harness.pressKey(.tab);
        fixture.draw();
        try harness.close();
    } else return error.ForksNeverFocused;
    try harness.settle(&fixture, 3);

    // …and the row has scrolled to show all of it.
    var dump = try ui_dump.captureUi(allocator, &harness, &fixture, .{});
    defer dump.deinit();
    try expect(try tabInView(&dump, "Forks"));
}

test "on a fork, the Forks tab offers the main line back through the confirmation card" {
    // The Phase 16 gate: "switch between the two". The tab listed only the
    // forks, so once a person switched to one there was no row — and no op —
    // to come back with.
    if (!hasGit()) return error.SkipZigTest;
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(560 * scale), @intFromFloat(760 * scale));
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init();
        defer fixture.deinit();
        fixture.cover = false;
        const ops = fixture.session.ops();
        const slug = try ops.fork(allocator, .{ .name = "try it", .from = null });
        allocator.free(slug);
        const onto = try ops.switchTo(allocator, .{ .fork = "try-it", .choices = .{} });
        onto.deinit();
        // The fork's own turn: a script the main line does not have.
        try fixture.session.project.writeFile("scripts/spin.lua", "function on_update(self, dt) end\n");
        const made = try ops.checkpoint(allocator, .{ .summary = "the fork's script", .kind = .agent_turn });
        Session.freeCheckpointResult(allocator, made);

        fixture.pane.sheet = .{ .tab = .forks };
        try harness.settle(&fixture, 3);
        // Only the main line's row offers Switch: the fork's row is the one
        // the tree is on (Make main line).
        try clickText(&harness, &fixture, "Switch");
        var card_index: ?usize = null;
        for (fixture.pane.convo.entries.items, 0..) |entry, index| {
            if (entry == .history_confirm) card_index = index;
        }
        const card = &fixture.pane.convo.entries.items[card_index orelse return error.NoCard].history_confirm;
        try expectEqual(@as(usize, 1), card.deleted.len);
        try expectEqualStrings("scripts/spin.lua", card.deleted[0]);
        try clickText(&harness, &fixture, "Delete 1 file");
        try clickText(&harness, &fixture, "Switch");
        try expect(card.answered);

        const branch = try git_process.run(allocator, std.testing.io, fixture.root, &.{ "git", "symbolic-ref", "--short", "HEAD" });
        defer allocator.free(branch.stdout);
        defer allocator.free(branch.stderr);
        try expectEqualStrings("master", std.mem.trim(u8, branch.stdout, " \r\n"));
        try expect(!fixture.session.project.exists("scripts/spin.lua"));
    }
}

/// One cycle of this file's fixture: a window on the shared device, the real
/// chat pane with the sheet over it, then both given back.
fn sheetCycle(fixture: *Fixture) !void {
    var harness = try harness_mod.openShared(allocator, 520, 700);
    defer harness.deinit();
    harness.drawn = true;
    try harness.settle(fixture, 3);
    try expect(harness.picture == .whole);
}

test "the sheet's frames give the shared device back" {
    // The chat column, the message list and the floating sheet over it, on the
    // one device the whole binary shares: what this file leaves behind is paid
    // for by a later, innocent test (docs/TESTING.md). One fixture, four harness cycles, and a flat census.
    if (!hasGit()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    var fixture = try Fixture.init();
    defer fixture.deinit();

    try sheetCycle(&fixture);
    const guard = headless.CensusGuard.take(device.instance);
    for (0..3) |_| try sheetCycle(&fixture);
    try guard.expectFlat("three /history sheet harness cycles");
}

/// Every text the frame draws, joined — what a person could read on it.
fn frameText(harness: *harness_mod.Harness, fixture: *Fixture) ![]u8 {
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    for (lint.dump.frame.widgets) |widget| {
        if (widget.text.len == 0) continue;
        try out.writer.writeAll(widget.text);
        try out.writer.writeAll("\n");
    }
    return out.toOwnedSlice();
}

/// The frame as a picture for `.zig-cache/ui-review/`.
fn writeReview(harness: *harness_mod.Harness, name: []const u8) !void {
    const pixels = try harness.readback(allocator);
    defer allocator.free(pixels);
    var path: [96]u8 = undefined;
    try ui_dump.writeShot(allocator, .{ .width = harness.width, .height = harness.height, .pixels = pixels }, try std.fmt.bufPrint(&path, ".zig-cache/ui-review/{s}-{d}.png", .{ name, harness.scale }));
}

test "a rollback over a file that no checkpoint holds names it on the card and in the chat, and says where it is" {
    if (!hasGit()) return error.SkipZigTest;
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(560 * scale), @intFromFloat(760 * scale));
        defer harness.deinit();
        harness.scale = scale;
        harness.drawn = true;
        var fixture = try Fixture.init();
        defer fixture.deinit();
        fixture.cover = false;
        const project = &fixture.session.project;
        try project.writeFile("shopping.txt", "of the history\n");
        Session.freeCheckpointResult(allocator, try fixture.session.ops().checkpoint(allocator, .{ .summary = "write down the shopping", .kind = .agent_turn }));
        const place = try project.resolve(allocator, "shopping.txt");
        defer allocator.free(place);
        try std.Io.Dir.cwd().deleteFile(std.testing.io, place);
        Session.freeCheckpointResult(allocator, try fixture.session.ops().checkpoint(allocator, .{ .summary = "it is done", .kind = .agent_turn }));
        try project.writeFile("shopping.txt", "for this person alone\n");

        try clickTag(&harness, &fixture, ChatPane.history_filter_tag);
        try harness.open();
        try harness.typeText("write down");
        fixture.draw();
        try harness.close();
        try clickText(&harness, &fixture, "Roll back");
        {
            const card = try frameText(&harness, &fixture);
            defer allocator.free(card);
            errdefer std.debug.print("@{d}, the card:\n{s}\n", .{ scale, card });
            try expect(std.mem.indexOf(u8, card, "Yours, in no checkpoint: kept aside, 22 B (1)\nshopping.txt") != null);
            try writeReview(&harness, "history-written-over-card");
        }
        try clickText(&harness, &fixture, "Roll back");
        const said = for (fixture.pane.convo.entries.items) |entry| switch (entry) {
            .system => |system| if (std.mem.startsWith(u8, system.text, "Rolled back to")) break system.text,
            else => {},
        } else return error.NoRollbackNote;
        errdefer std.debug.print("@{d}: \"{s}\"\n", .{ scale, said });
        try expect(std.mem.indexOf(u8, said, " · shopping.txt was in no checkpoint, and the history has another one there · files kept aside: open /history") != null);
        try harness.settle(&fixture, 4);
        try writeReview(&harness, "history-written-over-note");
        // The list there has the set.
        fixture.pane.sheet = .{ .tab = .checkpoints };
        try harness.settle(&fixture, 4);
        try expectEqual(@as(usize, 1), fixture.pane.aside.len);
        try expectEqualStrings("1 file that was in no checkpoint", fixture.pane.aside[0].summary);
        try writeReview(&harness, "history-written-over-list");
    }
}

/// A wide chat, and the one of a window of 1600 at 175 %.
const chat_widths = [_]f32{ 560, 348 };

/// Whether a visible label has `words` in it and room for all it says.
fn isWhole(harness: *harness_mod.Harness, fixture: *Fixture, words: []const u8) !bool {
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    for (lint.dump.frame.widgets) |*widget| {
        if (widget.visible and std.mem.indexOf(u8, widget.text, words) != null) return @import("ui_lint.zig").labelCut(widget) < 0.5;
    }
    return false;
}

test "the kept sets say what they take, one and together, and one is deleted after its card has asked" {
    if (!hasGit()) return error.SkipZigTest;
    // In the narrow one a row read "1 file that was i…" beside its Delete, and not which file.
    for (chat_widths) |width| for ([_]f32{ 1, 1.75 }) |scale| {
        errdefer std.debug.print("in a chat {d} wide at {d}\n", .{ width, scale });
        var harness = try harness_mod.openShared(allocator, @intFromFloat(width * scale), @intFromFloat(760 * scale));
        defer harness.deinit();
        harness.scale = scale;
        harness.drawn = true;
        var fixture = try Fixture.init();
        defer fixture.deinit();
        fixture.cover = false;
        const project = &fixture.session.project;
        try project.writeFile(".zigame/aside/9b88417/files/cache/world.bin", "a great deal\n");
        try project.writeFile(".zigame/aside/9b88417/manifest.json",
            \\{"zigame_aside":1,"id":"9b88417","reason":"written over","target":"a","from":"b","created":1784390401,"files":[{"path":"cache/world.bin","size":1503238553}]}
        );
        try project.writeFile(".zigame/aside/ffa9c72/files/scripts/spin.lua", "-- mine\n");
        try project.writeFile(".zigame/aside/ffa9c72/manifest.json",
            \\{"zigame_aside":1,"id":"ffa9c72","reason":"discarded","target":"a","from":"b","created":1784390400,"files":[{"path":"scripts/spin.lua","size":1048576}]}
        );
        fixture.pane.sheet = .{ .tab = .checkpoints };
        try harness.settle(&fixture, 4);
        try expectEqual(@as(usize, 2), fixture.pane.aside.len);
        try expect(try shows(&harness, &fixture, "2 sets kept aside: 1.4 GB. They stay until you restore or delete them."));
        for ([_][]const u8{ "1.4 GB · ", " · 9b88417", "cache/world.bin", "1.0 MB · ", " · ffa9c72", "scripts/spin.lua" }) |words| {
            errdefer std.debug.print("cut: {s}\n", .{words});
            try expect(try isWhole(&harness, &fixture, words));
        }
        try expectEqual(@as(usize, 0), try sheetFindings(&harness, &fixture, "two kept-aside rows"));
        try writeReview(&harness, if (width < 500) "history-aside-sizes-narrow" else "history-aside-sizes");

        // The last row is the older set. Nothing goes before the card is answered.
        try clickText(&harness, &fixture, "Delete");
        {
            const card = try frameText(&harness, &fixture);
            defer allocator.free(card);
            errdefer std.debug.print("@{d}, the card:\n{s}\n", .{ scale, card });
            for ([_][]const u8{ "Delete 1.0 MB kept aside as ffa9c72", "this can't be undone", "scripts/spin.lua" }) |words| try expect(std.mem.indexOf(u8, card, words) != null);
        }
        try expectEqual(@as(usize, 0), try sheetFindings(&harness, &fixture, "the card before a set is deleted"));
        try writeReview(&harness, if (width < 500) "history-aside-delete-narrow" else "history-aside-delete");
        try expect(project.exists(".zigame/aside/ffa9c72/files/scripts/spin.lua"));
        try clickText(&harness, &fixture, "Delete");
        try expectEqualStrings("Deleted 1 file, 1.0 MB, kept aside as ffa9c72", lastSystem(&fixture));
        try expect(!project.exists(".zigame/aside/ffa9c72"));
        try expect(project.exists(".zigame/aside/9b88417/files/cache/world.bin"));
        fixture.pane.sheet = .{ .tab = .checkpoints };
        try harness.settle(&fixture, 4);
        try expectEqual(@as(usize, 1), fixture.pane.aside.len);
        try expect(!try shows(&harness, &fixture, "sets kept aside"));
    };
}

test "the card says how much a Discard would keep aside, before it is chosen" {
    if (!hasGit()) return error.SkipZigTest;
    for (chat_widths) |width| for ([_]f32{ 1, 1.75 }) |scale| {
        errdefer std.debug.print("in a chat {d} wide at {d}\n", .{ width, scale });
        var harness = try harness_mod.openShared(allocator, @intFromFloat(width * scale), @intFromFloat(760 * scale));
        defer harness.deinit();
        harness.scale = scale;
        harness.drawn = true;
        var fixture = try Fixture.init();
        defer fixture.deinit();
        fixture.cover = false;
        const project = &fixture.session.project;
        try project.writeFile("scripts/spin.lua", "-- 1\n");
        Session.freeCheckpointResult(allocator, try fixture.session.ops().checkpoint(allocator, .{ .summary = "write down a script", .kind = .agent_turn }));
        try project.writeFile("scripts/spin.lua", "-- 2\n");
        Session.freeCheckpointResult(allocator, try fixture.session.ops().checkpoint(allocator, .{ .summary = "a better one", .kind = .agent_turn }));
        const by_hand: [1400]u8 = @splat('-');
        try project.writeFile("scripts/spin.lua", &by_hand);
        try clickTag(&harness, &fixture, ChatPane.history_filter_tag);
        try harness.open();
        try harness.typeText("write down");
        fixture.draw();
        try harness.close();
        try clickText(&harness, &fixture, "Roll back");
        const card = try frameText(&harness, &fixture);
        defer allocator.free(card);
        errdefer std.debug.print("@{d}, the card:\n{s}\n", .{ scale, card });
        try expect(std.mem.indexOf(u8, card, "Unsaved edits, 1.4 kB (1)\nscripts/spin.lua") != null);
        try expect(std.mem.indexOf(u8, card, "Discarded files are moved into .zigame/aside/, where they stay; /history can restore or delete them.") != null);
        try expectEqual(@as(usize, 0), try sheetFindings(&harness, &fixture, "the card with unsaved edits"));
        try writeReview(&harness, if (width < 500) "history-discard-card-narrow" else "history-discard-card");
    };
}

test "the card says that Save first takes a new file into the checkpoint, and does not keep it aside" {
    if (!hasGit()) return error.SkipZigTest;
    for (chat_widths) |width| for ([_]f32{ 1, 1.75 }) |scale| {
        errdefer std.debug.print("in a chat {d} wide at {d}\n", .{ width, scale });
        var harness = try harness_mod.openShared(allocator, @intFromFloat(width * scale), @intFromFloat(760 * scale));
        defer harness.deinit();
        harness.scale = scale;
        harness.drawn = true;
        var fixture = try Fixture.init();
        defer fixture.deinit();
        fixture.cover = false;
        const project = &fixture.session.project;
        try project.writeFile("plan.txt", "of the history\n");
        try project.writeFile("scripts/spin.lua", "-- 1\n");
        Session.freeCheckpointResult(allocator, try fixture.session.ops().checkpoint(allocator, .{ .summary = "write down a plan", .kind = .agent_turn }));
        const place = try project.resolve(allocator, "plan.txt");
        defer allocator.free(place);
        try std.Io.Dir.cwd().deleteFile(std.testing.io, place);
        try project.writeFile("scripts/spin.lua", "-- 2\n");
        Session.freeCheckpointResult(allocator, try fixture.session.ops().checkpoint(allocator, .{ .summary = "a better one", .kind = .agent_turn }));
        try project.writeFile("scripts/spin.lua", "-- by hand\n");
        try project.writeFile("plan.txt", "a new one by hand\n");
        try clickTag(&harness, &fixture, ChatPane.history_filter_tag);
        try harness.open();
        try harness.typeText("write down");
        fixture.draw();
        try harness.close();
        try clickText(&harness, &fixture, "Roll back");
        {
            const card = try frameText(&harness, &fixture);
            defer allocator.free(card);
            errdefer std.debug.print("@{d}, the card:\n{s}\n", .{ scale, card });
            try expect(std.mem.indexOf(u8, card, "Yours, in no checkpoint: kept aside, 18 B (1)\nplan.txt") != null);
        }
        try clickText(&harness, &fixture, "Save first");
        {
            const card = try frameText(&harness, &fixture);
            defer allocator.free(card);
            errdefer std.debug.print("@{d}, the card:\n{s}\n", .{ scale, card });
            try expect(std.mem.indexOf(u8, card, "Yours, new: saved first with your edits, 18 B (1)\nplan.txt") != null);
            try expect(std.mem.indexOf(u8, card, "kept aside") == null);
            try expectEqual(@as(usize, 0), try sheetFindings(&harness, &fixture, "the card with Save first"));
            try writeReview(&harness, if (width < 500) "history-saved-first-card-narrow" else "history-saved-first-card");
        }
        try clickText(&harness, &fixture, "Roll back");
        const sets = try fixture.session.ops().listAside(allocator);
        defer sets.deinit();
        try expectEqual(@as(usize, 0), sets.items.len);
        const now = try project.readFile(allocator, "plan.txt", 100);
        defer allocator.free(now);
        try std.testing.expectEqualStrings("of the history\n", now);
    };
}

test "a rollback that keeps files aside points at /history's Restore, never at the command line" {
    // The clean-account live gate (48-rolled-back.png): "Rolled back to … —
    // files kept aside; put them back with `zigame aside restore` 9b88417". A
    // person who has never opened a terminal is not sent to one.
    if (!hasGit()) return error.SkipZigTest;
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(560 * scale), @intFromFloat(760 * scale));
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init();
        defer fixture.deinit();
        fixture.cover = false;
        try fixture.session.project.writeFile("scripts/spin.lua", "function on_update(self, dt) end\n");
        const added = try fixture.session.ops().checkpoint(allocator, .{ .summary = "add a script", .kind = .agent_turn });
        Session.freeCheckpointResult(allocator, added);

        try clickTag(&harness, &fixture, ChatPane.history_filter_tag);
        try harness.open();
        try harness.typeText("crate");
        fixture.draw();
        try harness.close();
        try clickText(&harness, &fixture, "Roll back");
        try clickText(&harness, &fixture, "Keep them aside");
        {
            const card = try frameText(&harness, &fixture);
            defer allocator.free(card);
            if (std.mem.indexOf(u8, card, "zigame aside restore") != null) {
                std.debug.print("@{d}: the rollback card sends the person to the command line\n", .{scale});
                return error.CommandLineOnCard;
            }
            try expect(std.mem.indexOf(u8, card, "/history") != null);
        }
        try clickText(&harness, &fixture, "Roll back");

        var note: ?[]const u8 = null;
        for (fixture.pane.convo.entries.items) |entry| switch (entry) {
            .system => |system| if (std.mem.startsWith(u8, system.text, "Rolled back to")) {
                note = system.text;
            },
            else => {},
        };
        const said = note orelse return error.NoRollbackNote;
        if (std.mem.indexOf(u8, said, "zigame aside restore") != null) {
            std.debug.print("@{d}: \"{s}\"\n", .{ scale, said });
            return error.CommandLineInNote;
        }
        try expect(std.mem.indexOf(u8, said, "/history") != null);
        // And /history does list the set, with Restore.
        fixture.pane.sheet = .{ .tab = .checkpoints };
        try harness.settle(&fixture, 4);
        try expectEqual(@as(usize, 1), fixture.pane.aside.len);
    }
}
