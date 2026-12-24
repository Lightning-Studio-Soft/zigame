//! **What Blender's jobs came to** (`blender_news.zig`): the line for each, told
//! once, and what is kept for `blender_status`.
const std = @import("std");
const api = @import("api.zig");
const blender_news = @import("blender_news.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const rock: api.BlenderJob = .{
    .id = 3,
    .what = "rock",
    .file = "art/rock.blend",
    .asset_path = "assets/models/rock.glb",
    .state = .done,
    .milliseconds = 1940,
    .result_json = "{\"object\": \"Rock\", \"triangles\": 1422, \"size\": [0.73, 0.69, 0.58], \"height\": 0.58}",
};

test "blender_news: a job's line says what the next call needs: the file, how big in the engine's axes, its clips" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectEqualStrings("Job 3, rock, is done (1.9 s): assets/models/rock.glb, 1422 triangles, 0.73 x 0.58 x 0.69 m.", try blender_news.line(arena, rock));

    var fox = rock;
    fox.what = "creature";
    fox.asset_path = "assets/models/fox.glb";
    fox.result_json = "{\"triangles\": 9000, \"height\": 0.61, \"clips\": [{\"name\": \"idle\", \"frames\": 60}, {\"name\": \"walk\", \"frames\": 24}]}";
    try expectEqualStrings("Job 3, creature, is done (1.9 s): assets/models/fox.glb, 9000 triangles, 0.61 m tall, clips idle walk.", try blender_news.line(arena, fox));

    // What a stage wrote itself, not what its file is exported to; and one that
    // is run for its answer says where that is.
    var levels = rock;
    levels.what = "lods";
    levels.to = "assets/models/rock_lods.glb";
    levels.result_json = "{\"to\": \"assets/models/rock_lods.glb\", \"levels\": []}";
    try expectEqualStrings("Job 3, lods, is done (1.9 s): assets/models/rock_lods.glb. Its answer: blender_status {\"job\": 3}.", try blender_news.line(arena, levels));

    var kept_blend = rock;
    kept_blend.asset_path = "";
    kept_blend.result_json = "not JSON";
    kept_blend.problem = "nothing in the file is visible.\n";
    try expectEqualStrings("Job 3, rock, is done (1.9 s): art/rock.blend, but no .glb: nothing in the file is visible.", try blender_news.line(arena, kept_blend));

    var failed = rock;
    failed.state = .failed;
    failed.problem = blender_news.lastWords("Traceback (most recent call last):\n  File \"script.py\", line 3\nValueError: no such seed\n\nBlender quit\n", "");
    try expectEqualStrings("Job 3, rock on art/rock.blend, FAILED (1.9 s): ValueError: no such seed.", try blender_news.line(arena, failed));
    try expectEqualStrings("Blender quit", blender_news.lastWords("", "Blender 5.2\nBlender quit\n"));
    try expectEqualStrings("Blender said nothing", blender_news.lastWords("", " \n"));
}

test "blender_news: why a run made nothing: the line of whoever knew, else how Blender ended with its last line as no more than that" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sound = "[ALSOFT] (EE) no sound card\n";
    const Case = struct { exit_code: i32, stderr: []const u8, mode: api.BlenderMode = .background, why: []const u8 };
    for ([_]Case{
        .{ .exit_code = 5, .stderr = sound, .why = "Blender ended with exit 5. The last line it printed: [ALSOFT] (EE) no sound card" },
        .{ .exit_code = 1, .stderr = " \n", .why = "Blender ended with exit 1 and said nothing" },
        // A script that raised: the line under its traceback, whatever its name.
        .{ .exit_code = 1, .stderr = "KeyError: 'Rock'\n" ++ sound, .why = "KeyError: 'Rock'" },
        .{ .exit_code = 2, .stderr = sound ++ "Traceback (most recent call last):\n  File \"script.py\", line 3\nException: no tree\n", .why = "Exception: no tree" },
        // The connected window did not end.
        .{ .exit_code = 1, .stderr = "the connected Blender did not answer JSON", .mode = .window, .why = "the connected Blender did not answer JSON" },
    }) |case| {
        try expectEqualStrings(case.why, blender_news.whyNot(arena, .{ .arena = &arena_state, .exit_code = case.exit_code, .stderr = case.stderr, .mode = case.mode }));
    }
}

test "blender_news: what is new is told once, in order, and the oldest goes when nobody asks for long" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var news: blender_news.News = .{};
    try expect(try news.take(arena) == null);
    news.add("rock is done.");
    news.add("bush is done.");
    try expectEqualStrings("[blender] rock is done. bush is done.", (try news.take(arena)).?);
    try expect(try news.take(arena) == null);

    var buffer: [blender_news.News.max_line_bytes + 40]u8 = @splat('x');
    for (0..blender_news.News.max_lines + 2) |index| {
        _ = try std.fmt.bufPrint(&buffer, "line {d} ", .{index});
        news.add(&buffer);
    }
    const all = (try news.take(arena)).?;
    try expect(std.mem.indexOf(u8, all, "line 0 ") == null);
    try expect(std.mem.indexOf(u8, all, "line 1 ") == null);
    try expect(std.mem.indexOf(u8, all, "line 2 ") != null);
    try expect(all.len <= "[blender] ".len + blender_news.News.max_lines * (blender_news.News.max_line_bytes + 1));
}

test "blender_news: the last jobs are kept whole, in memory of their own" {
    var reports: blender_news.Reports = .{};
    defer reports.deinit(allocator);
    for (0..blender_news.Reports.most + 3) |index| {
        var name: [16]u8 = undefined;
        var job = rock;
        job.id = @intCast(index);
        job.what = try std.fmt.bufPrint(&name, "stage {d}", .{index});
        reports.add(allocator, job);
    }
    try expectEqual(@as(usize, blender_news.Reports.most), reports.list.items.len);
    try expectEqual(@as(u32, 3), reports.list.items[0].job.id);
    try expectEqualStrings("stage 3", reports.list.items[0].job.what);
    try expectEqualStrings(rock.result_json, reports.list.items[0].job.result_json);
}
