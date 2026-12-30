//! **A picture on every checkpoint**, as a person meets it: the shell over a
//! real project, checkpoints made with the agent's own tool, and the timeline
//! and the `/history` sheet that show them.
const std = @import("std");
const tools = @import("../mcp/tools.zig");
const chat_pane = @import("chat_pane.zig");
const history_cards = @import("history_cards.zig");
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");
const api = @import("../ops/api.zig");
const blocking_io = @import("../util/blocking_io.zig");
const components = @import("../components/mod.zig");
const first_use = @import("../gpu/first_use_render_tests.zig");
const light_behind = @import("../gpu/light_behind.zig");
const ops_mod = @import("../ops/ops.zig");

const Harness = harness_mod.Harness;
const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

const Stage = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    scene: *ui_dump.Scene,
    harness: *Harness,

    fn init(harness: *Harness) !*Stage {
        const self = try allocator.create(Stage);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "platformer", "Platformer", .{ .git = true });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        self.* = .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .scene = try ui_dump.Scene.create(allocator, harness, session),
            .harness = harness,
        };
        // As `ProjectRuntime.start` does: the pictures come from the preview's
        // own renderer.
        session.setRenderer(self.scene.preview.scene.sessionRenderer());
        self.scene.live_preview = true;
        return self;
    }

    fn deinit(self: *Stage) void {
        self.session.setRenderer(null);
        self.scene.destroy();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    pub fn draw(self: *Stage) void {
        _ = self.session.pump();
        self.scene.chat.pumpAgent();
        self.scene.draw();
    }

    fn settle(self: *Stage, frames: usize) !void {
        for (0..frames) |_| {
            try self.harness.open();
            self.draw();
            try self.harness.close();
        }
    }

    /// One call of an agent's tool, on the session a click uses.
    fn call(self: *Stage, name: []const u8, arguments_json: []const u8) !void {
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        _ = try self.ask(arena_state.allocator(), name, arguments_json);
        try self.settle(2);
    }

    /// What a tool answers.
    fn ask(self: *Stage, arena: std.mem.Allocator, name: []const u8, arguments_json: []const u8) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(arena);
        var json: std.json.Stringify = .{ .writer = &out.writer };
        var problem: []const u8 = "";
        const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{});
        tools.call(.{ .arena = arena, .io = std.testing.io, .ops = self.session.ops() }, name, arguments.object, &json, &problem) catch |err| {
            std.debug.print("{s}: {s} ({s})\n", .{ name, problem, @errorName(err) });
            return err;
        };
        if (std.mem.indexOf(u8, out.written(), "\"isError\":true") != null) {
            std.debug.print("{s}: {s}\n", .{ name, out.written() });
            return error.ToolRefused;
        }
        return out.written();
    }

    /// Three checkpoints an agent makes in a turn: a thing in the game's view,
    /// a thing far out of it, and a script, which changes nothing on screen.
    fn work(self: *Stage) !void {
        try self.call("spawn", "{\"name\":\"Crate\",\"components\":{\"Transform\":{\"position\":[2,1,0]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"Material\":{\"base_color\":[0.95,0.35,0.05]}}}");
        try self.call("checkpoint", "{\"summary\":\"A crate beside the start\"}");
        try self.call("spawn", "{\"name\":\"Beacon\",\"components\":{\"Transform\":{\"position\":[240,3,-180],\"scale\":[2,6,2]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"Material\":{\"base_color\":[0.1,0.4,1.0]}}}");
        try self.call("checkpoint", "{\"summary\":\"A beacon at the far end of the level\"}");
        try self.session.project.writeFile("scripts/note.lua", "-- nothing on screen\n");
        try self.call("checkpoint", "{\"summary\":\"A script for the beacon's light\"}");
        try self.settle(4);
    }

    /// How many of the newest `count` checkpoints have a picture on disk.
    fn pictured(self: *Stage, count: usize) !usize {
        const log = try self.session.ops().history(allocator, .{ .limit = @intCast(count) });
        defer log.deinit();
        var found: usize = 0;
        for (log.checkpoints) |checkpoint| {
            var path_buffer: [64]u8 = undefined;
            const absolute = try self.session.project.resolve(allocator, history_cards.thumbPath(&path_buffer, checkpoint.id));
            defer allocator.free(absolute);
            std.Io.Dir.cwd().access(std.testing.io, absolute, .{}) catch continue;
            found += 1;
        }
        return found;
    }

    /// The newest checkpoint's picture, as its file has it.
    fn newest(self: *Stage, arena: std.mem.Allocator) ![]const u8 {
        const log = try self.session.ops().history(allocator, .{ .limit = 1 });
        defer log.deinit();
        var path_buffer: [64]u8 = undefined;
        const absolute = try self.session.project.resolve(arena, history_cards.thumbPath(&path_buffer, log.checkpoints[0].id));
        return std.Io.Dir.cwd().readFileAlloc(std.testing.io, absolute, arena, .limited(1 << 22));
    }

    /// **`ZIGAME_HISTORY_SHOTS=<folder>`**: write the shell as a PNG at the
    /// named moments. Off by default: a normal run writes nothing.
    fn shot(self: *Stage, name: []const u8) !void {
        const folder = std.c.getenv("ZIGAME_HISTORY_SHOTS") orelse return;
        const harness = self.harness;
        const pixels = try harness.readback(allocator);
        defer allocator.free(pixels);
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}@{d:.2}.png", .{ std.mem.span(folder), name, harness.scale });
        try ui_dump.writeShot(allocator, .{ .pixels = pixels, .width = harness.width, .height = harness.height }, path);
    }
};

