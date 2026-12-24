//! **The Blender card, as a person meets it**,
//! at 1.0 and at 1.75, measured as numbers (`ui lint`,
//! the dump's texts and tags) with a review PNG of the running card under
//! `.zig-cache/ui-review/`:
//!
//! - the agent's `blender_run` of a stage, with the fake Blender held: the
//!   card names the step, the time, the `.blend` and that it runs headless;
//!   once Blender is done the card goes and the agent has its answer;
//! - eight stages at once: one card, a row for each, the ones that wait said
//!   so, a path too long for the row cut and its time whole; what the person
//!   saves is not on it;
//! - the chat pane draws the card.
//!
//! The fake Blender (`ops/gate23/fixture.zig`) runs from a scratch folder.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const ops = @import("../ops/ops.zig");
const blender_jobs_card = @import("blender_jobs_card.zig");
const machines = @import("../ops/blender_background_tests.zig");
const fixture = @import("../ops/gate23/fixture.zig");
const chat_pane = @import("chat_pane.zig");
const Context = @import("context.zig").Context;
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const Patience = @import("../harness/patience.zig").Patience;

const Session = ops.Session;
const Machine = machines.Machine;
const Agent = machines.Agent;
const Harness = harness_mod.Harness;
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
    card: *blender_jobs_card.BlenderJobsCard,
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

