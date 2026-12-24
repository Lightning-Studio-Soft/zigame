//! The `bench` tool's `chrome_trace` parameter, end to end on a real session:
//! the agent asks for a timeline, the op writes it, and the reply says where
//! (docs/TESTING.md → "A timeline: the Chrome trace"). The HTTP framing around
//! `tools.call` is `server_tests.zig`'s business; this is the argument mapping
//! and the reply.
const std = @import("std");
const tools = @import("tools.zig");
const ops_mod = @import("../ops/ops.zig");
const chrome_trace = @import("../harness/chrome_trace.zig");

const allocator = std.testing.allocator;

test "the bench tool writes a Chrome trace when chrome_trace names a path, and says where" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "sandbox3d", "proj", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = session.ops(), .project_dir = root };

    const arguments = try std.json.parseFromSlice(std.json.Value, arena, "{\"frames\":12,\"chrome_trace\":\"perf/agent.json\"}", .{});
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    try tools.call(ctx, "bench", arguments.value.object, &out, &problem);

    // The reply is one text block holding the bench's JSON, and it names the
    // file it wrote.
    const reply = try std.json.parseFromSlice(std.json.Value, arena, document.written(), .{});
    try std.testing.expect(reply.value.object.get("isError") == null);
    const text = reply.value.object.get("content").?.array.items[0].object.get("text").?.string;
    const result = try std.json.parseFromSlice(std.json.Value, arena, text, .{});
    try std.testing.expectEqual(@as(i64, 12), result.value.object.get("frames").?.integer);
    const named = result.value.object.get("chrome_trace") orelse return error.ReplyNamesNoTrace;
    try std.testing.expectEqualStrings("perf/agent.json", named.string);

    // …and the file is a trace of those twelve frames.
    const path = try std.fs.path.join(arena, &.{ root, "perf", "agent.json" });
    const written = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, arena, .limited(4 * 1024 * 1024));
    const summary = try chrome_trace.check(arena, written);
    try std.testing.expectEqual(@as(usize, 12), summary.frames);
    try std.testing.expectEqual(@as(usize, 12), summary.systemCount(.physics));

    // Without the parameter the reply has no `chrome_trace` and nothing is written.
    const plain_arguments = try std.json.parseFromSlice(std.json.Value, arena, "{\"frames\":3}", .{});
    var plain_document: std.Io.Writer.Allocating = .init(arena);
    var plain_out: std.json.Stringify = .{ .writer = &plain_document.writer };
    try tools.call(ctx, "bench", plain_arguments.value.object, &plain_out, &problem);
    try std.testing.expect(std.mem.indexOf(u8, plain_document.written(), "chrome_trace") == null);
}

test "the bench tool writes its trace inside the project only, as a .json" {
    // `bench` runs without a prompt; its `chrome_trace` took any absolute path,
    // so a call could overwrite any file the person can write.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = session.ops(), .project_dir = root };
    const outside = try std.fs.path.join(arena, &.{ buffer[0..length], "outside.json" });
    for ([_][]const u8{ outside, "project.json" }) |target| {
        const arguments_text = try std.fmt.allocPrint(arena, "{{\"frames\":2,\"chrome_trace\":{f}}}", .{std.json.fmt(target, .{})});
        const arguments = try std.json.parseFromSlice(std.json.Value, arena, arguments_text, .{});
        var document: std.Io.Writer.Allocating = .init(arena);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        var problem: []const u8 = "";
        try tools.call(ctx, "bench", arguments.value.object, &out, &problem);
        const reply = try std.json.parseFromSlice(std.json.Value, arena, document.written(), .{});
        try std.testing.expect(reply.value.object.get("isError") != null);
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "outside.json", .{}));
    const manifest = try session.project.readFile(arena, "project.json", 1 << 20);
    try std.testing.expect(std.mem.indexOf(u8, manifest, "traceEvents") == null);
}

test "the bench tool passes render_width and render_height through, and a scene's load time back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "sandbox3d", "proj", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = session.ops(), .project_dir = root };
    var problem: []const u8 = "";

    // A session with no renderer cannot render a frame: the tool says so
    // rather than benching without the render it was asked for.
    const rendering = try std.json.parseFromSlice(std.json.Value, arena, "{\"frames\":3,\"render_width\":640,\"render_height\":360}", .{});
    var refused: std.Io.Writer.Allocating = .init(arena);
    var refused_out: std.json.Stringify = .{ .writer = &refused.writer };
    try tools.call(ctx, "bench", rendering.value.object, &refused_out, &problem);
    const refusal = try std.json.parseFromSlice(std.json.Value, arena, refused.written(), .{});
    try std.testing.expect(refusal.value.object.get("isError").?.bool);

    // A named scene is loaded, and the reply says how long that took.
    const named = try std.json.parseFromSlice(std.json.Value, arena, "{\"frames\":3,\"scene\":\"scenes/main.json\"}", .{});
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    try tools.call(ctx, "bench", named.value.object, &out, &problem);
    const reply = try std.json.parseFromSlice(std.json.Value, arena, document.written(), .{});
    const text = reply.value.object.get("content").?.array.items[0].object.get("text").?.string;
    const result = try std.json.parseFromSlice(std.json.Value, arena, text, .{});
    const load_ms = result.value.object.get("load_ms") orelse return error.ReplyHasNoLoadTime;
    try std.testing.expect(load_ms.float > 0);
    try std.testing.expect(result.value.object.get("render_ms_per_frame") == null);
}

test "the bench tool says which of the project's budgets are passed, and check says the download's" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = session.ops(), .project_dir = root };
    try session.project.writeFile("assets/film.raw", &@as([400 * 1024]u8, @splat(' ')));

    try std.testing.expectEqualStrings("Budgets saved to project.json; the performance panel uses them at once.", try answerOf(ctx, "set_perf_settings", "{\"settings\":{\"budget_ms\":1000,\"download_budget_mb\":0.3}}"));
    const bench = try std.json.parseFromSliceLeaky(std.json.Value, arena, try answerOf(ctx, "bench", "{\"frames\":3}"), .{});
    const budgets = (bench.object.get("budgets") orelse return error.ReplyHasNoBudgets).array.items;
    try std.testing.expectEqual(@as(usize, 2), budgets.len);
    try std.testing.expectEqualStrings("frame", budgets[0].object.get("budget").?.string);
    try std.testing.expect(!budgets[0].object.get("over").?.bool and budgets[0].object.get("without_picture").?.bool);
    // Within its budget there is nothing to read.
    try std.testing.expect(budgets[0].object.get("says") == null);
    try std.testing.expectEqualStrings("download", budgets[1].object.get("budget").?.string);
    try std.testing.expect(budgets[1].object.get("over").?.bool);
    try std.testing.expectEqualStrings("If the game does not read assets/film.raw, keep it outside the project's folder.", budgets[1].object.get("next").?.string);

    const checked = try answerOf(ctx, "check", "{}");
    try std.testing.expect(std.mem.indexOf(u8, checked, budgets[1].object.get("says").?.string) != null);
    try std.testing.expect(std.mem.indexOf(u8, checked, "keep it outside the project's folder.") != null);
}

/// The text a tool answers `arguments` with.
fn answerOf(ctx: tools.Context, tool: []const u8, arguments: []const u8) ![]const u8 {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, arguments, .{});
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    try tools.call(ctx, tool, parsed.object, &out, &problem);
    const reply = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, document.written(), .{});
    try std.testing.expect(reply.object.get("isError") == null);
    return reply.object.get("content").?.array.items[0].object.get("text").?.string;
}
