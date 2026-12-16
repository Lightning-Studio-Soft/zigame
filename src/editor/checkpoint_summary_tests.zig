//! **"What changed" on the checkpoint cards**, in a real dvui frame over a
//! real project with real git: a turn's
//! row says in words what the turn did and opens a list; a turn that made
//! checkpoints of its own is summarized from where it STARTED; the Keep card
//! says what was kept; a `/history` row — a direct edit's included — opens its
//! own list. Every surface is linted at 1.0 and 1.75, closed and open.
const std = @import("std");
const dvui = @import("dvui");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const chat_pane = @import("chat_pane.zig");
const conversation = @import("conversation.zig");
const context_mod = @import("context.zig");
const checkpoint_summary = @import("checkpoint_summary.zig");
const harness_mod = @import("pane_test_harness.zig");

const ChatPane = chat_pane.ChatPane;
const Context = context_mod.Context;
const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const scales = [_]f32{ 1.0, 1.75 };

/// A git project with its default scene, a session over it and the demo chat
/// pane — the same shape `history_sheet_tests.zig` drives.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    pane: ChatPane,
    ctx: Context,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = true });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        var pane = try ChatPane.initDemo(allocator, session);
        errdefer pane.deinit();
        return .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .pane = pane,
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

    /// One frame of the real pane, history refreshed first (what the shell does).
    pub fn draw(self: *Fixture) void {
        self.pane.pumpAgent();
        self.pane.draw(&self.ctx);
    }

    fn write(self: *Fixture, relative: []const u8, data: []const u8) !void {
        const path = try std.fs.path.join(allocator, &.{ self.root, relative });
        defer allocator.free(path);
        if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(std.testing.io, parent);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    }

    /// The newest checkpoint row that says what changed (the demo script's
    /// own scripted rows say nothing, and may land after ours).
    fn newestCheckpoint(self: *Fixture) ?*conversation.Checkpoint {
        var index = self.pane.convo.entries.items.len;
        while (index > 0) {
            index -= 1;
            switch (self.pane.convo.entries.items[index]) {
                .checkpoint => |*checkpoint| if (!checkpoint.changes.isEmpty()) return checkpoint,
                else => {},
            }
        }
        return null;
    }

    fn entity(self: *Fixture, name: []const u8) !api.Entity {
        return self.session.findEntityByName(name) orelse error.EntityMissing;
    }
};

fn hasGit() bool {
    const result = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

/// Press a tagged button in one frame and let the follow-up land.
fn clickTag(harness: *harness_mod.Harness, fixture: *Fixture, tag: []const u8) !void {
    try harness.settle(fixture, 3);
    try harness.open();
    try harness.moveToTag(tag);
    try harness.press();
    try harness.release();
    fixture.draw();
    try harness.close();
    try harness.settle(fixture, 1);
    // The pointer off every control, so no tooltip covers the next frame.
    try harness.open();
    try harness.moveTo(2, 2);
    fixture.draw();
    try harness.close();
}

/// Lint findings in the files these cards are drawn by, printed with lines.
fn lintFindings(harness: *harness_mod.Harness, fixture: *Fixture, label: []const u8, scale: f32) !usize {
    return lintFindingsExcept(harness, fixture, label, scale, null);
}

/// The same, leaving out one rule. The `/history` sheet's rows carry two
/// `column` findings that predate this feature — each row's top line and its
/// action row are two "rows" of one container to that rule, and their second
/// children are a thumbnail's caption and a spacer — so the sheet is held to
/// every OTHER rule, and to adding nothing when a row's list opens.
fn lintFindingsExcept(harness: *harness_mod.Harness, fixture: *Fixture, label: []const u8, scale: f32, skipped: ?@import("ui_lint.zig").Rule) !usize {
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.dump.deinit();
    defer lint.findings.deinit();
    var ours: usize = 0;
    for (lint.findings.items) |finding| {
        const mine = std.mem.endsWith(u8, finding.src_file, "checkpoint_summary.zig") or chat_pane.ownsSourceFile(finding.src_file);
        if (!mine) continue;
        if (skipped) |rule| {
            if (finding.rule == rule and chat_pane.ownsSourceFile(finding.src_file)) continue;
        }
        std.debug.print("what-changed lint ({s} @{d}): {s}:{d}: {s}: {s}\n", .{ label, scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        ours += 1;
    }
    return ours;
}

test "a turn's checkpoint row says what changed in words, and the list opens under it" {
    if (!hasGit()) return error.SkipZigTest;
    for (scales) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(520 * scale), @intFromFloat(760 * scale));
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init();
        defer fixture.deinit();
        try harness.settle(&fixture, 3);

        // What the turn did: a ball in the scene and a script for it.
        _ = try fixture.session.ops().spawn(.{ .name = "Ball", .components_json = "{\"Transform\":{\"position\":[0,3,0]}}" });
        try fixture.write("scripts/bounce.lua", "function on_update(self, dt) end\n");
        _ = try fixture.pane.checkpointTurn("Added a bouncing ball", "");
        // The list follows the newest entry, as it does when a live turn ends.
        fixture.pane.stick_to_bottom = true;

        const row = fixture.newestCheckpoint() orelse return error.NoCheckpointRow;
        try expectEqualStrings("Added Ball · new script bounce.lua", row.changes.headline);
        try expectEqual(@as(usize, 2), row.changes.count());
        try expectEqualStrings("+ Ball", row.changes.lines[0].text);
        try expectEqualStrings("+ scripts/bounce.lua", row.changes.lines[1].text);
        try expect(!row.expanded);

        try harness.settle(&fixture, 3);
        try expectEqual(@as(usize, 0), try lintFindings(&harness, &fixture, "row, closed", scale));

        // "2 changes" opens the list…
        try clickTag(&harness, &fixture, checkpoint_summary.toggle_tag);
        try expect(fixture.newestCheckpoint().?.expanded);
        try expectEqual(@as(usize, 0), try lintFindings(&harness, &fixture, "row, open", scale));
        // …and "Hide" closes it.
        try clickTag(&harness, &fixture, checkpoint_summary.toggle_tag);
        try expect(!fixture.newestCheckpoint().?.expanded);
    }
}

test "a turn that made checkpoints of its own is summarized from where the turn started" {
    // The agent may call `checkpoint` itself mid-turn; the turn's own commit
    // then holds only the rest. The row's label already counts the whole turn
    // (`turn_files_changed`), so its words must too.
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 520, 760);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try harness.settle(&fixture, 2);

    fixture.pane.noteTurnStart();
    _ = try fixture.session.ops().spawn(.{ .name = "Crate", .components_json = "{}" });
    const own = try fixture.session.ops().checkpoint(allocator, .{ .summary = "the agent's own checkpoint", .kind = .agent_turn });
    Session.freeCheckpointResult(allocator, own);
    try harness.settle(&fixture, 1);
    _ = try fixture.session.ops().spawn(.{ .name = "Lamp", .components_json = "{}" });
    _ = try fixture.pane.checkpointTurn("Added a crate and a lamp", "");

    const row = fixture.newestCheckpoint() orelse return error.NoCheckpointRow;
    try expectEqualStrings("Added Crate and Lamp", row.changes.headline);
}

