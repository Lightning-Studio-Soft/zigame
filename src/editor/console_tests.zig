//! The log drawer's console (`console.zig`):
//! how a line is read, what each kind does to the world and to the log, the
//! history and the watches — against a real `Session` — and then the same
//! things through the real preview pane with real keys at 1.0 and 1.75, with
//! the drawer linted clean. The log is read back from `log_buffer`, the world
//! from the World: never from the console's own word.
const std = @import("std");
const dvui = @import("dvui");
const console_mod = @import("console.zig");
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");
const preview_pane = @import("preview_pane.zig");
const layout = @import("layout.zig");
const bench = @import("../harness/bench.zig");
const log_buffer = @import("../ops/log_buffer.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");

const Session = ops_mod.Session;
const Console = console_mod.Console;
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A platformer session, stopped, with the default scene loaded.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        var project = try ops_mod.Project.createWithOptions(allocator, buffer[0..length], "platformer", "Console", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, buffer[0..length]);
        errdefer session.deinit();
        try session.loadDefaultScene();
        log_buffer.clear();
        return .{ .tmp = tmp, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        self.tmp.cleanup();
    }

    fn material(self: *Fixture, name: []const u8) []const u8 {
        const entity = self.session.findEntityByName(name).?;
        return self.session.world.getComponent(entity, components.MeshRenderer).?.getMaterial();
    }
};

/// A console line in the log at `level` containing `needle`.
fn logged(level: std.log.Level, needle: []const u8) bool {
    const snapshot = log_buffer.lock();
    defer snapshot.unlock();
    for (0..snapshot.len()) |index| {
        const entry = snapshot.get(index);
        if (entry.level != level) continue;
        if (!std.mem.eql(u8, entry.scopeName(), console_mod.log_scope)) continue;
        if (std.mem.indexOf(u8, entry.slice(), needle) != null) return true;
    }
    return false;
}

fn dumpLog() void {
    const snapshot = log_buffer.lock();
    defer snapshot.unlock();
    for (0..snapshot.len()) |index| {
        const entry = snapshot.get(index);
        std.debug.print("  [{s}] ({s}) {s}\n", .{ @tagName(entry.level), entry.scopeName(), entry.slice() });
    }
}

// ─── Reading a line ─────────────────────────────────────────────────────────

test "a line is a command, an op by name, a watch or Lua — in that order" {
    try expect(console_mod.classify("/play") == .command);
    try expect(console_mod.classify("  ") == .empty);
    const bare = console_mod.classify("get_state");
    try expectEqualStrings("get_state", bare.op.name);
    try expectEqualStrings("", bare.op.arguments);
    const with = console_mod.classify("get_entity {\"entity\": 3}");
    try expectEqualStrings("get_entity", with.op.name);
    try expectEqualStrings("{\"entity\": 3}", with.op.arguments);
    try expectEqualStrings("get_entity", console_mod.classify("get_entity{\"entity\":3}").op.name);
    // A tool's name that is not followed by arguments is Lua: `step = 3`
    // defines a console global, it does not step.
    try expect(console_mod.classify("step = 3") == .lua);
    try expect(console_mod.classify("Player.Transform.position.y") == .lua);
    // The approval bridge is not a capability anybody calls, and nor is the
    // agent's question to the person: the person IS the console's user.
    try expect(console_mod.classify("approve {}") == .lua);
    try expect(console_mod.classify("ask_person {}") == .lua);
    try expectEqualStrings("vars.coins", console_mod.classify(":watch vars.coins").watch);
    try expectEqual(@as(usize, 2), console_mod.classify(":unwatch 2").unwatch);
}

// ─── What each kind does ───────────────────────────────────────────────────

