//! **The mouse and the agent see the same selection**.
//!
//! Found on the Phase 11 live drive (2026-09-24): with a platform selected in
//! the editor during Play, the MCP `get_selection` answered an empty selection.
//! Not a Play bug — the editor never told the session at all: its selection
//! (`context.Selection`, the drawer's) and the session's (`select` /
//! `get_selection` / `zigame://selection`) were two lists nobody kept in step,
//! in every play state, in both directions. These tests select in the editor
//! and read the session through the ops, a person-thread mailbox and the MCP
//! tool and resource — stopped, playing, paused and stopped again — and select
//! through the ops and read the editor.
const std = @import("std");

const ui_dump = @import("ui_dump.zig");
const harness_mod = @import("pane_test_harness.zig");
const preview_pane_mod = @import("preview_pane.zig");
const ops_mod = @import("../ops/ops.zig");
const api = @import("../ops/api.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");
const mcp_tools = @import("../mcp/tools.zig");
const mcp_resources = @import("../mcp/resources.zig");

const Session = ops_mod.Session;
const Harness = harness_mod.Harness;
const Entity = api.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// The platformer in the whole shell (chat | preview), stopped.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    harness: Harness,
    scene: *ui_dump.Scene,

    fn open(scale: f32) !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try project_mod.Project.createWithOptions(allocator, root, "platformer", "Selection", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const width: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(ui_dump.window_width)) * scale));
        const height: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(ui_dump.window_height)) * scale));
        self.* = .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .harness = try harness_mod.openShared(allocator, width, height),
            .scene = undefined,
        };
        errdefer self.harness.deinit();
        self.harness.scale = scale;
        self.harness.fixed_clock = true;
        self.scene = try ui_dump.Scene.create(allocator, &self.harness, session);
        try self.settle(ui_dump.Run.settle_frames);
        return self;
    }

    fn close(self: *Fixture) void {
        self.scene.destroy();
        self.harness.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    fn preview(self: *Fixture) *preview_pane_mod.PreviewPane {
        return &self.scene.preview;
    }

    /// Frames as the editor runs them: the session's mailbox pumped first,
    /// then both panes drawn (`game.runEditor`).
    fn settle(self: *Fixture, frames: usize) !void {
        for (0..frames) |_| {
            _ = self.session.pump();
            try self.harness.open();
            self.scene.draw();
            try self.harness.close();
        }
    }

    fn entityNamed(self: *Fixture, name: []const u8) !Entity {
        var iterator = self.session.world.entityIterator();
        while (iterator.next()) |entity| {
            const found = self.session.world.getName(entity) orelse continue;
            if (std.mem.eql(u8, found, name)) return entity;
        }
        return error.NoSuchEntity;
    }

    /// `get_selection` through the owner's ops.
    fn sessionSelection(self: *Fixture, out: []Entity) !struct { primary: ?Entity, entities: []Entity } {
        const result = try self.session.ops().getSelection(allocator);
        defer Session.freeSelection(allocator, result);
        const count = @min(out.len, result.entities.len);
        @memcpy(out[0..count], result.entities[0..count]);
        return .{ .primary = result.primary, .entities = out[0..count] };
    }

    fn expectSessionSelects(self: *Fixture, state: []const u8, primary: Entity, all: []const Entity) !void {
        var buffer: [8]Entity = undefined;
        const seen = try self.sessionSelection(&buffer);
        if (seen.primary != primary or !std.mem.eql(Entity, seen.entities, all)) {
            std.debug.print("{s}: the editor selects {any} (primary {d}) and get_selection answers {any} (primary {?d})\n", .{ state, all, primary, seen.entities, seen.primary });
            return error.SelectionsDisagree;
        }
    }
};

const scales = [_]f32{ 1, 1.75 };

