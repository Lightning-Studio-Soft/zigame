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
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const perf_overlay = @import("perf_overlay.zig");
const ops_mod = @import("../ops/ops.zig");
const api = @import("../ops/api.zig");
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");
const Widget = @import("ui_lint.zig").Widget;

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

/// A clock whose reading is the Lua the session has run so far, and what a
/// test lets pass between the frames.
pub const LuaClock = struct {
    session: *const Session,
    /// What one instruction takes. Set before Play.
    each_ns: i96 = ns_per_instruction,
    /// Passes before each frame of the shell. At none, every frame is at the
    /// same moment but for its Lua.
    between_ns: i96 = 0,
    passed_ns: i96 = 0,

    pub fn read(ctx: *anyopaque) i96 {
        const self: *LuaClock = @ptrCast(@alignCast(ctx));
        const scripts = self.session.scripts orelse return self.passed_ns;
        return @as(i96, @intCast(scripts.instructions_total)) * self.each_ns + self.passed_ns;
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
        return openIn(.{ .scale = scale }, slow);
    }

    pub fn openIn(options: ui_dump.Run.Options, slow: bool) !*Fixture {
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
        self.run = try ui_dump.Run.openWith(allocator, session, .shell, options);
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
        self.clock.passed_ns += self.clock.between_ns;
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

    /// The game plays for `frames`, and the window is drawn in the last of them
    /// alone, long enough to settle. A long play costs a test its windows,
    /// above all where a processor does a graphics card's work.
    pub fn play(self: *Fixture, frames: usize) !void {
        const drawn = @min(frames, 8);
        for (0..frames - drawn) |_| {
            self.clock.passed_ns += self.clock.between_ns;
            _ = self.session.advance(Session.fixed_dt);
        }
        try self.settle(drawn);
    }

    /// `frames` of the editor's window, each as its loop makes it (`game.zig`):
    /// the layout pass, the steps the game is owed, their picture, and the pass
    /// that is seen.
    pub fn window(self: *Fixture, frames: usize) !void {
        const scene = &self.run.scene;
        defer scene.pass = .only;
        for (0..frames) |_| for ([_]@TypeOf(scene.pass){ .settle, .visible }) |pass| {
            scene.pass = pass;
            try self.harness().open();
            scene.draw();
            try self.harness().close();
        };
    }

    /// Press on a tagged widget one frame, release it the next, settle two.
    pub fn clickTag(self: *Fixture, tag: []const u8) !void {
        try self.pressTag(tag);
        try self.settle(2);
    }

    /// The same up to the frame it is released in, for what comes right after.
    pub fn pressTag(self: *Fixture, tag: []const u8) !void {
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

/// Names no row has the room for: paths of sixty characters, the second one's
/// twice as wide as most, and an entity's.
pub const long_path = "scripts/characters/enemies/northern_gate/skeleton_archer.lua";
pub const wide_path = "scripts/WWWWWWWWWW/WWWWWWWWWWW/WWWWWWWWWWWWWWWW/WWWWWWWW.lua";
pub const long_entity = "The lamp over the northern gate that the guard lights at night";

comptime {
    std.debug.assert(long_path.len == 60 and wide_path.len == 60);
}

/// A row that begins with `path` tells which file it is, however little room it
/// has: the file's name is there, and what is cut is said to be.
pub fn expectSaysWhichFile(dump: *const ui_dump.Dump, tag: []const u8, path: []const u8, after: []const u8) !void {
    const row = tagged(dump, tag) orelse return notThere(tag);
    const whole = std.mem.startsWith(u8, row.text, path);
    const shown = if (std.mem.endsWith(u8, row.text, after)) row.text[0 .. row.text.len - after.len] else "";
    const cut = std.mem.startsWith(u8, shown, "…/") and std.mem.endsWith(u8, path, shown["…".len..]) and
        std.mem.endsWith(u8, shown, path[std.mem.lastIndexOfScalar(u8, path, '/').?..]);
    // What it says has the room it needs, or it was cut once more.
    if ((whole or cut) and !row.may_cut or row.min_size.?.w <= row.margin.?.w + 0.5) if (whole or cut) return;
    std.debug.print("{s} says \"{s}\", {d:.1} px wide in {d:.1}\n", .{ tag, row.text, row.min_size.?.w, row.margin.?.w });
    return error.WhichFile;
}

/// The first widget of `dump` carrying `tag`, or null.
pub fn tagged(dump: *const ui_dump.Dump, tag: []const u8) ?Widget {
    return dump.frame.widgets[indexOf(dump, tag) orelse return null];
}

fn indexOf(dump: *const ui_dump.Dump, tag: []const u8) ?usize {
    for (dump.frame.widgets, 0..) |*widget, index| if (std.mem.eql(u8, widget.tag, tag)) return index;
    return null;
}

/// What a page of the performance panel is measured by.
pub const PageLook = struct {
    /// Tags of what begins at the page's left edge. A button's is its word's.
    at_edge: []const []const u8 = &.{},
    /// Tags of the paragraphs that stand clear of whatever is above them.
    paragraphs: []const []const u8 = &.{},
    /// Everything there is to read goes into the panel.
    all_shown: bool = true,
};

/// **What every page of the performance panel is held to**, in one captured
/// frame at `scale`: the lint finds nothing; every number and every button has
/// the room it needs; the title, the names of the pages
/// and the words begin at one edge; a paragraph is further from the one above
/// than its own lines are from one another; no line is cut by the panel's lower
/// edge; and the panel ends under what it says, no taller than its first page.
pub fn expectPageLook(dump: *const ui_dump.Dump, scale: f32, look: PageLook) !void {
    const theme = ds.tokens.current;
    const widgets = dump.frame.widgets;
    const panel = indexOf(dump, perf_overlay.panel_tag) orelse return error.NoPanel;
    var fails = false;

    const edge = for (widgets, 0..) |*widget, index| {
        if (std.mem.eql(u8, widget.text, "Performance") and isUnder(widgets, index, panel)) break widget.content.x;
    } else return error.NoTitle;
    for ([_][]const []const u8{ &.{perf_overlay.Page.frames.tagName()}, look.at_edge }) |tags| for (tags) |tag| {
        const words = wordsOf(dump, tag) orelse return notThere(tag);
        if (@abs(words.content.x - edge) <= 0.5) continue;
        std.debug.print("@{d}: \"{s}\" begins at {d:.2}, and the title at {d:.2}\n", .{ scale, words.text, words.content.x, edge });
        fails = true;
    };

    for (look.paragraphs) |tag| {
        const below = indexOf(dump, tag) orelse return notThere(tag);
        const top = widgets[below].border.y;
        var above: f32 = 0;
        for (widgets, 0..) |*widget, index| {
            if (widget.text.len == 0 or index == below or !isUnder(widgets, index, panel)) continue;
            if (widget.border.bottom() <= top + 1) above = @max(above, widget.border.bottom());
        }
        if (top - above >= theme.space_sm - 0.5) continue;
        std.debug.print("@{d}: {s} is {d:.2} px under what is above it\n", .{ scale, tag, top - above });
        fails = true;
    }

    // The lint passes over what cannot be seen, and so over a number that was
    // left no room at all.
    for (widgets, 0..) |*widget, index| {
        if (widget.may_cut or widget.expand.isHorizontal() or !isUnder(widgets, index, panel)) continue;
        const wanted = (widget.min_size orelse continue).w;
        const given = (widget.margin orelse continue).w;
        if (wanted - given <= 0.5) continue;
        std.debug.print("@{d}: {s} \"{s}\" has {d:.2} px and needs {d:.2}\n", .{ scale, widget.label(), widget.text, given, wanted });
        fails = true;
    }

    const seen = scrolled(dump) orelse return error.NoScroll;
    const bottom = widgets[seen].border.bottom();
    var last: f32 = 0;
    // The lowest of the lines that are seen. The graph is one that has no words.
    var lowest: f32 = 0;
    for (widgets, 0..) |*widget, index| {
        const says = widget.text.len != 0 or std.mem.eql(u8, widget.tag, perf_overlay.graph_tag);
        if (!says or !isUnder(widgets, index, seen)) continue;
        last = @max(last, widget.border.bottom());
        if (widget.border.bottom() <= bottom + 0.5) lowest = @max(lowest, widget.border.bottom());
        if (widget.border.y >= bottom - 0.5 or widget.border.bottom() <= bottom + 0.5) continue;
        // Words of several lines may end under any of them.
        const lines = (widget.border.bottom() - bottom) / theme.line_height_md;
        if (std.mem.eql(u8, widget.name, "TextLayout") and @abs(lines - @round(lines)) * theme.line_height_md <= 1) {
            lowest = bottom;
            continue;
        }
        std.debug.print("@{d}: \"{s}\" is cut at its lower edge, {d:.2} px of it below\n", .{ scale, widget.text, widget.border.bottom() - bottom });
        fails = true;
    }
    if (look.all_shown and last > bottom + 0.5) {
        std.debug.print("@{d}: the page goes on {d:.2} px below the panel's edge\n", .{ scale, last - bottom });
        fails = true;
    }

    const height = widgets[panel].border.h;
    if (height > perf_overlay.panelHeight(scale) + 0.01) {
        std.debug.print("@{d}: the panel is {d:.2} tall, its first page {d:.2}\n", .{ scale, height, perf_overlay.panelHeight(scale) });
        fails = true;
    }
    // A control's word stands in the middle of its height.
    const room = widgets[panel].border.bottom() - lowest;
    if (room > theme.space_md + layout.control_height / 2) {
        std.debug.print("@{d}: the panel goes on {d:.2} px under the last thing it says\n", .{ scale, room });
        fails = true;
    }

    var findings = try dump.lint(allocator, .{});
    defer findings.deinit();
    for (findings.items) |*finding| {
        std.debug.print("@{d}: {s}:{d} {s} {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.widget, finding.message });
        fails = true;
    }
    if (fails) return error.NotLaidOut;
}

fn notThere(tag: []const u8) error{NotThere} {
    std.debug.print("nothing is tagged {s}\n", .{tag});
    return error.NotThere;
}

/// Close the panel with the editor's motion on, and hold it to what it was in
/// every frame until it is gone: as tall, and with what has one of `tags`.
pub fn expectFadesOutAsItWas(fixture: *Fixture, tags: []const []const u8) !void {
    fixture.harness().motion = true;
    defer fixture.harness().motion = false;
    const height = tall: {
        var dump = try fixture.capture();
        defer dump.deinit();
        break :tall (tagged(&dump, perf_overlay.panel_tag) orelse return error.NoPanel).border.h;
    };
    try fixture.pressTag(perf_overlay.close_tag);
    for (0..60) |frame| {
        errdefer std.debug.print("{d} frames after it was closed\n", .{frame + 1});
        var dump = try fixture.capture();
        defer dump.deinit();
        const panel = tagged(&dump, perf_overlay.panel_tag) orelse return std.testing.expect(frame > 1);
        try std.testing.expectEqual(height, panel.border.h);
        for (tags) |tag| if (tagged(&dump, tag) == null) return notThere(tag);
    }
    return error.StillThere;
}

/// Whether `words` are on the last line that is seen of the panel's page.
pub fn endsWith(dump: *const ui_dump.Dump, words: []const u8) bool {
    const said = seenAt(dump, words) orelse return false;
    return said >= (seenAt(dump, null) orelse 0) - 1;
}

/// Whether a whole line of the panel's page that is seen says `words`.
pub fn isSeen(dump: *const ui_dump.Dump, words: []const u8) bool {
    return seenAt(dump, words) != null;
}

/// Where the lowest line ends that is seen and says `words`. Null: any line.
fn seenAt(dump: *const ui_dump.Dump, words: ?[]const u8) ?f32 {
    const widgets = dump.frame.widgets;
    const seen = scrolled(dump) orelse return null;
    const bottom = widgets[seen].border.bottom();
    var lowest: ?f32 = null;
    for (widgets, 0..) |*widget, index| {
        if (widget.text.len == 0 or widget.border.bottom() > bottom + 0.5 or !isUnder(widgets, index, seen)) continue;
        if (words) |wanted| if (!std.mem.eql(u8, widget.text, wanted)) continue;
        lowest = @max(lowest orelse 0, widget.border.bottom());
    }
    return lowest;
}

/// What the panel lets be seen of its page: the scroll area in it.
fn scrolled(dump: *const ui_dump.Dump) ?usize {
    const panel = indexOf(dump, perf_overlay.panel_tag) orelse return null;
    for (dump.frame.widgets, 0..) |*widget, index| {
        if (std.mem.eql(u8, widget.name, "ScrollContainer") and isUnder(dump.frame.widgets, index, panel)) return index;
    }
    return null;
}

/// What `tag` says: its own words, or those of the first thing in it that has any.
pub fn wordsOf(dump: *const ui_dump.Dump, tag: []const u8) ?Widget {
    const widgets = dump.frame.widgets;
    const at = indexOf(dump, tag) orelse return null;
    if (widgets[at].text.len != 0 and !std.mem.eql(u8, widgets[at].name, "Button")) return widgets[at];
    for (widgets, 0..) |*widget, index| if (widget.text.len != 0 and index != at and isUnder(widgets, index, at)) return widget.*;
    return null;
}

fn isUnder(widgets: []const Widget, index: usize, ancestor: usize) bool {
    var at: ?usize = index;
    while (at) |place| : (at = widgets[place].parent) if (place == ancestor) return true;
    return false;
}