test "an op line runs through the tool door and its answer lands in the log, pretty" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var console: Console = .{};
    const player = fixture.session.findEntityByName("Player").?;
    var line: [64]u8 = undefined;
    const edit = console.run(allocator, fixture.session, try std.fmt.bufPrint(&line, "get_entity {{\"entity\": {d}}}", .{player}));
    try expect(edit == null);
    if (!logged(.info, "\"Transform\": {")) {
        dumpLog();
        return error.AnswerNotLogged;
    }
    try expect(logged(.debug, "› get_entity"));

    // A bad argument is the tool's own complaint, in the console's error colour.
    _ = console.run(allocator, fixture.session, "get_entity {\"entity\": \"Player\"}");
    try expect(logged(.warn, "entity"));
    _ = console.run(allocator, fixture.session, "get_entity {entity = 3}");
    try expect(logged(.warn, "not JSON"));
    // …and nothing the console said is an ENGINE error.
    try expectEqual(@as(usize, 0), log_buffer.errorCount());
}

test "a Lua write while stopped is one direct edit with its caption; a read is none" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var console: Console = .{};
    try expect(console.run(allocator, fixture.session, "Player.Transform.position.y") == null);
    try expect(logged(.info, "0.6"));

    const edit = console.run(allocator, fixture.session, "Ground.MeshRenderer = { material = \"red\" }") orelse return error.NoEdit;
    try expectEqualStrings("Console: Ground.MeshRenderer = { material = \"red\" }", edit.text());
    try expectEqualStrings("red", fixture.material("Ground"));

    // An error changes nothing and is no edit.
    try expect(console.run(allocator, fixture.session, "Nobody.Transform.position.y = 1") == null);
    try expect(logged(.warn, "console:1:"));
}

test "while playing, an edit is a play-mode change on the Keep card, and driving the game is not an edit" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var console: Console = .{};
    try fixture.session.ops().setPlayState(.playing);
    const ground = fixture.session.findEntityByName("Ground").?;
    var line: [160]u8 = undefined;
    const set = try std.fmt.bufPrint(&line, "set_component {{\"entity\": {d}, \"component\": \"MeshRenderer\", \"fields\": {{\"material\": \"gold\"}}}}", .{ground});
    try expect(console.run(allocator, fixture.session, set) == null);
    try expectEqualStrings("gold", fixture.material("Ground"));
    try expectEqual(@as(usize, 1), fixture.session.play_changes.count());
    try expect(logged(.info, "Keep card"));

    // Stepping moves the world, but it is playing the game, not tuning it.
    try expect(console.run(allocator, fixture.session, "step {\"frames\": 5}") == null);
    try expectEqual(@as(usize, 1), fixture.session.play_changes.count());
    try expect(console.run(allocator, fixture.session, "play_look {\"moments\": [{\"frames\": 5, \"look\": []}], \"from\": \"here\"}") == null);
    try expectEqual(@as(usize, 1), fixture.session.play_changes.count());
    // A Lua write while playing lands on the same list.
    _ = console.run(allocator, fixture.session, "Ground.MeshRenderer = { visible = false }");
    try expectEqual(@as(usize, 2), fixture.session.play_changes.count());
}

test "a / line runs through the chat's runner and its answer is echoed" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const Runner = struct {
        seen: [32]u8 = @splat(0),
        seen_len: usize = 0,
        fn run(ctx: *anyopaque, line: []const u8) []const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            @memcpy(self.seen[0..line.len], line);
            self.seen_len = line.len;
            return "Stepped 3 frames.";
        }
    };
    var runner: Runner = .{};
    var console: Console = .{ .commands = .{ .ctx = &runner, .run = Runner.run } };
    _ = console.run(allocator, fixture.session, "/step 3");
    try expectEqualStrings("/step 3", runner.seen[0..runner.seen_len]);
    try expect(logged(.info, "Stepped 3 frames."));

    // With no chat to ask, it says so rather than doing nothing.
    var alone: Console = .{};
    _ = alone.run(allocator, fixture.session, "/play");
    try expect(logged(.warn, "no chat"));
}