/// The pictures an agent takes with a tool: its name and what it is called with.
const pictures = [_][2][]const u8{
    .{ "screenshot", "{\"path\":\".zigame/screenshots/light.png\",\"width\":64,\"height\":36}" },
    .{ "capture", "{\"path\":\".zigame/captures/light.png\",\"width\":64,\"height\":36}" },
    .{ "probe_pixels", "{\"render_width\":64,\"render_height\":36}" },
    .{ "play_look", "{\"moments\":[{\"frames\":1}],\"width\":64,\"height\":36}" },
};

test "checkpoint_pictures: the timeline and the history sheet show a picture for each checkpoint an agent made" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(@round(1280 * scale)), @intFromFloat(@round(720 * scale)));
        defer harness.deinit();
        harness.drawn = std.c.getenv("ZIGAME_HISTORY_SHOTS") != null;
        harness.scale = scale;
        const stage = try Stage.init(&harness);
        defer stage.deinit();
        try stage.settle(ui_dump.Run.settle_frames);
        try stage.work();

        stage.scene.chat.history_popover_open = true;
        try stage.settle(20);
        try stage.shot("timeline");
        stage.scene.chat.history_popover_open = false;
        stage.scene.chat.sheet = .{ .tab = .checkpoints };
        try stage.settle(20);
        try stage.shot("history-sheet");

        try std.testing.expectEqual(@as(usize, 3), try stage.pictured(3));
    }
}

