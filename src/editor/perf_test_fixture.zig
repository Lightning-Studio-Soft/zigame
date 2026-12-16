//! **The perf overlay's test fixture**: the whole shell (chat + preview, the
//! way `ui_dump.Run` lays it out) over an empty project with a slow script and
//! two idle ones, timed on a virtual clock that advances with the Lua the
//! session has run — so the budget line is crossed on the same frame on every
//! machine, and every number the overlay shows is reproducible to the pixel.
//!
//! Shared by `perf_overlay_tests.zig` and `gate13_perf_tests.zig`; a plain
//! module, not a test file, so both can name it.
const std = @import("std");
const dvui = @import("dvui");
const ops_mod = @import("../ops/ops.zig");
const api = @import("../ops/api.zig");
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;

/// Virtual nanoseconds per Lua VM instruction (the ops tests use the same).
pub const ns_per_instruction: i96 = 50;

/// ~20 ms of Lua a frame on the virtual clock: over a 16.6 ms budget alone.
pub const slow_source =
    \\function on_update(self, dt)
    \\  local total = 0
    \\  for i = 1, 200000 do total = total + i end
    \\end
;

/// A handful of instructions a frame.
pub const idle_source =
    \\function on_update(self, dt)
    \\  self.state.t = (self.state.t or 0) + dt
    \\end
;

/// A clock whose reading is the Lua the session has run so far.
pub const LuaClock = struct {
    session: *const Session,

    pub fn read(ctx: *anyopaque) i96 {
        const self: *LuaClock = @ptrCast(@alignCast(ctx));
        const scripts = self.session.scripts orelse return 0;
        return @as(i96, @intCast(scripts.instructions_total)) * ns_per_instruction;
    }
};

pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    clock: *LuaClock,
    run: ui_dump.Run,
    tower: api.Entity,
    coins: [2]api.Entity,

    /// The shell at `scale`, settled, the game stopped. `slow` leaves the
    /// slow script out when false (a steady scene).
    pub fn open(scale: f32, slow: bool) !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Perf", .{ .git = false });
        project.deinit();
        try write(root, "scripts/slow.lua", slow_source);
        try write(root, "scripts/idle.lua", idle_source);
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const clock = try allocator.create(LuaClock);
        errdefer allocator.destroy(clock);
        clock.* = .{ .session = session };
        session.setPerfClock(.{ .virtual = .{ .ctx = clock, .read = LuaClock.read } });

        const coin_a = try scripted(session, "Coin A", "scripts/idle.lua");
        const tower = if (slow) try scripted(session, "Tower", "scripts/slow.lua") else try scripted(session, "Tower", "scripts/idle.lua");
        const coin_b = try scripted(session, "Coin B", "scripts/idle.lua");

        self.* = .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .clock = clock,
            .run = undefined,
            .tower = tower,
            .coins = .{ coin_a, coin_b },
        };
        self.run = try ui_dump.Run.open(allocator, session, .shell, scale, .rest);
        // The shell claims the window chords (F3 among them) before either
        // pane draws, so a key works wherever the pointer is.
        self.run.scene.claim_window_keys = true;
        // What `Shell.update` hands the chat every frame: the shared selection
        // a card's Select writes into.
        self.run.scene.chat.selection = &self.run.scene.preview.drawer.state.selection;
        return self;
    }

    pub fn deinit(self: *Fixture) void {
        self.run.deinit();
        self.session.setPerfClock(null);
        self.session.deinit();
        allocator.destroy(self.clock);
        allocator.free(self.root);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    pub fn harness(self: *Fixture) *harness_mod.Harness {
        return &self.run.harness;
    }

    /// One frame of the shell: the chat folds what the session raised (the
    /// real loop's `pump` → `pumpAgent`), then both panes draw and the session
    /// ticks.
    pub fn draw(self: *Fixture) void {
        self.run.scene.chat.pumpAgent();
        self.run.scene.draw();
    }

    pub fn settle(self: *Fixture, frames: usize) !void {
        for (0..frames) |_| {
            try self.harness().open();
            self.draw();
            try self.harness().close();
        }
    }

    /// Press on a tagged widget one frame, release it the next, settle two.
    pub fn clickTag(self: *Fixture, tag: []const u8) !void {
        try self.harness().open();
        self.harness().moveToTag(tag) catch |err| {
            self.harness().close() catch {};
            std.debug.print("no visible widget tagged {s}\n", .{tag});
            return err;
        };
        try self.harness().press();
        self.draw();
        try self.harness().close();
        try self.harness().open();
        try self.harness().release();
        self.draw();
        try self.harness().close();
        try self.settle(2);
    }

    /// Put the pointer over the middle of the picture, so the preview owns the
    /// keyboard (its shortcuts follow the pointer).
    pub fn hoverPicture(self: *Fixture) !void {
        const rect = self.run.scene.preview.content_rect orelse return error.NoPicture;
        try self.harness().open();
        try self.harness().moveTo(rect.x + rect.w / 2, rect.y + rect.h / 2);
        self.draw();
        try self.harness().close();
    }

    /// Press one key, with no modifier, and settle.
    pub fn pressKey(self: *Fixture, code: dvui.enums.Key) !void {
        try self.harness().open();
        try self.harness().pressKey(code);
        self.draw();
        try self.harness().close();
        try self.settle(2);
    }

    /// One more frame, captured: every widget with its rect, tag and text.
    pub fn capture(self: *Fixture) !ui_dump.Dump {
        return ui_dump.captureUi(allocator, self.harness(), self, .{ .pane = .shell, .scale = self.harness().scale });
    }

    /// The perf warning cards in the chat.
    pub fn perfCards(self: *Fixture) usize {
        var count: usize = 0;
        for (self.run.scene.chat.convo.entries.items) |entry| {
            if (entry == .perf_warning) count += 1;
        }
        return count;
    }
};

fn write(root: []const u8, relative: []const u8, source: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ root, relative });
    defer allocator.free(path);
    if (std.fs.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(std.testing.io, dir);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = source });
}

fn scripted(session: *Session, name: []const u8, script: []const u8) !api.Entity {
    var buffer: [160]u8 = undefined;
    const json = try std.fmt.bufPrint(&buffer, "{{\"Transform\":{{}},\"Script\":{{\"path\":\"{s}\"}}}}", .{script});
    return session.ops().spawn(.{ .name = name, .components_json = json });
}

/// The first widget of `dump` carrying `tag`, or null.
pub fn tagged(dump: *const ui_dump.Dump, tag: []const u8) ?@import("ui_lint.zig").Widget {
    for (dump.frame.widgets) |widget| {
        if (std.mem.eql(u8, widget.tag, tag)) return widget;
    }
    return null;
}
