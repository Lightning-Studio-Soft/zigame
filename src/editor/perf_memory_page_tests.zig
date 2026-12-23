//! **The performance panel's "Memory" page**: it names what holds the most and
//! what goes on growing, with the next step; it looks once when it is opened
//! and once for each press of a button, and never by itself; and it measures
//! clean at 1.0 and 1.75.
//!
//! Driven through the whole shell with a real mouse, over a script that adds
//! to a table for ever.
const std = @import("std");
const perf_fixture = @import("perf_test_fixture.zig");
const perf_overlay = @import("perf_overlay.zig");
const memory_page = @import("perf_memory_page.zig");
const preview_pane = @import("preview_pane.zig");
const api = @import("../ops/api.zig");
const memory_report = @import("../harness/memory_report.zig");

const Fixture = perf_fixture.Fixture;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const leak_source =
    \\function on_update(self, dt)
    \\  self.trail = self.trail or {}
    \\  for step = 1, 200 do self.trail[#self.trail + 1] = { x = step, y = step, z = step } end
    \\end
    \\
;

/// Time passes when a test says so.
const Clock = struct {
    now: i96 = 0,

    fn read(ctx: *anyopaque) i96 {
        const self: *Clock = @ptrCast(@alignCast(ctx));
        return self.now;
    }
};

/// The shell with the panel open on its first page, and Tower's script the
/// one that keeps everything.
fn openPanel(scale: f32, clock: *Clock) !*Fixture {
    const fixture = Fixture.open(scale, false) catch |err| return if (err == error.NoGpu) error.SkipZigTest else err;
    errdefer fixture.deinit();
    const session = fixture.session;
    session.setRenderer(fixture.run.scene.preview.scene.sessionRenderer());
    // The pane draws the world, as in the real shell.
    fixture.run.scene.live_preview = true;
    session.setPerfClock(.{ .virtual = .{ .ctx = clock, .read = Clock.read } });
    try session.project.writeFile("scripts/leak.lua", leak_source);
    try session.ops().setComponent(.{ .entity = fixture.tower, .component = "Script", .fields_json = "{\"path\":\"scripts/leak.lua\"}" });
    try fixture.clickTag(preview_pane.Tool.perf.tagName().?);
    return fixture;
}

/// Play on for twenty seconds of the clock, and look.
fn lookLater(fixture: *Fixture, clock: *Clock) !void {
    try fixture.settle(40);
    clock.now += 20 * std.time.ns_per_s;
    try fixture.clickTag(memory_page.look_tag);
}

fn expectStarts(fixture: *Fixture, tag: []const u8, start: []const u8) !void {
    var dump = try fixture.capture();
    defer dump.deinit();
    const widget = perf_fixture.tagged(&dump, tag) orelse {
        std.debug.print("nothing is tagged {s}\n", .{tag});
        return error.NotThere;
    };
    if (std.mem.startsWith(u8, widget.text, start)) return;
    std.debug.print("{s} says: {s}\n", .{ tag, widget.text });
    return error.NotSaid;
}

test "the Memory page names the table that goes on growing, and selects the entity that keeps it" {
    var clock: Clock = .{};
    const fixture = try openPanel(1, &clock);
    defer fixture.deinit();
    const page = &fixture.run.scene.preview.perf_overlay.memory;
    try fixture.clickTag(perf_overlay.Page.memory.tagName());
    // Stopped, there is something to tell too.
    try expectStarts(fixture, memory_page.verdict_tag, "It holds ");
    try expectStarts(fixture, memory_page.since_tag, "Look again in a while");

    try fixture.clickTag(preview_pane.Tool.play.tagName().?);
    try lookLater(fixture, &clock);
    try expectStarts(fixture, memory_page.since_tag, "Compared with 20 seconds ago.");
    try expect(page.report.?.report.grew.len != 0);
    // From one look to the next, more may be what was loaded.
    try expectStarts(fixture, memory_page.verdict_tag, "It holds ");
    try lookLater(fixture, &clock);
    try expectStarts(fixture, memory_page.verdict_tag, "It grew the whole time, by ");
    try expectStarts(fixture, memory_page.nameTag(0), "scripts/leak.lua");
    try expectStarts(fixture, memory_page.next_tag, "If self.trail should have stopped growing by now, take out of it what is not needed any more, in scripts/leak.lua. To find out whether it stops, look again");

    const selection = &fixture.run.scene.preview.drawer.state.selection;
    try expectEqual(null, selection.primary());
    try fixture.clickTag(memory_page.selectTag(0));
    try expectEqual(@as(?u32, fixture.tower), selection.primary());

    try fixture.clickTag(memory_page.from_here_tag);
    try expectStarts(fixture, memory_page.verdict_tag, "It holds ");
    try expectStarts(fixture, memory_page.since_tag, "Look again in a while");
    try expectEqual(0, page.report.?.report.grew.len);
}

test "the Memory page looks when it is opened and when a button is pressed, and never by itself" {
    var clock: Clock = .{};
    const fixture = try openPanel(1, &clock);
    defer fixture.deinit();
    const overlay = &fixture.run.scene.preview.perf_overlay;
    try fixture.clickTag(preview_pane.Tool.play.tagName().?);
    try fixture.settle(70);
    // On the first page nobody looked.
    try expectEqual(0, fixture.session.memory_looks.kept.items.len);
    try fixture.clickTag(perf_overlay.Page.memory.tagName());
    const first = overlay.memory.report orelse return error.NoLook;
    try expectEqual(1, fixture.session.memory_looks.kept.items.len);
    clock.now += 60 * std.time.ns_per_s;
    try fixture.settle(150);
    try expectEqual(first.arena, overlay.memory.report.?.arena);
    try expectEqual(1, fixture.session.memory_looks.kept.items.len);
    // Closed on that page: what it had is let go.
    try fixture.clickTag(perf_overlay.close_tag);
    try fixture.settle(2);
    try expectEqual(null, overlay.memory.report);
}

/// A report written by hand on the page in place of the game's own.
fn show(fixture: *Fixture, facts: *const memory_report.Facts) !void {
    const arena = try api.newArena(allocator);
    errdefer api.freeArena(arena);
    const report = try memory_report.judge(arena.allocator(), facts);
    const page = &fixture.run.scene.preview.perf_overlay.memory;
    if (page.report) |*old| old.deinit();
    page.report = .{ .arena = arena, .report = report };
}

test "the panel does not end under the heading of a table whose rows it has no room for" {
    var clock: Clock = .{};
    const fixture = try openPanel(1, &clock);
    defer fixture.deinit();
    try fixture.clickTag(perf_overlay.Page.memory.tagName());
    // Two things worth a paragraph, and a row by kind more at a time: the next
    // table comes to the panel's edge line by line, and goes over it.
    var held: [7]memory_report.Held = undefined;
    for ([_]memory_report.Kind{ .textures, .models, .sounds, .scripts, .physics, .entities, .engine }, &held, 0..) |kind, *thing, index| {
        thing.* = .{ .kind = kind, .name = "assets/cliffs.png", .room = .{ .card = if (index < 2) 85 << 20 else 1 << 20 } };
    }
    var headed = [_]bool{ false, false };
    for (2..held.len + 1) |kinds| {
        errdefer std.debug.print("with {d} kinds\n", .{kinds});
        try show(fixture, &.{ .moments = &.{.{ .held = held[0..kinds] }} });
        fixture.run.scene.preview.perf_overlay.fit.followAtOnce();
        try fixture.settle(6);
        var dump = try fixture.capture();
        defer dump.deinit();
        try expect(!perf_fixture.endsWith(&dump, "by kind"));
        try expect(!perf_fixture.endsWith(&dump, "by file"));
        headed[@intFromBool(perf_fixture.isSeen(&dump, "by file"))] = true;
    }
    try expectEqual([_]bool{ true, true }, headed);
}

test "the numbers of what has an entity to select and of what has none end at one x" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var clock: Clock = .{};
        const fixture = try openPanel(scale, &clock);
        defer fixture.deinit();
        try fixture.clickTag(perf_overlay.Page.memory.tagName());
        try show(fixture, &.{ .moments = &.{.{ .held = &.{
            .{ .kind = .textures, .name = "assets/cliffs.png", .room = .{ .card = 85 << 20 }, .about = .{ .texture = .{ .width = 4096, .height = 4096 } } },
            .{ .kind = .scripts, .name = "scripts/player.lua", .room = .{ .beside = 40 << 20 }, .about = .{ .script = .{ .entity = fixture.tower } } },
        } }} });
        try fixture.settle(4);
        var dump = try fixture.capture();
        defer dump.deinit();
        try expect(perf_fixture.tagged(&dump, memory_page.selectTag(1)) != null);
        // Each is said first in its own row, and again in the tables.
        var ends: [2]f32 = undefined;
        for (&ends, [_][]const u8{ "85 MB", "40 MB" }) |*end, number| {
            end.* = for (dump.frame.widgets) |*widget| {
                if (std.mem.eql(u8, widget.text, number)) break widget.border.right();
            } else return error.NotThere;
        }
        try std.testing.expectApproxEqAbs(ends[1], ends[0], 0.5 / scale);
    }
}