test "the Keep card's checkpoint says what was kept" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 520, 760);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    _ = try fixture.session.ops().spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{\"position\":[1,2,3]}}" });
    const first = try fixture.session.ops().checkpoint(allocator, .{ .summary = "add a crate", .kind = .agent_turn });
    Session.freeCheckpointResult(allocator, first);
    try harness.settle(&fixture, 2);

    // One edit made while playing, where the drawer and the gizmo record it.
    fixture.session.play_changes.record(try fixture.entity("Crate"), "Transform", "{\"position\":[9,2,3]}");
    fixture.pane.offerKeepChanges(1);
    try clickTag(&harness, &fixture, ChatPane.keep_button_tag);

    const row = fixture.newestCheckpoint() orelse return error.NoCheckpointRow;
    try expectEqualStrings("Changed Crate's Transform", row.changes.headline);
    try expectEqualStrings("~ Crate · Transform.position: [1, 2, 3] → [9, 2, 3]", row.changes.lines[0].text);
}

test "a /history row opens what its checkpoint changed — a direct edit's too" {
    if (!hasGit()) return error.SkipZigTest;
    for (scales) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(560 * scale), @intFromFloat(760 * scale));
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init();
        defer fixture.deinit();
        _ = try fixture.session.ops().spawn(.{ .name = "Lamp", .components_json = "{\"Transform\":{\"position\":[0,4,0]}}" });
        const edit = try fixture.session.ops().checkpoint(allocator, .{ .summary = "nudge the lamp", .kind = .direct_edit });
        Session.freeCheckpointResult(allocator, edit);
        fixture.pane.sheet = .{ .tab = .checkpoints };
        try harness.settle(&fixture, 3);
        try expectEqual(@as(usize, 0), try lintFindingsExcept(&harness, &fixture, "/history row, closed", scale, .column));
        const closed_all = try lintFindings(&harness, &fixture, "/history row, closed (all rules)", scale);

        try clickTag(&harness, &fixture, ChatPane.history_row_changes_tag);
        const sheet = &(fixture.pane.sheet orelse return error.SheetClosed);
        try expect(sheet.changes_open != null);
        try expectEqualStrings("Added Lamp", fixture.pane.row_changes.headline);
        try expectEqual(@as(usize, 0), try lintFindingsExcept(&harness, &fixture, "/history row, open", scale, .column));
        // Opening a row's list adds nothing, under any rule.
        try expectEqual(closed_all, try lintFindings(&harness, &fixture, "/history row, open (all rules)", scale));

        // The same button closes it.
        try clickTag(&harness, &fixture, ChatPane.history_row_changes_tag);
        try expect(fixture.pane.sheet.?.changes_open == null);
    }
}

test "the project's first checkpoint is summarized against nothing, not left blank" {
    // `<id>^` has no parent there; the empty tree stands in for it.
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const log = try fixture.session.ops().history(allocator, .{});
    defer log.deinit();
    const first = log.checkpoints[log.checkpoints.len - 1];
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const summary = checkpoint_summary.compute(fixture.session.ops(), allocator, arena.allocator(), "", first.id);
    try expect(!summary.isEmpty());
    try expect(std.mem.indexOf(u8, summary.headline, "new scene main.json") != null);
}