/// Lint the card's frame: no finding, every text `wanted` on it, and the
/// card drawn or not as `drawn` says.
fn expectCard(harness: *Harness, body: *Body, wanted: []const []const u8, drawn: bool) !void {
    try harness.settle(body, 3);
    var lint = try harness.lintUi(body, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    for (lint.findings.items) |finding| {
        std.debug.print("blender card @{d}: {s}:{d} {s}: {s}\n", .{ harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
    }
    try expectEqual(@as(usize, 0), lint.findings.items.len);
    for (wanted) |text| {
        if (!shows(lint.dump.frame, text)) {
            std.debug.print("blender card @{d}: no widget shows \"{s}\"\n", .{ harness.scale, text });
            return error.TextMissing;
        }
    }
    try expectEqual(drawn, tagged(lint.dump.frame, blender_jobs_card.card_tag) != null);
}

/// No time is cut in the very frame it grows in: from the narrowest digits to
/// each of the wider ones.
fn expectTimesWhole(harness: *Harness, body: *Body) !void {
    for ([_]i64{ 2250, 3350, 4450, 5550, 6650, 7750, 8850, 9950, 88_500, 888_500 }) |grown| {
        startedAgo(body.session, 1150);
        try harness.settle(body, 3);
        startedAgo(body.session, grown);
        var lint = try harness.lintUi(body, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        var times: usize = 0;
        for (lint.dump.frame.widgets) |*widget| {
            if (!std.mem.endsWith(u8, widget.text, " s")) continue;
            times += 1;
            const cut = ui_lint.labelCut(widget);
            if (cut < 0.01) continue;
            std.debug.print("blender card @{d}: \"{s}\" is cut by {d:.2} pixels in the frame it grew in\n", .{ harness.scale, widget.text, cut });
            return error.TimeCut;
        }
        try expectEqual(@as(usize, 5), times);
    }
}

/// Every job that works began `milliseconds` ago.
fn startedAgo(session: *Session, milliseconds: i64) void {
    const began = std.Io.Clock.awake.now(io).subDuration(.fromMilliseconds(milliseconds));
    for (session.blender_jobs.list.items) |job| {
        if (job.started != null) job.started = began;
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
    const pixels = try harness.readback(allocator);
    defer allocator.free(pixels);
    var path: [96]u8 = undefined;
    const scale_name: []const u8 = if (harness.scale == 1) "100" else "175";
    try ui_dump.writeShot(allocator, .{ .width = harness.width, .height = harness.height, .pixels = pixels }, try std.fmt.bufPrint(&path, ".zig-cache/ui-review/blender-card-{s}-{s}.png", .{ name, scale_name }));
}

/// The editor's frames until a job is under way, however late the agent's
/// thread hands its call over; or until the agent has an answer without one
/// (the caller's expect says so).
fn untilRunning(session: *Session, agent: *Agent) void {
    var patience: Patience = .start(io, "the Blender job to start");
    while (session.blender_jobs.list.items.len == 0 and !agent.finished.load(.acquire)) {
        _ = patience.due();
        _ = session.pump();
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
}

/// The editor's frames until the agent has its answer.
fn untilAnswered(session: *Session, agent: *Agent) void {
    var patience: Patience = .start(io, "the agent's Blender answer");
    while (!agent.finished.load(.acquire)) {
        _ = patience.due();
        _ = session.pump();
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
}

test "blender_jobs card: names the step, its time, the .blend and where it runs while Blender works, and goes when it is done" {
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        harness.drawn = true;
        var machine = try Machine.init("card");
        defer machine.deinit();
        const session = machine.session;
        var card: blender_jobs_card.BlenderJobsCard = .{};
        var body: Body = .{ .card = &card, .session = session };
        // The editor's frame makes the session a host that steps the jobs.
        _ = session.pump();
        try expect(session.blender_jobs.background());

        try fixture.hold(allocator, machine.bin);
        var agent: Agent = .{ .ops = session.threadSafeOps(), .call = .{ .run = .{ .stage = "rock", .params_json = "{\"name\": \"Card\"}", .file = "art/hero.blend", .background = true } } };
        const thread = try machines.startAgent(&agent);
        var joined = false;
        // Let go on any failure, or the agent's thread waits on it.
        defer if (!joined) {
            fixture.release(allocator, machine.bin) catch {};
            session.mailbox.close();
            thread.join();
        };

        untilRunning(session, &agent);
        try expect(session.blender_jobs.list.items.len > 0);
        try expectCard(&harness, &body, &.{ "Blender · rock", "Running for", "art/hero.blend", "Headless, with autoexec off" }, true);
        try writeReview(&harness, &body, "running");

        try fixture.release(allocator, machine.bin);
        untilAnswered(session, &agent);
        thread.join();
        joined = true;
        var answered = try agent.run;
        defer answered.deinit();
        try expect(answered.ok);
        try expectCard(&harness, &body, &.{}, false);
    }
}

test "blender_jobs card: the step line counts tenths under ten seconds and whole seconds from then" {
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Running for 0.4 s", blender_jobs_card.stepLine(&buffer, 0.44));
    try std.testing.expectEqualStrings("Running for 9.9 s", blender_jobs_card.stepLine(&buffer, 9.91));
    try std.testing.expectEqualStrings("Running for 12 s", blender_jobs_card.stepLine(&buffer, 12.7));
}

test "blender_jobs card: eight stages at once are one card with a row each, and the person's own save is not on it" {
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        harness.drawn = true;
        var machine = try Machine.init("cards");
        defer machine.deinit();
        const session = machine.session;
        session.blender_host.synchronous_exports = false;
        session.blender_host.at_once = 6;
        _ = session.pump();
        try fixture.hold(allocator, machine.bin);
        session.blender_jobs.artChanged(session, "art/hero.blend");
        const files = [_][]const u8{ "art/rock.blend", "art/pine.blend", "art/bush.blend", "art/lantern.blend", "art/mushroom.blend", "art/crystal.blend", "art/an/uncommonly/deep/folder/for/the/oldest/oak/of/the/northern/forest.blend", "art/fox.blend" };
        const stages = [_][]const u8{ "rock", "tree", "bush", "lantern", "rock", "crystal", "tree", "creature" };
        for (files, stages) |name, stage| {
            var agent: Agent = .{ .ops = session.threadSafeOps(), .call = .{ .run = .{ .stage = stage, .params_json = "{}", .file = name, .background = true, .wait = false } } };
            const thread = try machines.startAgent(&agent);
            untilAnswered(session, &agent);
            thread.join();
            var answered = try agent.run;
            defer answered.deinit();
            try expect(answered.started);
        }
        var card: blender_jobs_card.BlenderJobsCard = .{};
        var body: Body = .{ .card = &card, .session = session };
        // Six at once, the export among them.
        try expectCard(&harness, &body, &.{ "5 at work, 3 waiting for their turn", "art/rock.blend", "creature", "waiting", "Headless, with autoexec off" }, true);
        try writeReview(&harness, &body, "eight");
        var lint = try harness.lintUi(&body, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        try expect(!shows(lint.dump.frame, "art/hero.blend"));
        // One card, shorter than two of a single job's.
        try expect(tagged(lint.dump.frame, blender_jobs_card.card_tag).?.border.h < 300);
        try expectTimesWhole(&harness, &body);

        _ = session.blender_jobs.stop(session);
        try expectCard(&harness, &body, &.{}, false);
        try fixture.release(allocator, machine.bin);
        session.blender_jobs.finishAll(session);
    }
}

test "blender_jobs card: the chat pane draws the card of what Blender does" {
    var harness = try openHarness(1);
    defer harness.deinit();
    var machine = try Machine.init("pane");
    defer machine.deinit();
    const session = machine.session;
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
    _ = session.pump();
    try harness.settle(&drawn, 2);
    try expect(session.blender_jobs.background());

    try fixture.hold(allocator, machine.bin);
    var agent: Agent = .{ .ops = session.threadSafeOps(), .call = .{ .run = .{ .stage = "rock", .params_json = "{\"name\": \"Pane\"}", .file = "art/hero.blend", .background = true } } };
    const thread = try machines.startAgent(&agent);
    var joined = false;
    defer if (!joined) {
        fixture.release(allocator, machine.bin) catch {};
        session.mailbox.close();
        thread.join();
    };

    // The editor's frames: the mailbox (ProjectRuntime's), then the pane,
    // until the job is under way (or the agent answered without one).
    var patience: Patience = .start(io, "the Blender job to start");
    while (session.blender_jobs.list.items.len == 0 and !agent.finished.load(.acquire)) {
        _ = patience.due();
        _ = session.pump();
        try harness.frame(&drawn);
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    try harness.open();
    drawn.draw();
    const card = dvui.tagGet(blender_jobs_card.card_tag);
    try harness.close();
    try expect(card != null);

    try fixture.release(allocator, machine.bin);
    patience = .start(io, "the agent's Blender answer");
    while (!agent.finished.load(.acquire)) {
        _ = patience.due();
        _ = session.pump();
        try harness.frame(&drawn);
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    thread.join();
    joined = true;
    var answered = try agent.run;
    defer answered.deinit();
    try expect(answered.ok);
    try expectEqual(@as(usize, 0), session.blender_jobs.list.items.len);
}