test "a row of the Memory page keeps its numbers and its button, however long its name is" {
    for ([_]f32{ 1, 1.75, 2 }) |scale| {
        var clock: Clock = .{};
        const fixture = try openPanel(scale, &clock);
        defer fixture.deinit();
        try fixture.clickTag(perf_overlay.Page.memory.tagName());
        const held = [_]memory_report.Held{
            .{ .kind = .scripts, .name = perf_fixture.long_path, .room = .{ .beside = 85 << 20 }, .about = .{ .script = .{ .entity = fixture.tower } } },
            .{ .kind = .scripts, .name = perf_fixture.wide_path, .room = .{ .beside = 40 << 20 }, .about = .{ .script = .{ .entity = fixture.coins[0] } } },
            .{ .kind = .physics, .name = "bodies, their simple shapes and their contacts", .is_file = false, .room = .{}, .about = .not_counted },
        };
        try show(fixture, &.{ .moments = &.{ .{ .seconds = 1, .held = held[0..1] }, .{ .seconds = 10, .held = &held } } });
        try fixture.hoverPicture();
        try fixture.settle(8);
        var dump = try fixture.capture();
        defer dump.deinit();
        for (0..2) |index| try expect(perf_fixture.tagged(&dump, memory_page.selectTag(index)) != null);
        try perf_fixture.expectPageLook(&dump, scale, .{
            .at_edge = &.{ memory_page.verdict_tag, memory_page.next_tag, memory_page.since_tag },
            .paragraphs = &.{ memory_page.verdict_tag, memory_page.next_tag, memory_page.since_tag },
            .all_shown = false,
        });
        try perf_fixture.expectSaysWhichFile(&dump, memory_page.nameTag(0), perf_fixture.long_path, "");
        try perf_fixture.expectSaysWhichFile(&dump, memory_page.nameTag(1), perf_fixture.wide_path, "");
        // The numbers of every table end where those of the row above end.
        const end = perf_fixture.tagged(&dump, memory_page.selectTag(0)).?.margin.?.right();
        var numbers: usize = 0;
        for (dump.frame.widgets) |*widget| {
            if (!std.mem.eql(u8, widget.text, "?")) continue;
            numbers += 1;
            try expect(widget.border.right() <= end + 0.5);
        }
        try expect(numbers >= 2);
    }
}

