//! Checkpoint thumbnails against a real project on disk, with a stub renderer
//! standing in for the editor's live one — the same shape `zigame screenshot`
//! uses, minus the GPU. What is proved here is the part the pure model cannot:
//! that the agent's own checkpoint tool leaves a file named after its short
//! sha, that the cache finds it, and that it follows what the session writes.
//! Who gets a picture and what it shows: `ops/checkpoint_pictures_tests.zig`.
const std = @import("std");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const cards = @import("history_cards.zig");
const thumbs = @import("history_thumbs.zig");
const World = @import("../ecs/world.zig").World;
const tools = @import("../mcp/tools.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A renderer that answers with a flat grey frame: enough for `image/png.zig`
/// to encode a real PNG, and no device anywhere near it.
const StubRenderer = struct {
    /// Renders asked for so far, so a test can prove one happened.
    calls: u32 = 0,
    /// The size the last call was asked for.
    last_width: u32 = 0,
    last_height: u32 = 0,
    last_camera: api.CameraChoice = .game,

    const vtable: ops_mod.Renderer.VTable = .{ .render = render };

    fn render(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        world: *const World,
        camera: api.CameraChoice,
        width: u32,
        height: u32,
        time: f32,
    ) anyerror![]u8 {
        _ = world;
        _ = time;
        const self: *StubRenderer = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        self.last_width = width;
        self.last_height = height;
        self.last_camera = camera;
        const pixels = try arena.alloc(u8, @as(usize, width) * height * 4);
        @memset(pixels, 0x40);
        return pixels;
    }

    fn ops(self: *StubRenderer) ops_mod.Renderer {
        return .{ .ctx = @ptrCast(self), .vtable = &vtable };
    }
};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    renderer: *StubRenderer,

    fn init(with_renderer: bool) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = true });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const renderer = try allocator.create(StubRenderer);
        renderer.* = .{};
        if (with_renderer) session.setRenderer(renderer.ops());
        return .{ .tmp = tmp, .root = root, .session = session, .renderer = renderer };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.destroy(self.renderer);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn exists(self: *Fixture, relative: []const u8) bool {
        const absolute = std.fs.path.join(allocator, &.{ self.root, relative }) catch return false;
        defer allocator.free(absolute);
        std.Io.Dir.cwd().access(std.testing.io, absolute, .{}) catch return false;
        return true;
    }

    /// One checkpoint, its full sha (caller frees).
    fn checkpoint(self: *Fixture, summary: []const u8) ![]u8 {
        _ = try self.session.ops().spawn(.{ .name = summary });
        const result = try self.session.ops().checkpoint(allocator, .{ .summary = summary, .kind = .direct_edit });
        return @constCast(result.commit);
    }
};

/// True when this machine has a usable `git`. A test that cannot run git is
/// skipped, not failed.
fn hasGit() bool {
    const result = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

test "a checkpoint leaves a thumbnail named by its short sha, and the cache finds it" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init(true);
    defer fixture.deinit();

    const sha = try fixture.checkpoint("add a crate");
    defer allocator.free(sha);
    try expect(sha.len >= 7);

    // The list is drawn before the picture is taken: absent, for one frame.
    var cache: thumbs.Cache = .init(allocator);
    defer cache.deinit();
    try expect(cache.get(fixture.session, sha[0..7]) == null);
    _ = fixture.session.pump();
    try expectEqual(@as(u32, 1), fixture.renderer.calls);
    // Drawn larger than it is kept, in the same shape.
    try expectEqual(cards.thumb_width * fixture.renderer.last_height, cards.thumb_height * fixture.renderer.last_width);

    var path_buffer: [64]u8 = undefined;
    const relative = cards.thumbPath(&path_buffer, sha);
    try expect(fixture.exists(relative));

    const bytes = cache.get(fixture.session, sha[0..7]) orelse return error.NoThumbnail;
    try expect(bytes.len > 8);
    try expect(std.mem.eql(u8, bytes[1..4], "PNG"));
    // A second read is the same address: dvui keys its texture cache on the
    // pointer, so a cache that reallocated would eventually draw one
    // checkpoint's picture on another's row.
    const again = cache.get(fixture.session, sha[0..7]) orelse return error.NoThumbnail;
    try expect(bytes.ptr == again.ptr);

    // A checkpoint nobody pictured is "absent", not an error: the row draws its
    // plate and asks again only when the session wrote one.
    try expect(cache.get(fixture.session, "0000000") == null);

    // The agent names a better picture for the same checkpoint: the row shows
    // it, and the first one's bytes stay where dvui may still know them.
    var shot_path: [64]u8 = undefined;
    const result = try fixture.session.ops().checkpoint(allocator, .{ .summary = "", .picture = cards.thumbPath(&shot_path, sha) });
    defer allocator.free(result.commit);
    try expectEqual(api.CheckpointPicture.used, result.picture);
    const replaced = cache.get(fixture.session, sha[0..7]) orelse return error.NoThumbnail;
    try expect(replaced.ptr != bytes.ptr);
    try expect(std.mem.eql(u8, bytes[1..4], "PNG"));
}

test "a session with no renderer captures nothing and says nothing" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init(false);
    defer fixture.deinit();

    const sha = try fixture.checkpoint("no renderer here");
    defer allocator.free(sha);
    _ = fixture.session.pump();

    var path_buffer: [64]u8 = undefined;
    try expect(!fixture.exists(cards.thumbPath(&path_buffer, sha)));

    var cache: thumbs.Cache = .init(allocator);
    defer cache.deinit();
    try expect(cache.get(fixture.session, sha[0..7]) == null);
}

test "a checkpoint made with the agent's tool leaves a picture, from the game's own camera" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    _ = try fixture.session.ops().spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\"}}" });

    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{ .writer = &out.writer };
    var problem: []const u8 = "";
    const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"summary\":\"add a crate\"}", .{});
    try tools.call(.{ .arena = arena, .io = std.testing.io, .ops = fixture.session.ops() }, "checkpoint", arguments.object, &json, &problem);
    // The editor's next frame.
    _ = fixture.session.pump();

    const log = try fixture.session.ops().history(allocator, .{ .limit = 1 });
    defer log.deinit();
    var path_buffer: [64]u8 = undefined;
    const relative = cards.thumbPath(&path_buffer, log.checkpoints[0].id);
    if (!fixture.exists(relative)) {
        std.debug.print("no {s} after the checkpoint tool\n", .{relative});
        return error.NoPicture;
    }
    try expectEqual(api.CameraChoice.game, fixture.renderer.last_camera);
}