test "Up recalls what was run, newest first, and Down comes back to an empty line" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var console: Console = .{};
    _ = console.run(allocator, fixture.session, "1 + 1");
    _ = console.run(allocator, fixture.session, "get_state");
    _ = console.run(allocator, fixture.session, "get_state");
    console.recallHistory(true);
    try expectEqualStrings("get_state", std.mem.sliceTo(&console.input, 0));
    console.recallHistory(true);
    try expectEqualStrings("1 + 1", std.mem.sliceTo(&console.input, 0));
    console.recallHistory(true);
    try expectEqualStrings("1 + 1", std.mem.sliceTo(&console.input, 0));
    console.recallHistory(false);
    console.recallHistory(false);
    try expectEqualStrings("", std.mem.sliceTo(&console.input, 0));
}

test "a watch reads the live world every refresh, shows an error as an error, and :unwatch removes it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var console: Console = .{};
    _ = console.run(allocator, fixture.session, ":watch Player.Transform.position.x");
    console.addWatch("Plyer.Transform");
    try expectEqual(@as(usize, 2), console.watch_count);
    console.refreshWatches(fixture.session);
    try expectEqualStrings("0", console.watchText(0));
    try expect(!console.watches[1].ok);

    const player = fixture.session.findEntityByName("Player").?;
    fixture.session.world.getComponentMut(player, components.Transform).?.position[0] = 4.25;
    console.refreshWatches(fixture.session);
    try expectEqualStrings("4.25", console.watchText(0));

    // A watch never writes, whatever it says.
    const before = fixture.session.stateDigest();
    console.addWatch("Player.Transform = { position = { x = 9 } }");
    console.refreshWatches(fixture.session);
    try expectEqual(before, fixture.session.stateDigest());
    try expect(!console.watches[2].ok);

    _ = console.run(allocator, fixture.session, ":unwatch 2");
    try expectEqual(@as(usize, 2), console.watch_count);
    try expectEqualStrings("Player.Transform.position.x", console.watches[0].sourceText());
}

// ─── Through the real pane ──────────────────────────────────────────────────

