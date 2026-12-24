//! **"Why is it slow?" and "What holds the memory?" with the editor open**
//! (docs/TESTING.md): the reports have the graphics card's side through the
//! preview's own renderer, of the game on the screen and of a run nobody sees,
//! and the pane goes on with the picture it had.
const std = @import("std");
const api = @import("../ops/api.zig");
const Fixture = @import("perf_test_fixture.zig").Fixture;
const preview_pane = @import("preview_pane.zig");
const world_renderer = @import("../gpu/world_renderer.zig");
const harness = @import("../harness/harness.zig");

const testing = std.testing;
const allocator = std.testing.allocator;

fn open() !*Fixture {
    const fixture = Fixture.open(1, true) catch |err| return if (err == error.NoGpu) error.SkipZigTest else err;
    fixture.session.setRenderer(fixture.run.scene.preview.scene.sessionRenderer());
    // The pane draws the world, as in the real shell.
    fixture.run.scene.live_preview = true;
    return fixture;
}

fn ask(fixture: *Fixture, request: api.PerfReportRequest) !api.PerfReport {
    return fixture.session.ops().perfReport(allocator, request);
}

/// A crate that casts a shadow and a lamp to cast it.
fn light(fixture: *Fixture) !void {
    const session = fixture.session;
    _ = try session.ops().spawn(.{ .name = "Lamp", .components_json = "{\"Transform\":{\"position\":[0,3,0]},\"Light\":{\"kind\":\"point\",\"intensity\":4,\"range\":12,\"cast_shadows\":true}}" });
    _ = try session.ops().spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{\"position\":[0,1,0]},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"white\"}}" });
}

test "get_perf with the panel closed has the graphics card's side, and the pane keeps its picture" {
    const fixture = try open();
    defer fixture.deinit();
    try light(fixture);
    const preview = &fixture.run.scene.preview;
    try fixture.clickTag(preview_pane.Tool.play.tagName().?);
    try fixture.settle(20);
    try testing.expect(!preview.perf_overlay.open);
    try testing.expectEqual(0, fixture.session.gpu_timings.frames);
    const target = preview.scene.targetView() orelse return error.NoTarget;
    const batch = preview.scene.renderer.overlay_batch;
    const chunks = preview.scene.renderer.chunk_source;

    const answer = try ask(fixture, .{});
    defer answer.deinit();
    const found = &answer.report;
    std.debug.print("with the panel closed: {s} {s}\n", .{ found.verdict, if (found.culprit()) |finding| finding.what else "nothing" });
    // Which of them leads is the machine's: a software renderer can take
    // longer for a shadow than the script does.
    const script = for (found.findings) |*finding| {
        if (std.mem.eql(u8, finding.name, "scripts/slow.lua")) break true;
    } else false;
    try testing.expect(script);
    try testing.expect((found.gpu_ms orelse return error.NotTimed) > 0);
    // The one that every picture has: a shadow's map is kept while the lamp and
    // the crate stand still.
    const passes = for (found.passes) |*row| {
        if (std.mem.eql(u8, row.name, "main")) break true;
    } else false;
    try testing.expect(passes);

    try testing.expectEqual(target, preview.scene.targetView() orelse return error.NoTarget);
    try testing.expectEqual(batch, preview.scene.renderer.overlay_batch);
    try testing.expectEqual(chunks, preview.scene.renderer.chunk_source);
    try testing.expect(!preview.scene.renderer.chunk_stream_on_render);
    // What the measured pictures were drawn into goes with the next live one.
    try testing.expect(preview.scene.measured != null);
    try fixture.settle(1);
    try testing.expectEqual(null, preview.scene.measured);
}

test "a run asked for with the editor open is timed on the graphics card, and leaves the game where it is" {
    const fixture = try open();
    defer fixture.deinit();
    try light(fixture);
    try fixture.session.ops().saveScene(fixture.session.scene_path.?);
    const frame = fixture.session.frame;
    const digest = fixture.session.stateDigest();
    const answer = try ask(fixture, .{ .frames = 20, .width = 320, .height = 180 });
    defer answer.deinit();
    const found = &answer.report;
    try testing.expectEqual(320, found.width);
    try testing.expect(found.gpu_ms.? > 0);
    try testing.expectEqual(harness.frame_report.Stretch{ .first = 0, .last = 19, .of = 20 }, found.stretch.?);
    try testing.expectEqual(frame, fixture.session.frame);
    try testing.expectEqual(digest, fixture.session.stateDigest());
    try testing.expectEqual(api.PlayState.stopped, fixture.session.play_state);
}

test "what holds the memory has the preview's own renderer in it, and the picture it shows" {
    const fixture = try open();
    defer fixture.deinit();
    try light(fixture);
    try fixture.clickTag(preview_pane.Tool.play.tagName().?);
    try fixture.settle(20);
    const answer = try fixture.session.ops().memoryReport(allocator, .{});
    defer answer.deinit();
    const found = &answer.report;
    try testing.expect(!found.no_card);
    try testing.expect(std.mem.indexOf(u8, found.verdict, " on the graphics card and ") != null);
    const target = fixture.run.scene.preview.scene.target orelse return error.NoTarget;
    const shown = for (found.others) |*row| {
        if (std.mem.eql(u8, row.name, "the picture as it is shown")) break row;
    } else {
        for (found.others) |*row| std.debug.print("  {s} {d}\n", .{ row.name, row.room.card });
        return error.NotTold;
    };
    try testing.expectEqual(@as(u64, target.width) * target.height * 4, shown.room.card);
    // A look draws nothing and moves nothing.
    try testing.expectEqual(null, fixture.run.scene.preview.scene.measured);
}

test "a measured picture of the game on the screen is taken from the camera the pane shows" {
    const fixture = try open();
    defer fixture.deinit();
    // In front of the editor's camera, and behind the game's.
    const scene = &fixture.run.scene.preview.scene;
    const game = world_renderer.gameCamera(&fixture.session.world);
    const behind = game.pos - game.forward * @as(@TypeOf(game.pos), @splat(6));
    var buffer: [200]u8 = undefined;
    const crate = try std.fmt.bufPrint(&buffer, "{{\"Transform\":{{\"position\":[{d},{d},{d}]}},\"MeshRenderer\":{{\"mesh\":\"cube\",\"material\":\"white\"}}}}", .{ behind[0], behind[1], behind[2] });
    _ = try fixture.session.ops().spawn(.{ .name = "Crate", .components_json = crate });
    scene.editor_camera = .lookingAt(behind + @as(@TypeOf(behind), .{ 0, 2, 6, 0 }), behind);
    const renderer = scene.sessionRenderer();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    for ([_]bool{ true, false }) |editor| {
        scene.active_camera = if (editor) .editor else .game;
        _ = try renderer.renderFrame(fixture.session, 200, 200);
        const picture = try renderer.describeFrame(arena_state.allocator(), fixture.session, 200, 200);
        const seen = for (picture.drawn) |*row| {
            if (std.mem.eql(u8, row.who.name, "Crate")) break row.pixels > 0;
        } else false;
        try testing.expectEqual(editor, seen);
    }
}