test "the editor's selection is get_selection's, stopped, playing, paused and stopped again" {
    for (scales) |scale| {
        const fixture = try Fixture.open(scale);
        defer fixture.close();
        const platform = try fixture.entityNamed("Platform 1");
        const player = try fixture.entityNamed("Player");

        // A click in the editor (what the picture and the tree call).
        fixture.preview().drawer.state.select(platform);
        try fixture.settle(2);
        try fixture.expectSessionSelects("stopped", platform, &.{platform});

        fixture.preview().scene.play();
        try fixture.settle(10);
        try fixture.expectSessionSelects("playing", platform, &.{platform});
        // Shift-click during Play: a set, and the primary moves.
        fixture.preview().drawer.state.addSelected(player);
        try fixture.settle(2);
        try fixture.expectSessionSelects("playing, shift-click", player, &.{ platform, player });

        fixture.preview().scene.pause();
        try fixture.settle(2);
        try fixture.expectSessionSelects("paused", player, &.{ platform, player });

        fixture.preview().scene.stop();
        try fixture.settle(3);
        try fixture.expectSessionSelects("stopped again", player, &.{ platform, player });

        // A click on nothing clears both.
        fixture.preview().drawer.state.select(null);
        try fixture.settle(2);
        var buffer: [8]Entity = undefined;
        const cleared = try fixture.sessionSelection(&buffer);
        try expectEqual(@as(usize, 0), cleared.entities.len);
        try expectEqual(@as(?Entity, null), cleared.primary);
    }
}

test "the agent's select is what the editor shows" {
    for (scales) |scale| {
        const fixture = try Fixture.open(scale);
        defer fixture.close();
        const platform = try fixture.entityNamed("Platform 1");
        const player = try fixture.entityNamed("Player");
        fixture.preview().scene.play();
        try fixture.settle(10);

        try fixture.session.ops().select(.{ .entities = &.{ player, platform }, .primary = platform });
        try fixture.settle(2);
        const shown = &fixture.preview().drawer.state.selection;
        if (shown.primary() != platform or shown.count() != 2) {
            std.debug.print("@{d}: the agent selected Player and Platform 1; the editor shows {any}\n", .{ scale, shown.slice() });
            return error.SelectionsDisagree;
        }
        // …and the person's next click is the session's again.
        fixture.preview().drawer.state.select(player);
        try fixture.settle(2);
        try fixture.expectSessionSelects("after the person's click", player, &.{player});
    }
}

/// What the MCP listener thread does for a `tools/call get_selection` and a
/// `resources/read zigame://selection`, through the owner-thread mailbox.
const McpWorker = struct {
    done: std.atomic.Value(bool) = .init(false),
    failed: bool = false,
    tool: [512]u8 = undefined,
    tool_len: usize = 0,
    resource: [512]u8 = undefined,
    resource_len: usize = 0,

    fn run(self: *McpWorker, ops: api.Ops) void {
        defer self.done.store(true, .release);
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const ctx: mcp_tools.Context = .{ .arena = arena_state.allocator(), .io = blocking_io.io(), .ops = ops };
        var problem: []const u8 = "";
        {
            var output: std.Io.Writer.Allocating = .init(ctx.arena);
            var json: std.json.Stringify = .{ .writer = &output.writer };
            mcp_tools.call(ctx, "get_selection", null, &json, &problem) catch {
                self.failed = true;
                return;
            };
            self.tool_len = @min(self.tool.len, output.written().len);
            @memcpy(self.tool[0..self.tool_len], output.written()[0..self.tool_len]);
        }
        {
            var output: std.Io.Writer.Allocating = .init(ctx.arena);
            var json: std.json.Stringify = .{ .writer = &output.writer };
            mcp_resources.read(ctx, "zigame://selection", &json, &problem) catch {
                self.failed = true;
                return;
            };
            self.resource_len = @min(self.resource.len, output.written().len);
            @memcpy(self.resource[0..self.resource_len], output.written()[0..self.resource_len]);
        }
    }
};

test "the MCP tool and resource read the editor's selection through the mailbox during Play" {
    const fixture = try Fixture.open(1);
    defer fixture.close();
    const platform = try fixture.entityNamed("Platform 1");
    fixture.preview().scene.play();
    try fixture.settle(10);
    fixture.preview().drawer.state.select(platform);
    try fixture.settle(2);

    var worker: McpWorker = .{};
    const thread = try std.Thread.spawn(.{}, McpWorker.run, .{ &worker, fixture.session.threadSafeOps() });
    // The editor keeps drawing while the listener waits on the mailbox.
    while (!worker.done.load(.acquire)) {
        try fixture.settle(1);
        std.Thread.yield() catch {};
    }
    thread.join();
    try expect(!worker.failed);
    var want: [64]u8 = undefined;
    const needle = try std.fmt.bufPrint(&want, "\\\"primary\\\":{d}", .{platform});
    for ([_][]const u8{ worker.tool[0..worker.tool_len], worker.resource[0..worker.resource_len] }) |answer| {
        if (std.mem.indexOf(u8, answer, needle) == null) {
            std.debug.print("MCP answered: {s}\n", .{answer});
            return error.SelectionsDisagree;
        }
    }
}