const Pane = struct {
    fixture: Fixture,
    scene: *ui_dump.Scene,
    harness: *Harness,

    fn init(harness: *Harness) !*Pane {
        const self = try allocator.create(Pane);
        errdefer allocator.destroy(self);
        self.fixture = try Fixture.init();
        errdefer self.fixture.deinit();
        self.scene = try ui_dump.Scene.create(allocator, harness, self.fixture.session);
        self.harness = harness;
        return self;
    }

    fn deinit(self: *Pane) void {
        self.scene.destroy();
        self.fixture.deinit();
        allocator.destroy(self);
    }

    pub fn draw(self: *Pane) void {
        self.scene.preview.console.commands = self.scene.chat.consoleCommands();
        self.scene.draw();
        self.scene.ctx.text_input_active = self.harness.window().textInputRequested() != null;
    }

    fn settle(self: *Pane, frames: usize) !void {
        for (0..frames) |_| {
            try self.harness.open();
            self.draw();
            try self.harness.close();
        }
    }

    fn clickTag(self: *Pane, tag: []const u8) !void {
        if (self.harness.window().tags.get(tag) == null) {
            std.debug.print("@{d}: nothing is tagged \"{s}\"\n", .{ self.harness.scale, tag });
            return error.NoSuchTag;
        }
        try self.harness.open();
        try self.harness.moveToTag(tag);
        try self.harness.press();
        self.draw();
        try self.harness.close();
        try self.harness.open();
        try self.harness.release();
        self.draw();
        try self.harness.close();
        try self.settle(3);
    }

    fn type_(self: *Pane, text: []const u8) !void {
        try self.harness.open();
        try self.harness.typeText(text);
        self.draw();
        try self.harness.close();
        try self.settle(2);
    }

    fn key(self: *Pane, code: dvui.enums.Key) !void {
        try self.harness.open();
        try self.harness.pressKey(code);
        self.draw();
        try self.harness.close();
        try self.settle(2);
    }

    fn expectLintClean(self: *Pane, label: []const u8) !void {
        var lint = try self.harness.lintUi(self, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        for (lint.findings.items) |finding| {
            std.debug.print("console ({s}) @{d}: {s}:{d} {s}: {s}\n", .{ label, self.harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        }
        try expectEqual(@as(usize, 0), lint.findings.items.len);
    }
};

const Opened = struct { harness: *Harness, pane: *Pane };

fn openPane(scale: f32) !Opened {
    return openPaneIn(.{ 1920, 1080 }, scale);
}

fn openPaneIn(window: [2]u32, scale: f32) !Opened {
    const harness = try allocator.create(Harness);
    errdefer allocator.destroy(harness);
    harness.* = try harness_mod.openShared(allocator, window[0], window[1]);
    errdefer harness.deinit();
    harness.scale = scale;
    const pane = try Pane.init(harness);
    errdefer pane.deinit();
    try pane.settle(6);
    try pane.clickTag(preview_pane.logs_toggle_tag);
    return .{ .harness = harness, .pane = pane };
}

fn closePane(opened: anytype) void {
    opened.pane.deinit();
    opened.harness.deinit();
    allocator.destroy(opened.harness);
}

test "the console under the log: a line typed with real keys runs on Enter, answers in the log, and the drawer lints clean at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        const opened = try openPane(scale);
        defer closePane(opened);
        const pane = opened.pane;
        try pane.expectLintClean("empty console");
        try pane.clickTag(console_mod.input_tag);
        try pane.type_("Player.Transform.position");
        try pane.key(.enter);
        if (!logged(.info, "(0, 0.6, 2)")) {
            dumpLog();
            return error.AnswerNotLogged;
        }
        // The line is gone from the field, and the field keeps the keyboard.
        try expectEqualStrings("", std.mem.sliceTo(&pane.scene.preview.console.input, 0));
        try pane.type_("Ground.MeshRenderer = { material = \"red\" }");
        try pane.key(.enter);
        try expectEqualStrings("red", pane.fixture.material("Ground"));
        // A write while stopped is a direct edit: the strip says it, and the
        // agent's context ring has it.
        try expect(pane.scene.preview.direct_edits.count() > 0);
        try pane.expectLintClean("after two lines");

        // Up brings the last line back.
        try pane.key(.up);
        try expectEqualStrings("Ground.MeshRenderer = { material = \"red\" }", std.mem.sliceTo(&pane.scene.preview.console.input, 0));
    }
}

test "Watch turns the typed line into a live row over the log, and its × takes it away, at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        const opened = try openPane(scale);
        defer closePane(opened);
        const pane = opened.pane;
        try pane.clickTag(console_mod.input_tag);
        try pane.type_("Player.Transform.position.z");
        try pane.clickTag(console_mod.watch_tag);
        try expectEqual(@as(usize, 1), pane.scene.preview.console.watch_count);
        try expectEqualStrings("2", pane.scene.preview.console.watchText(0));
        try pane.expectLintClean("one watch");

        const player = pane.fixture.session.findEntityByName("Player").?;
        pane.fixture.session.world.getComponentMut(player, components.Transform).?.position[2] = -1.5;
        try pane.settle(2);
        try expectEqualStrings("-1.5", pane.scene.preview.console.watchText(0));

        try pane.clickTag(console_mod.unwatch_tag);
        try expectEqual(@as(usize, 0), pane.scene.preview.console.watch_count);
    }
}

// ─── The line under everything the drawer can hold ──────────────────────────

