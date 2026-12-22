//! **A picture on every checkpoint**, as a person meets it: the shell over a
//! real project, checkpoints made with the agent's own tool, and the timeline
//! and the `/history` sheet that show them.
const std = @import("std");
const tools = @import("../mcp/tools.zig");
const chat_pane = @import("chat_pane.zig");
const history_cards = @import("history_cards.zig");
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");
const headless = @import("../gpu/headless.zig");
const blocking_io = @import("../util/blocking_io.zig");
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
    scene: ui_dump.Scene,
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
            .scene = try ui_dump.Scene.init(allocator, harness, session),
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
        self.scene.deinit();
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
        const arena = arena_state.allocator();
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
        try self.settle(2);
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

    /// **`ZIGAME_HISTORY_SHOTS=<folder>`**: write the shell as a PNG at the
    /// named moments. Off by default: a normal run writes nothing.
    fn shot(self: *Stage, name: []const u8) !void {
        const folder = std.c.getenv("ZIGAME_HISTORY_SHOTS") orelse return;
        const harness = self.harness;
        const pixels = try headless.readback(allocator, harness.device.instance, harness.device.device, harness.device.queue, &harness.target);
        defer allocator.free(pixels);
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}@{d:.2}.png", .{ std.mem.span(folder), name, harness.scale });
        try ui_dump.writeShot(allocator, .{ .pixels = pixels, .width = harness.width, .height = harness.height }, path);
    }
};

test "checkpoint_pictures: the timeline and the history sheet show a picture for each checkpoint an agent made" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(@round(1280 * scale)), @intFromFloat(@round(720 * scale)));
        defer harness.deinit();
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
