//! `play_look` on a device (docs/TESTING.md → "Play and look in one call"): each moment's picture
//! is the one `screenshot` takes on that frame, at the asked size; two cameras are
//! two files; the sheet holds every picture; and the tool's answer carries them as images under
//! their captions. What the op does without a picture is `ops/play_look_ops_tests.zig`.
const std = @import("std");
const headless = @import("headless.zig");
const reference_picture = @import("reference_picture.zig");
const api = @import("../ops/api.zig");
const harness_ops = @import("../ops/harness_ops.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const png = @import("../image/png.zig");
const tools = @import("../mcp/tools.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    renderer: headless.SessionRenderer,

    /// Fills `self` in place: the session keeps a pointer to the renderer.
    fn init(self: *Fixture) !void {
        const device = try headless.sharedDevice();
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try self.tmp.dir.realPath(std.testing.io, &buffer);
        self.root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
        errdefer allocator.free(self.root);
        var project = try Project.createWithOptions(allocator, self.root, "empty", "proj", .{ .git = false });
        project.deinit();
        self.session = try Session.open(allocator, std.testing.io, self.root);
        errdefer self.session.deinit();
        try self.session.loadDefaultScene();
        // It turns, so two frames are two different pictures.
        const cube = try self.session.world.createNamedEntity("Spinner");
        try self.session.world.setComponent(cube, Transform, Transform.ident.translate(math.vec3(0, 0.5, 0)));
        var mesh = components.MeshRenderer{};
        mesh.setMesh("cube");
        mesh.setMaterial("orange");
        try self.session.world.setComponent(cube, components.MeshRenderer, mesh);
        try self.session.world.setComponent(cube, components.Spinner, .{ .degrees_per_second = 90 });
        self.renderer = try headless.SessionRenderer.initOn(allocator, device, self.root);
        self.session.setRenderer(self.renderer.renderer());
    }

    fn deinit(self: *Fixture) void {
        self.session.setRenderer(null);
        self.renderer.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn picture(self: *Fixture, rel: []const u8) !png.Image {
        const path = try std.fs.path.join(allocator, &.{ self.root, rel });
        defer allocator.free(path);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(64 * 1024 * 1024));
        defer allocator.free(bytes);
        return png.decode(allocator, bytes);
    }
};

test "play_look pictures: each is the screenshot of its frame, a moment later is another, and what a frame draws is counted" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();

    // One by one.
    try ops.setPlayState(.playing);
    try ops.setPlayState(.paused);
    try ops.step(10);
    try ops.screenshot(.{ .path = "shots/one.png", .width = 320, .height = 180 });
    try ops.step(20);
    try ops.screenshot(.{ .path = "shots/two.png", .width = 320, .height = 180 });
    try ops.screenshot(.{ .path = "shots/two-editor.png", .width = 320, .height = 180, .camera = .editor });
    const digest = harness_ops.stateDigest(fixture.session);
    try ops.setPlayState(.stopped);

    // In one call.
    const result = try ops.playLook(allocator, .{
        .moments = &.{ .{ .frames = 10 }, .{ .frames = 20, .look = &.{ "game", "editor" }, .perf = true } },
        .end = .paused,
        .width = 320,
        .height = 180,
        .out = "shots/look",
    });
    defer result.deinit();
    try std.testing.expectEqualStrings("", result.problem);
    try expectEqual(@as(usize, 2), result.rows.len);
    try expectEqual(digest, harness_ops.stateDigest(fixture.session));
    // A cube: something was drawn, and it has twelve triangles at least.
    try expect(result.rows[1].perf.?.draw_calls.? > 0);
    try expect(result.rows[1].perf.?.triangles.? >= 12);
    const pairs = [_][2][]const u8{
        .{ "shots/one.png", result.rows[0].pictures[0].path },
        .{ "shots/two.png", result.rows[1].pictures[0].path },
        .{ "shots/two-editor.png", result.rows[1].pictures[1].path },
    };
    for (pairs) |pair| {
        var alone = try fixture.picture(pair[0]);
        defer alone.deinit(allocator);
        var together = try fixture.picture(pair[1]);
        defer together.deinit(allocator);
        try reference_picture.expectSame(alone.rgba, together.rgba);
    }
    var first = try fixture.picture(result.rows[0].pictures[0].path);
    defer first.deinit(allocator);
    var second = try fixture.picture(result.rows[1].pictures[0].path);
    defer second.deinit(allocator);
    try reference_picture.expectNotSame(first.rgba, second.rgba);
}

test "play_look's answer carries every picture under its caption, or one sheet of them all" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = fixture.session.ops(), .project_dir = fixture.root };

    const separate = try answer(ctx, "{\"moments\":[{\"name\":\"start\",\"frames\":1},{\"frames\":30}],\"width\":320,\"height\":180}");
    // The report, then a caption and its picture twice.
    try expectEqual(@as(usize, 5), separate.len);
    try expect(std.mem.startsWith(u8, separate[1].object.get("text").?.string, "1 start, frame 1, game: "));
    try expect(std.mem.startsWith(u8, separate[3].object.get("text").?.string, "2, frame 31, game: "));
    for ([_]usize{ 2, 4 }) |at| {
        const picture = try decoded(arena, separate[at]);
        try expectEqual(@as(u32, 320), picture.width);
        try expectEqual(@as(u32, 180), picture.height);
    }

    const sheet = try answer(ctx, "{\"moments\":[{\"frames\":1},{\"frames\":30},{\"frames\":30}],\"width\":320,\"height\":180,\"sheet\":true}");
    try expectEqual(@as(usize, 3), sheet.len);
    try expect(std.mem.indexOf(u8, sheet[1].object.get("text").?.string, "-sheet.png") != null);
    const picture = try decoded(arena, sheet[2]);
    // Two to a row and a second row, with the gutters.
    try expect(picture.width > 640 and picture.width < 700);
    try expect(picture.height > 360 and picture.height < 400);
}

/// The tool's `content` blocks.
fn answer(ctx: tools.Context, arguments_json: []const u8) ![]const std.json.Value {
    const arguments = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, arguments_json, .{});
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    tools.call(ctx, "play_look", arguments.object, &out, &problem) catch |err| {
        std.debug.print("play_look did not run: {s}\n", .{problem});
        return err;
    };
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, document.written(), .{});
    try expect(parsed.object.get("isError") == null);
    return parsed.object.get("content").?.array.items;
}

/// An image block's picture.
fn decoded(arena: std.mem.Allocator, block: std.json.Value) !png.Image {
    try std.testing.expectEqualStrings("image/png", block.object.get("mimeType").?.string);
    const data = block.object.get("data").?.string;
    const decoder = std.base64.standard.Decoder;
    const bytes = try arena.alloc(u8, try decoder.calcSizeForSlice(data));
    try decoder.decode(bytes, data);
    return png.decode(arena, bytes);
}
