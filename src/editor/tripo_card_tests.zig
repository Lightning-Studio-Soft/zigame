//! **The Tripo card, as a person meets it**,
//! at 1.0 and at 1.75, measured as numbers (`ui lint`,
//! the dump's texts and tags) with a review PNG of each state under
//! `.zig-cache/ui-review/`:
//!
//! - sending (held at its first call), Tripo making it at 40 %, cancelled by
//!   a click on Cancel (the card says the credits are not refunded), asked
//!   again, made, downloaded, closed;
//! - a task Tripo could not make: its reason, and nothing spent;
//! - the chat pane steps the jobs once a frame, draws the card, and the
//!   agent's next turn is told once what came to rest.
//!
//! The fake Tripo answers every call: nothing reaches the network.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const ops = @import("../ops/ops.zig");
const tripo_card = @import("tripo_card.zig");
const tripo_background = @import("../ops/tripo_background.zig");
const fixtures = @import("../ops/tripo_ops_tests.zig");
const chat_pane = @import("chat_pane.zig");
const Context = @import("context.zig").Context;
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const headless = @import("../gpu/headless.zig");
const Patience = @import("../harness/patience.zig").Patience;

const Session = ops.Session;
const Fixture = fixtures.Fixture;
const Harness = harness_mod.Harness;
const Phase = tripo_background.Phase;
const ChatPane = chat_pane.ChatPane;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const scales = [_]f32{ 1, 1.75 };
const column_width: f32 = 560;
const column_height: f32 = 720;

/// The card alone in a chat-wide column, as the transcript draws it.
const Body = struct {
    card: *tripo_card.TripoCard,
    session: *Session,

    pub fn draw(self: *Body) void {
        var column = dvui.box(@src(), .{ .dir = .vertical, .gap = ds.tokens.current.space_md }, .{
            .expand = .both,
            .padding = ds.padding(ds.tokens.current.space_md),
        });
        defer column.deinit();
        self.card.draw(self.session);
    }
};

fn openHarness(scale: f32) !Harness {
    var harness = try harness_mod.openShared(allocator, @intFromFloat(@round(column_width * scale)), @intFromFloat(@round(column_height * scale)));
    harness.scale = scale;
    return harness;
}

/// Pump the card (as the chat pane does each frame) until `name` has no
/// step under way, however late the leg's thread ends.
fn settleJobs(card: *tripo_card.TripoCard, session: *Session, name: []const u8) void {
    card.pump(session);
    var patience: Patience = .start(io, "the Tripo job's step");
    while (session.tripo_jobs.find(name)) |job| {
        if (job.leg == null) return;
        _ = patience.due();
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
        card.pump(session);
    }
}