test "checkpoint_pictures: with light still on its way a checkpoint's picture and an agent's are of that moment, and the agent hears what they lack" {
    var harness = try harness_mod.openShared(allocator, 640, 360);
    defer harness.deinit();
    harness.drawn = false;
    const stage = try Stage.init(&harness);
    defer stage.deinit();
    try stage.settle(ui_dump.Run.settle_frames);
    const renderer = &stage.scene.preview.scene.renderer;
    // Nobody looks at how right the light is here: one round of it will do.
    renderer.bounced.rounds = 1;
    const session = stage.session;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // As the editor's window has it, or all the light would be made in the frame that asks for it.
    renderer.setAssetLoading(@import("project_runtime.zig").preview_asset_loading);
    try stage.call("spawn", "{\"name\":\"Sky\",\"components\":{\"Environment\":{\"bounced_light\":\"off\"}}}");
    const sky = components.environment_mod.owner(&session.world).?;
    // One picture before, so that what each needs without the light is there.
    try stage.call("checkpoint", "{\"summary\":\"A sky\"}");
    // What the window's workers are given is made when this test says so, and no first picture waits for it.
    try first_use.hold(&renderer.pipeline.builder);
    renderer.bounced.behind.patience = 0;
    try stage.settle(2);
    try std.testing.expectEqual(1, try stage.pictured(1));
    const without = try stage.newest(arena);

    // The light is switched on, and changed again while it is being made: each time a checkpoint, and its picture in the next frame.
    for ([_][]const u8{ "medium", "low" }, 2..) |quality, count| {
        var buffer: [128]u8 = undefined;
        try session.ops().setComponent(.{ .entity = sky, .component = "Environment", .fields_json = try std.fmt.bufPrint(&buffer, "{{\"bounced_light\":\"{s}\"}}", .{quality}) });
        const checkpoint = try session.ops().checkpoint(allocator, .{ .summary = quality });
        allocator.free(checkpoint.commit);
        try stage.settle(1);
        try std.testing.expectEqual(count, try stage.pictured(count));
        // As the window shows it: whole, in the light of before.
        try expect(std.mem.eql(u8, without, try stage.newest(arena)));
        try expect(renderer.bounced.behind.shown == .off and renderer.bounced.behind.coming != null);
    }

    for (pictures) |one| try expect(std.mem.indexOf(u8, try stage.ask(arena, one[0], one[1]), api.late_light) != null);
    try expect(renderer.bounced.behind.shown == .off);

    // Once it is made they have it, also before the window shows any. The frame before is the window's, as `finish` needs it.
    try stage.settle(1);
    light_behind.finish(renderer);
    for (pictures) |one| try expect(std.mem.indexOf(u8, try stage.ask(arena, one[0], one[1]), api.late_light) == null);
    try session.project.writeFile("scripts/note.lua", "-- nothing on screen\n");
    try stage.call("checkpoint", "{\"summary\":\"A script\"}");
    try expect(!std.mem.eql(u8, without, try stage.newest(arena)));
}

test "checkpoint_pictures: on a lower picture quality a picture has the lesser light that the window shows, and none is begun for it" {
    var harness = try harness_mod.openShared(allocator, 640, 360);
    defer harness.deinit();
    harness.drawn = false;
    const stage = try Stage.init(&harness);
    defer stage.deinit();
    try stage.settle(ui_dump.Run.settle_frames);
    const renderer = &stage.scene.preview.scene.renderer;
    // Nobody looks at how right the light is here: one round of it will do.
    renderer.bounced.rounds = 1;
    const behind = &renderer.bounced.behind;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    renderer.setAssetLoading(@import("project_runtime.zig").preview_asset_loading);
    // The scene asks for more than Low makes of it.
    try stage.session.ops().setRenderingSettings("{\"resolution\":{\"quality\":\"low\"}}");
    try stage.call("spawn", "{\"name\":\"Sky\",\"components\":{\"Environment\":{\"bounced_light\":\"high\"}}}");
    for (0..200) |_| {
        try stage.settle(1);
        if (behind.shown != .off) break;
        light_behind.finish(renderer);
    }
    try expect(behind.shown == .low and behind.coming == null);
    // From here on whatever is begun stays unfinished.
    try first_use.hold(&renderer.pipeline.builder);
    for (pictures) |one| {
        try stage.settle(1);
        const answer = try stage.ask(arena, one[0], one[1]);
        if (std.mem.indexOf(u8, answer, api.late_light) != null or behind.coming != null) {
            std.debug.print("{s}: {s}\n", .{ one[0], answer });
            return error.LightWasBegunForAPicture;
        }
    }
    try stage.call("checkpoint", "{\"summary\":\"A sky\"}");
    try std.testing.expectEqual(1, try stage.pictured(1));
    try expect(behind.shown == .low and behind.coming == null);
}