/// What the log drawer holds: lines of the log, and what stands over them.
const Holding = struct {
    name: []const u8,
    lines: usize = 0,
    watches: usize = 0,
    table: bool = false,
    errors: bool = false,

    fn put(self: Holding, pane: *Pane) !void {
        // Out of the drawer, which keeps its height while the pointer is in it.
        try pane.harness.open();
        try pane.harness.moveTo(4, 4);
        pane.draw();
        try pane.harness.close();
        const preview = &pane.scene.preview;
        log_buffer.clear();
        for (0..self.lines) |_| log_buffer.push(if (self.errors) .err else .info, "a line of the log");
        while (preview.console.watch_count > 0) preview.console.removeWatch(0);
        // The first one's value is a sentence: nothing of that name is there.
        for (0..self.watches) |index| preview.console.addWatch(if (index == 0) "Nobody.Transform.position.z" else "Player.Transform.position.z");
        preview.show_perf_table = self.table;
        preview.log_view = if (self.errors) .run_errors else .all;
        try pane.settle(4);
    }
};

test "the console's line stays at the foot of the log drawer, however long the log is and whatever stands over it" {
    const holdings = [_]Holding{
        .{ .name = "an empty log" },
        .{ .name = "seven lines", .lines = 7 },
        .{ .name = "a full log", .lines = log_buffer.capacity },
        .{ .name = "a full log under every watch", .lines = log_buffer.capacity, .watches = console_mod.max_watches },
        .{ .name = "a full log under the frame-time table", .lines = log_buffer.capacity, .table = true },
        .{ .name = "a run of errors", .lines = log_buffer.capacity, .errors = true },
    };
    var lost: usize = 0;
    for ([_][2]u32{ .{ 1920, 1080 }, .{ 1280, 720 } }) |window| for ([_]f32{ 1, 1.75 }) |scale| {
        const opened = try openPaneIn(window, scale);
        defer closePane(opened);
        for (holdings) |holding| {
            try holding.put(opened.pane);
            const line = opened.harness.window().tags.get(console_mod.input_tag) orelse return error.NoSuchTag;
            if (line.visible and line.rect.h >= layout.control_height * scale - 1) {
                try opened.pane.expectLintClean(holding.name);
                continue;
            }
            std.debug.print("{d}x{d} @{d}, {s}: the console's line is {d:.0} px high\n", .{ window[0], window[1], scale, holding.name, line.rect.h });
            lost += 1;
        }
    };
    try expectEqual(@as(usize, 0), lost);
}

test "the frame-time table is whole in the log drawer, with some of the log under it" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        const opened = try openPane(scale);
        defer closePane(opened);
        try (Holding{ .name = "", .lines = log_buffer.capacity, .table = true }).put(opened.pane);
        var dump = try ui_dump.captureUi(allocator, opened.harness, opened.pane, .{ .pane = .preview, .scale = scale });
        defer dump.deinit();
        const foot = opened.harness.window().tags.get(console_mod.row_tag) orelse return error.NoSuchTag;
        var systems: usize = 0;
        var cut: usize = 0;
        var lines: usize = 0;
        for (dump.frame.widgets) |widget| {
            if (!widget.visible or widget.border.h < 10) continue;
            if (std.mem.endsWith(u8, widget.text, " ms") and bench.System.parse(std.mem.sliceTo(widget.text, ' ')) != null) {
                systems += 1;
                // A label no wider than its words ends in "…" when rounding takes a hair of it.
                if (widget.border.w < (widget.min_size orelse return error.NothingAsked).w + 1) cut += 1;
            }
            if (std.mem.eql(u8, widget.text, "a line of the log") and widget.border.y + widget.border.h <= foot.rect.y / scale + 1) lines += 1;
        }
        if (systems == std.enums.values(bench.System).len and cut == 0 and lines >= 2) continue;
        std.debug.print("@{d}: {d} of {d} systems in the table, {d} of them with no room to spare, {d} lines of the log under it\n", .{ scale, systems, std.enums.values(bench.System).len, cut, lines });
        return error.TableCut;
    }
}
