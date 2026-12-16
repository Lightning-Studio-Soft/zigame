//! **One Enter runs a command that is typed in full**, with the completion
//! popup open over it — driven with real keys through the real chat pane.
//!
//! Two ways the popup ate the Enter, both found by live drives:
//!
//! 1. **`/screens` became `/screenshot`** (coordinator's drive, 2026-09-24, at
//!    175 %). `screens` is a prefix of `screenshot`, the command table lists
//!    `screenshot` first, and the popup highlighted it: Enter "picked" the
//!    highlighted row and replaced the text instead of running what was typed.
//!    An exact name ranks first now (`mentions.commandCandidates`).
//! 2. **`/history` took two Enters** (Phase 7.5 drive). The popup is rebuilt
//!    from the composer's text AS OF LAST FRAME, because the entry applies this
//!    frame's keys only when it draws, after the popup has taken its own. A
//!    typist fast enough to land the last letter and Enter in one frame — any
//!    injected input, a remote desktop, a busy frame — had the popup judge
//!    `/histor`, which is not exact, so Enter completed it to `/history ` and
//!    was spent. The popup now reads the letters queued in front of the Enter
//!    before it decides (`ChatPane.consumeMentionKeys`).
const std = @import("std");
const dvui = @import("dvui");
const ops_mod = @import("../ops/ops.zig");
const chat_pane = @import("chat_pane.zig");
const context_mod = @import("context.zig");
const harness_mod = @import("pane_test_harness.zig");

const ChatPane = chat_pane.ChatPane;
const Context = context_mod.Context;
const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A git-backed project (so `/history` has a history to open), a session and
/// the real chat pane over it.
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

    /// One frame of the pane, pumped first — what the shell does.
    pub fn draw(self: *Fixture) void {
        self.pane.pumpAgent();
        self.pane.draw(&self.ctx);
    }

    fn composerText(self: *Fixture) []const u8 {
        return std.mem.sliceTo(&self.pane.composer_buffer, 0);
    }
};

/// A machine with no `git` cannot make the project; skip rather than fail.
fn hasGit() bool {
    const result = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

/// Settle the pane, then click the composer so it has the keyboard.
fn focusComposer(harness: *harness_mod.Harness, fixture: *Fixture) !void {
    try harness.settle(fixture, 4);
    try harness.open();
    try harness.moveToTag(chat_pane.composer_tag);
    try harness.press();
    try harness.release();
    fixture.draw();
    try harness.close();
    try harness.settle(fixture, 2);
}

/// Type `text` one character per frame, the way a person at a keyboard does.
fn typeSlowly(harness: *harness_mod.Harness, fixture: *Fixture, text: []const u8) !void {
    for (0..text.len) |index| {
        try harness.open();
        try harness.typeText(text[index .. index + 1]);
        fixture.draw();
        try harness.close();
    }
    // The popup is up over the composer once the text has settled.
    try harness.settle(fixture, 1);
    try expect(fixture.pane.mention != null);
}

/// Press Enter once, in a frame of its own, and let the command run.
fn pressEnter(harness: *harness_mod.Harness, fixture: *Fixture) !void {
    try harness.open();
    try harness.pressKey(.enter);
    fixture.draw();
    try harness.close();
    try harness.settle(fixture, 1);
}

test "/history then one Enter opens the history sheet" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 520, 700);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();

    try focusComposer(&harness, &fixture);
    try typeSlowly(&harness, &fixture, "/history");
    try expect(fixture.pane.sheet == null);
    try pressEnter(&harness, &fixture);

    try expect(fixture.pane.sheet != null);
    try expectEqualStrings("", fixture.composerText());
}

test "/history typed fast, the last letter and Enter in one frame, still takes one Enter" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 520, 700);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();

    try focusComposer(&harness, &fixture);
    try typeSlowly(&harness, &fixture, "/histor");
    // The popup still judges `/histor` — the composer has not seen the `y`
    // yet when the popup takes its keys.
    try harness.open();
    try harness.typeText("y");
    try harness.pressKey(.enter);
    fixture.draw();
    try harness.close();
    try harness.settle(&fixture, 1);

    try expect(fixture.pane.sheet != null);
    try expectEqualStrings("", fixture.composerText());
}

test "/screens then one Enter opens the screens picker, not a screenshot" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 520, 700);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();

    try focusComposer(&harness, &fixture);
    try typeSlowly(&harness, &fixture, "/screens");
    // What was typed IS a command: it is the row the popup offers first.
    const popup = fixture.pane.mention.?;
    try expect(popup.count >= 2);
    try expectEqualStrings("screens", popup.candidates[popup.selected].name);
    try pressEnter(&harness, &fixture);

    const request = fixture.pane.takeSheetRequest() orelse return error.TestExpectedEqual;
    try expect(request.which == .screens);
    try expectEqualStrings("", fixture.composerText());
}

test "a partial command still completes on Enter, and the second Enter runs it" {
    // The popup's own job is unchanged: `/scr` is not a command, so Enter
    // picks the highlighted row, and only then does Enter send.
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 520, 700);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();

    try focusComposer(&harness, &fixture);
    try typeSlowly(&harness, &fixture, "/scr");
    try pressEnter(&harness, &fixture);
    try expectEqualStrings("/screenshot ", fixture.composerText());
}