/// Lint the card's frame: no finding, and every text `wanted` on it.
/// Returns whether each tag in `tags` was drawn.
fn expectCard(harness: *Harness, body: *Body, label: []const u8, wanted: []const []const u8, tags: []const []const u8, missing: []const []const u8) !void {
    try harness.settle(body, 3);
    var lint = try harness.lintUi(body, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    for (lint.findings.items) |finding| {
        std.debug.print("tripo card ({s}) @{d}: {s}:{d} {s}: {s}\n", .{ label, harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
    }
    try expectEqual(@as(usize, 0), lint.findings.items.len);
    for (wanted) |text| {
        if (!shows(lint.dump.frame, text)) {
            std.debug.print("tripo card ({s}) @{d}: no widget shows \"{s}\"\n", .{ label, harness.scale, text });
            return error.TextMissing;
        }
    }
    for (tags) |tag| {
        if (tagged(lint.dump.frame, tag) == null) {
            std.debug.print("tripo card ({s}) @{d}: \"{s}\" not drawn\n", .{ label, harness.scale, tag });
            return error.TagMissing;
        }
    }
    for (missing) |tag| {
        if (tagged(lint.dump.frame, tag) != null) {
            std.debug.print("tripo card ({s}) @{d}: \"{s}\" drawn\n", .{ label, harness.scale, tag });
            return error.TagDrawn;
        }
    }
    // Every button sits inside its card.
    const card = tagged(lint.dump.frame, tripo_card.card_tag) orelse return error.TagMissing;
    for ([_][]const u8{ tripo_card.cancel_tag, tripo_card.again_tag, tripo_card.close_tag }) |tag| {
        const button = tagged(lint.dump.frame, tag) orelse continue;
        try expect(button.border.x >= card.border.x and button.border.x + button.border.w <= card.border.x + card.border.w + 0.5);
        try expect(button.border.y >= card.border.y and button.border.y + button.border.h <= card.border.y + card.border.h + 0.5);
    }
}

fn shows(frame: ui_lint.Frame, text: []const u8) bool {
    for (frame.widgets) |widget| {
        if (std.mem.indexOf(u8, widget.text, text) != null) return true;
    }
    return false;
}

fn tagged(frame: ui_lint.Frame, tag: []const u8) ?ui_lint.Widget {
    for (frame.widgets) |widget| {
        if (std.mem.eql(u8, widget.tag, tag)) return widget;
    }
    return null;
}

fn writeReview(harness: *Harness, body: *Body, name: []const u8) !void {
    try harness.settle(body, 2);
    const pixels = try headless.readback(allocator, harness.device.instance, harness.device.device, harness.device.queue, &harness.target);
    defer allocator.free(pixels);
    var path: [96]u8 = undefined;
    const scale_name: []const u8 = if (harness.scale == 1) "100" else "175";
    try ui_dump.writeShot(allocator, .{ .width = harness.width, .height = harness.height, .pixels = pixels }, try std.fmt.bufPrint(&path, ".zig-cache/ui-review/tripo-card-{s}-{s}.png", .{ name, scale_name }));
}

/// Press and release on a tagged button in one frame; the card applies it
/// on its next pump.
fn click(harness: *Harness, body: *Body, tag: []const u8) !void {
    try harness.settle(body, 2);
    try harness.open();
    errdefer harness.close() catch {};
    try harness.moveToTag(tag);
    try harness.press();
    try harness.release();
    body.draw();
    try harness.close();
    body.card.pump(body.session);
}

test "the Tripo card follows a job from its pictures to its model, and its Cancel says it cannot refund" {
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var fixture: Fixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        try fixture.setKey("tsk_test_key");
        try fixture.crate();
        const session = fixture.session;
        fixture.tripo.model_bytes = @embedFile("../assets/fixtures/Fox.glb");
        fixture.tripo.statuses = &.{ "running", "running", "success" };
        fixture.tripo.progresses = &.{ 40, 40, 100 };
        var card: tripo_card.TripoCard = .{};
        var body: Body = .{ .card = &card, .session = session };
        // The chat pane's pump makes the session a host that steps the jobs.
        card.pump(session);
        try expect(session.tripo_jobs.background());

        // Sending, held at its first call.
        fixture.tripo.hold.store(true, .release);
        // Let go on any failure, or closing the session waits on it forever.
        defer fixture.tripo.hold.store(false, .release);
        var sent = try fixture.generate(.{ .preset = "prop", .image = "art/refs/crate.png" });
        defer sent.deinit();
        try expectEqual(Phase.sending, session.tripo_jobs.find("crate").?.phase);
        try expectCard(&harness, &body, "sending", &.{ "Tripo · crate", "Sending: uploading picture 1 of 1", "Credits: about 60, held by Tripo once it creates the task.", "nothing is spent" }, &.{tripo_card.cancel_tag}, &.{ tripo_card.again_tag, tripo_card.close_tag });
        fixture.tripo.hold.store(false, .release);
        settleJobs(&card, session, "crate");

        // Tripo making it, at 40 %.
        session.tripo_host.now = fixtures.now + 3;
        settleJobs(&card, session, "crate");
        const job = session.tripo_jobs.find("crate").?;
        try expectEqual(Phase.generating, job.phase);
        try expectCard(&harness, &body, "generating", &.{ "Tripo is making it: running, 40 %", "Credits: about 60 held by Tripo for this task.", "It cannot refund the credits Tripo holds for it." }, &.{tripo_card.cancel_tag}, &.{tripo_card.close_tag});
        try writeReview(&harness, &body, "generating");

        // Cancel: no more polls, and the card says the credits stay held.
        try click(&harness, &body, tripo_card.cancel_tag);
        try expectEqual(Phase.cancelled, job.phase);
        const polls = fixture.tripo.polls;
        session.tripo_host.now = fixtures.now + 60;
        card.pump(session);
        try expectEqual(polls, fixture.tripo.polls);
        try expectCard(&harness, &body, "cancelled", &.{ "Cancelled", "Tripo may still finish it", "a Cancel does not refund them" }, &.{ tripo_card.again_tag, tripo_card.close_tag }, &.{tripo_card.cancel_tag});
        try writeReview(&harness, &body, "cancelled");

        // Ask again: one more look, then Tripo's pace again until it is made.
        try click(&harness, &body, tripo_card.again_tag);
        settleJobs(&card, session, "crate");
        try expectEqual(polls + 1, fixture.tripo.polls);
        session.tripo_host.now = fixtures.now + 120;
        settleJobs(&card, session, "crate");
        try expectEqual(Phase.ready, job.phase);
        try expectCard(&harness, &body, "ready", &.{ "Tripo made the model", "tripo_download", "Credits: 30 spent." }, &.{tripo_card.close_tag}, &.{ tripo_card.cancel_tag, tripo_card.again_tag });

        // The agent's tripo_download runs in the background too.
        var downloaded = try fixture.ops().tripoDownload(allocator, .{ .job = "crate" });
        defer downloaded.deinit();
        try expect(downloaded.running);
        settleJobs(&card, session, "crate");
        try expectEqual(Phase.downloaded, job.phase);
        try expectCard(&harness, &body, "downloaded", &.{ "Downloaded", "art/tripo/crate/crate.glb", "Credits: 30 spent." }, &.{tripo_card.close_tag}, &.{tripo_card.cancel_tag});
        try writeReview(&harness, &body, "downloaded");

        // Close: the card goes.
        try click(&harness, &body, tripo_card.close_tag);
        try expect(session.tripo_jobs.find("crate") == null);
        try harness.settle(&body, 2);
        try harness.open();
        body.draw();
        const gone = dvui.tagGet(tripo_card.card_tag) == null;
        try harness.close();
        try expect(gone);
    }
}

test "the Tripo card shows a task Tripo could not make with Tripo's reason, and nothing spent" {
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var fixture: Fixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        try fixture.setKey("tsk_test_key");
        try fixture.crate();
        const session = fixture.session;
        fixture.tripo.statuses = &.{"failed"};
        var card: tripo_card.TripoCard = .{};
        var body: Body = .{ .card = &card, .session = session };
        card.pump(session);
        var sent = try fixture.generate(.{ .preset = "prop", .image = "art/refs/crate.png" });
        defer sent.deinit();
        settleJobs(&card, session, "crate");
        session.tripo_host.now = fixtures.now + 3;
        settleJobs(&card, session, "crate");
        try expectEqual(Phase.ended, session.tripo_jobs.find("crate").?.phase);
        try expectCard(&harness, &body, "ended", &.{ "Tripo ended it without a model", "could not make this model", "Credits: none spent" }, &.{tripo_card.close_tag}, &.{ tripo_card.cancel_tag, tripo_card.again_tag });
        try writeReview(&harness, &body, "ended");
    }
}

test "the chat pane steps the Tripo jobs once a frame and draws their card, and the agent's next turn is told once" {
    var harness = try openHarness(1);
    defer harness.deinit();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.setKey("tsk_test_key");
    try fixture.crate();
    const session = fixture.session;
    try session.loadDefaultScene();
    var pane = try ChatPane.initDemo(allocator, session);
    defer pane.deinit();
    const Pane = struct {
        pane: *ChatPane,
        ctx: Context = .{ .window = undefined, .now = 1, .dt = 0.016, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },
        pub fn draw(self: *@This()) void {
            self.pane.pumpAgent();
            self.pane.draw(&self.ctx);
        }
    };
    var drawn: Pane = .{ .pane = &pane };
    try harness.settle(&drawn, 2);
    try expect(session.tripo_jobs.background());

    var sent = try fixture.generate(.{ .preset = "prop", .image = "art/refs/crate.png" });
    defer sent.deinit();
    try expectEqual(@as(usize, 0), sent.task_id.len);
    // Tripo's clock is the test's: it moves only while no call is under way,
    // straight to the next look Tripo's pace asks for. It once moved a second
    // a frame, so a leg's thread that ran late made the job look
    // `timeout_seconds` old and it ended "not finished in time".
    var clock = fixtures.now;
    var patience: Patience = .start(io, "the Tripo job to come to rest");
    while (session.tripo_jobs.find("crate").?.phase.busy()) {
        _ = patience.due();
        const job = session.tripo_jobs.find("crate").?;
        if (job.leg == null and job.phase == .generating) clock = @max(clock, job.next_poll_at);
        session.tripo_host.now = clock;
        try harness.frame(&drawn);
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    try expectEqual(Phase.ready, session.tripo_jobs.find("crate").?.phase);
    try harness.open();
    drawn.draw();
    const card = dvui.tagGet(tripo_card.card_tag);
    try harness.close();
    try expect(card != null);

    // The next turn's context names it once.
    const first = try pane.withContext("next");
    defer allocator.free(first);
    try expect(std.mem.indexOf(u8, first, "Tripo jobs that came to rest") != null);
    try expect(std.mem.indexOf(u8, first, "- crate: Tripo made the model (30 credits): tripo_download job=crate brings it in") != null);
    const second = try pane.withContext("again");
    defer allocator.free(second);
    try expect(std.mem.indexOf(u8, second, "Tripo jobs") == null);
}