test "the Memory page's columns are the GPU, the RAM and what grew, and what was not counted is no zero" {
    var clock: Clock = .{};
    const fixture = try openPanel(1, &clock);
    defer fixture.deinit();
    try fixture.clickTag(perf_overlay.Page.memory.tagName());
    const held = [_]memory_report.Held{
        .{ .kind = .textures, .name = "assets/cliffs.png", .room = .{ .card = 85 << 20 }, .about = .{ .texture = .{ .width = 4096, .height = 4096 } } },
        .{ .kind = .physics, .name = "bodies and their contacts", .is_file = false, .room = .{}, .about = .not_counted },
    };
    try show(fixture, &.{ .moments = &.{ .{ .seconds = 1, .held = held[0..1] }, .{ .seconds = 10, .held = &held } } });
    var dump = try fixture.capture();
    defer dump.deinit();
    for ([_][]const u8{ "GPU", "RAM", "grew", "?" }) |words| {
        errdefer std.debug.print("nowhere: {s}\n", .{words});
        const found = for (dump.frame.widgets) |*widget| {
            if (std.mem.eql(u8, widget.text, words)) break true;
        } else false;
        try expect(found);
    }
}

test "the Memory page measures clean at 1.0 and 1.75, and no line of it is cut where the panel ends" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var clock: Clock = .{};
        const fixture = try openPanel(scale, &clock);
        defer fixture.deinit();
        // Another that grows, in a file whose path is longer than its row.
        const long_name = "scripts/characters/the_guard_of_the_northern_gate/behaviour.lua";
        try fixture.session.project.writeFile(long_name, leak_source ++ "function on_start(self) for _ = 1, 90 do on_update(self, 0) end end\n");
        try fixture.session.ops().setComponent(.{ .entity = fixture.coins[0], .component = "Script", .fields_json = "{\"path\":\"" ++ long_name ++ "\"}" });
        try fixture.clickTag(preview_pane.Tool.play.tagName().?);
        try fixture.clickTag(perf_overlay.Page.memory.tagName());
        try lookLater(fixture, &clock);
        try lookLater(fixture, &clock);
        try fixture.clickTag(preview_pane.Tool.pause.tagName().?);
        // Off the button, so no tooltip is up in the frame that is measured.
        try fixture.hoverPicture();
        try fixture.settle(8);
        var dump = try fixture.capture();
        defer dump.deinit();
        try expect(perf_fixture.tagged(&dump, memory_page.nameTag(1)) != null);
        try expect(fixture.run.scene.preview.perf_overlay.memory.report.?.report.grows);
        try perf_fixture.expectPageLook(&dump, scale, .{
            .at_edge = &.{ memory_page.verdict_tag, memory_page.next_tag, memory_page.since_tag },
            .paragraphs = &.{ memory_page.verdict_tag, memory_page.next_tag, memory_page.since_tag },
            .all_shown = false,
        });
    }
}
