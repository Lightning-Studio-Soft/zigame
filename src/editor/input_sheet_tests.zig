//! **The `/input` sheet**, both halves: the model (`editor/input_sheet.zig`)
//! with no GPU, and the sheet itself driven with a real mouse and a real key
//! through the pane harness.
//!
//! Written before the sheet existed (2026-09-06): the first run was
//! `error.TagNotFound` on `input-sheet`.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const input_sheet = @import("input_sheet.zig");
const settings_sheet = @import("settings_sheet.zig");
const harness_mod = @import("pane_test_harness.zig");
const preview_pane_mod = @import("preview_pane.zig");
const context_mod = @import("context.zig");
const ops_mod = @import("../ops/ops.zig");
const action_map = @import("../runtime/action_map.zig");
const blocking_io = @import("../util/blocking_io.zig");
const ui_lint = @import("ui_lint.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

// ─── The model ──────────────────────────────────────────────────────────────

test "a captured press goes in the list it belongs to, not the one that asked" {
    // A person rebinding a KEY who presses a gamepad button meant the gamepad.
    try expectEqual(input_sheet.SourceList.keys, input_sheet.listFor(.keys, .key));
    try expectEqual(input_sheet.SourceList.buttons, input_sheet.listFor(.keys, .button));
    try expectEqual(input_sheet.SourceList.axes, input_sheet.listFor(.keys, .axis));
    try expectEqual(input_sheet.SourceList.mouse, input_sheet.listFor(.keys, .mouse));
    // …and the negative half stays negative: rebinding "left" by pressing a
    // d-pad direction means the negative button, not the positive one.
    try expectEqual(input_sheet.SourceList.negative_buttons, input_sheet.listFor(.negative_keys, .button));
    try expectEqual(input_sheet.SourceList.negative_keys, input_sheet.listFor(.negative_buttons, .key));
    // An axis has no sign of its own here: the `-` prefix carries it.
    try expectEqual(input_sheet.SourceList.axes, input_sheet.listFor(.negative_keys, .axis));
}

test "a dvui key code is named the way the map spells it" {
    // SDL's own names, which is what `project.json` holds and what the hosts
    // report — a binding written any other way is a binding nothing pushes.
    try expectEqualStrings("A", input_sheet.keyName(.a));
    try expectEqualStrings("Space", input_sheet.keyName(.space));
    try expectEqualStrings("Left Shift", input_sheet.keyName(.left_shift));
    try expectEqualStrings("Left", input_sheet.keyName(.left));
    try expectEqualStrings("1", input_sheet.keyName(.one));
    try expectEqualStrings("Escape", input_sheet.keyName(.escape));
    // …and Escape is never captured: it is how a person gets out.
    try expect(input_sheet.isEscapeKey(.escape));
    try expect(!input_sheet.isEscapeKey(.a));
}

test "the names the drawer spells are names the map accepts" {
    // The other half of the same claim, checked against the map itself rather
    // than against a list written twice: every default binding's name must
    // survive a round trip through the map's own vocabulary checks.
    for (action_map.defaults.table) |row| {
        for (row.buttons) |name| try expect(action_map.isKnownButton(name));
        for (row.negative_buttons) |name| try expect(action_map.isKnownButton(name));
        for (row.mouse) |name| try expect(action_map.isKnownMouse(name));
        for (row.axes) |name| {
            const bare = if (name.len > 0 and name[0] == '-') name[1..] else name;
            try expect(action_map.isKnownAxis(bare));
        }
    }
}

test "a binding list replaces in place and appends past the end" {
    var names: input_sheet.Names = .{};
    names.add("A");
    names.add("D");
    try expectEqual(@as(u8, 2), names.count);
    names.put(0, "Left");
    try expectEqualStrings("Left", names.get(0));
    try expectEqualStrings("D", names.get(1));
    // Past the end is "a new one", which is what the `+` chip asks for.
    names.put(2, "Right");
    try expectEqual(@as(u8, 3), names.count);
    try expectEqualStrings("Right", names.get(2));
    // Replacing a longer name with a shorter one leaves no tail behind.
    names.put(0, "W");
    try expectEqualStrings("W", names.get(0));
    for (names.text[0][1..]) |byte| try expectEqual(@as(u8, 0), byte);
    // Past the cap it stops rather than writing off the end.
    for (0..input_sheet.max_bindings + 4) |_| names.add("x");
    try expectEqual(@as(usize, input_sheet.max_bindings), names.count);
}

test "the filter reads names, descriptions and bindings" {
    var row: input_sheet.Row = .{};
    @memcpy(row.name_text[0..4], "jump");
    row.name_len = 4;
    @memcpy(row.desc_text[0..4], "Hop!");
    row.desc_len = 4;
    row.keys.add("Space");
    row.buttons.add("south");

    try expect(input_sheet.matches(&row, ""));
    try expect(input_sheet.matches(&row, "JUM"));
    try expect(input_sheet.matches(&row, "hop"));
    try expect(input_sheet.matches(&row, "space"));
    try expect(input_sheet.matches(&row, "south"));
    try expect(!input_sheet.matches(&row, "trigger"));

    const rows = [_]input_sheet.Row{row};
    try expectEqual(@as(usize, 1), input_sheet.visibleCount(&rows, "jump"));
    try expectEqual(@as(usize, 0), input_sheet.visibleCount(&rows, "fire"));
}

test "an action is lit only past the dead-zone-shaped threshold" {
    var row: input_sheet.Row = .{};
    row.value = 0;
    try expect(!row.lit());
    row.value = 0.02;
    try expect(!row.lit());
    row.value = -1;
    try expect(row.lit());
    row.value = 0.9;
    try expect(row.lit());
}

// ─── The sheet, in a real frame ─────────────────────────────────────────────

/// A project with the default input map, and the preview pane over it.
pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    preview: preview_pane_mod.PreviewPane,
    ctx: context_mod.Context,
    harness: *Harness,

    pub fn init(harness: *Harness) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "top_down_2d", "InputSheet", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .preview = preview_pane_mod.PreviewPane.init(
                allocator,
                harness.device.device,
                harness.device.queue,
                harness.device.instance,
                &harness.overlay.renderer,
                session,
            ),
            .ctx = .{
                .window = undefined,
                .now = 1.0,
                .dt = Session.fixed_dt,
                .settle_pass = true,
                .text_input_active = false,
                .fps = 60,
                .frame_ms = 16,
            },
            .harness = harness,
        };
    }

    pub fn deinit(self: *Fixture) void {
        self.preview.deinit();
        self.session.deinit();
        self.tmp.cleanup();
        allocator.free(self.root);
    }

    pub fn draw(self: *Fixture) void {
        var root = ds.windowFrame(@src()).focused(true).draw();
        self.preview.draw(&self.ctx);
        root.deinit();
        self.session.tick(Session.fixed_dt);
        self.ctx.now += Session.fixed_dt;
    }

    pub fn settle(self: *Fixture, count: usize) !void {
        for (0..count) |_| {
            try self.harness.open();
            self.draw();
            try self.harness.close();
        }
    }

    pub fn tagged(self: *Fixture, name: []const u8) ?dvui.TagData {
        return self.harness.window().tags.get(name);
    }

    /// Scroll the list down until all of what is tagged `name` shows.
    fn scrollTo(self: *Fixture, name: []const u8) !void {
        for (0..100) |_| {
            const found = self.tagged(name) orelse return error.TagNotFound;
            const view = self.tagged(input_sheet.view_tag) orelse return error.TagNotFound;
            if (found.visible and found.rect.y >= view.rect.y and found.rect.y + found.rect.h <= view.rect.y + view.rect.h) return;
            self.preview.input.scroll.viewport.y += 16;
            try self.settle(2);
        }
        return error.TagNotVisible;
    }

    pub fn clickTag(self: *Fixture, name: []const u8) !void {
        try @import("settings_pages_tests.zig").reachPage(self.harness, self, name);
        const found = self.tagged(name) orelse return error.TagNotFound;
        if (!found.visible) return error.TagNotVisible;
        const middle = found.rect.center();
        try self.harness.open();
        try self.harness.moveTo(middle.x, middle.y);
        try self.harness.press();
        try self.harness.release();
        self.draw();
        try self.harness.close();
        try self.settle(2);
    }
};

test "the sheet lists every action, and its live value is the one get_input_map reports" {
    var harness = try harness_mod.openShared(allocator, 1100, 900);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);

    fixture.preview.openInput("");
    try fixture.settle(6);
    try expect(fixture.tagged(input_sheet.sheet_tag) != null);
    try expect(fixture.preview.input.slice().len >= action_map.defaults.table.len);

    // Nothing is pushed, so nothing is lit — the control that proves the lit
    // arm below is measuring something.
    try expect(!fixture.preview.input.anyActionLit());

    try fixture.session.ops().setPlayState(.playing);
    try fixture.settle(2);
    try fixture.session.ops().injectInput(.{ .kind = .key, .name = "D", .phase = .hold });
    try fixture.settle(4);
    try expect(fixture.preview.input.anyActionLit());

    // …and the number the sheet shows is the number the op reports, for every
    // action: the sheet reads the session's own map to avoid ~200 allocations
    // a frame, and this is what keeps that shortcut honest.
    const map = try fixture.session.ops().getInputMap(allocator);
    defer Session.freeInputMap(allocator, map);
    for (fixture.preview.input.slice()) |*row| {
        for (map) |action| {
            if (!std.mem.eql(u8, action.name, row.name())) continue;
            try std.testing.expectApproxEqAbs(action.value, row.value, 0.0001);
        }
    }
    try fixture.session.ops().setPlayState(.stopped);
    try fixture.settle(2);
}

test "clicking a binding and pressing a key rebinds it, through the op and into project.json" {
    var harness = try harness_mod.openShared(allocator, 1100, 900);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);

    fixture.preview.openInput("");
    try fixture.settle(6);
    const action = fixture.preview.input.firstActionName();
    try expect(action.len > 0);

    // Click the first binding chip: the sheet says it is waiting.
    try expect(!fixture.preview.input.isListening());
    try fixture.clickTag(input_sheet.first_binding_tag);
    try expect(fixture.preview.input.isListening());
    try expect(fixture.tagged(input_sheet.listening_tag) != null);

    // Escape cancels rather than binding Escape.
    try harness.open();
    try harness.pressKey(.escape);
    fixture.draw();
    try harness.close();
    try fixture.settle(2);
    try expect(!fixture.preview.input.isListening());

    // …and a real key becomes the binding.
    try fixture.clickTag(input_sheet.first_binding_tag);
    try harness.open();
    try harness.pressKey(.j);
    fixture.draw();
    try harness.close();
    try fixture.settle(3);
    try expect(!fixture.preview.input.isListening());

    const map = try fixture.session.ops().getInputMap(allocator);
    defer Session.freeInputMap(allocator, map);
    var bound = false;
    for (map) |row| {
        if (!std.mem.eql(u8, row.name, action)) continue;
        for (row.keys) |key| {
            if (std.mem.eql(u8, key, "J")) bound = true;
        }
        for (row.negative_keys) |key| {
            if (std.mem.eql(u8, key, "J")) bound = true;
        }
    }
    try expect(bound);

    // It went through `set_input_map`, which writes `project.json` and reads it
    // straight back — so the file says it too.
    const manifest = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(manifest);
    try expect(std.mem.indexOf(u8, manifest, "\"J\"") != null);
}

test "project input settings share bindings with the input sheet and own captured shortcut keys" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 1920, 1440);
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        try fixture.settle(6);
        fixture.preview.openSettings();
        try fixture.settle(6);
        try fixture.clickTag("settings.input-tab");
        try expectCleanInputLayout(&harness, &fixture);
        try expect(fixture.tagged("settings-sheet") != null);
        try expect(!fixture.preview.input.open);
        const action = try allocator.dupe(u8, fixture.preview.input.firstActionName());
        defer allocator.free(action);
        try expect(action.len > 0);
        try fixture.clickTag(input_sheet.first_binding_tag);
        try expect(fixture.preview.input.isListening());
        try expectCleanInputLayout(&harness, &fixture);
        try harness.open();
        try harness.pressKey(.end);
        fixture.draw();
        try harness.close();
        try fixture.settle(3);
        try expect(!fixture.preview.input.isListening());
        const map = try fixture.session.ops().getInputMap(allocator);
        defer Session.freeInputMap(allocator, map);
        var bound = false;
        for (map) |row| {
            if (!std.mem.eql(u8, row.name, action)) continue;
            for (row.keys) |key| if (std.ascii.eqlIgnoreCase(key, "End")) {
                bound = true;
            };
            for (row.negative_keys) |key| if (std.ascii.eqlIgnoreCase(key, "End")) {
                bound = true;
            };
        }
        try expect(bound);
        try expectEqual(@as(usize, 1), fixture.preview.direct_edits.count());
        try fixture.clickTag(input_sheet.first_binding_tag);
        try fixture.clickTag("settings.appearance-tab");
        try expect(!fixture.preview.input.isListening());
        fixture.preview.openInput(action);
        try fixture.settle(6);
        try expect(!fixture.preview.settings_sheet.open);
        try expectEqualStrings(action, fixture.preview.input.firstActionName());
        try expect(fixture.tagged(input_sheet.first_binding_tag) != null);
    }
}

test "project input settings capture fresh controller buttons while stopped" {
    var harness = try harness_mod.openShared(allocator, 1100, 900);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    var held: @import("../runtime/input_map.zig").HostInput = .{};
    fixture.preview.input.device_input = &held;
    held.add("north");
    fixture.preview.openInput("");
    try fixture.settle(6);
    const action = try allocator.dupe(u8, fixture.preview.input.firstActionName());
    defer allocator.free(action);
    try fixture.clickTag(input_sheet.first_binding_tag);
    try fixture.settle(3);
    try expect(fixture.preview.input.isListening());
    held.clear();
    try fixture.settle(2);
    held.add("north");
    try fixture.settle(3);
    try expect(!fixture.preview.input.isListening());
    const map = try fixture.session.ops().getInputMap(allocator);
    defer Session.freeInputMap(allocator, map);
    var bound = false;
    for (map) |row| {
        if (!std.mem.eql(u8, row.name, action)) continue;
        for (row.buttons) |button| {
            if (std.mem.eql(u8, button, "north")) bound = true;
        }
        for (row.negative_buttons) |button| {
            if (std.mem.eql(u8, button, "north")) bound = true;
        }
    }
    try expect(bound);
    try expectEqual(@import("../ops/api.zig").PlayState.stopped, fixture.session.play_state);
}

test "project input settings filter and reset bindings in a compact editor at 175 percent" {
    var harness = try harness_mod.openShared(allocator, 1280, 720);
    defer harness.deinit();
    harness.scale = 1.75;
    harness.fixed_clock = true;
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.session.ops().setInputMap(.{ .action = "jump", .keys = &.{"Q"} });
    try fixture.settle(6);
    fixture.preview.openSettings();
    try fixture.settle(6);
    try fixture.clickTag("settings.input-tab");
    try fixture.scrollTo(input_sheet.first_binding_tag);
    try fixture.clickTag(input_sheet.first_binding_tag);
    try expect(fixture.preview.input.isListening());
    try expectCleanInputLayout(&harness, &fixture);
    try fixture.clickTag(input_sheet.filter_tag);
    try expect(!fixture.preview.input.isListening());
    try harness.open();
    try harness.typeText("jump");
    fixture.draw();
    try harness.close();
    try fixture.settle(6);
    try expectEqualStrings("jump", fixture.preview.input.firstActionName());
    try fixture.clickTag(input_sheet.reset_tag);
    const map = try fixture.session.ops().getInputMap(allocator);
    defer Session.freeInputMap(allocator, map);
    var reset = false;
    for (map) |row| {
        if (!std.mem.eql(u8, row.name, "jump")) continue;
        for (row.keys) |key| {
            if (std.mem.eql(u8, key, "Space")) reset = true;
        }
    }
    try expect(reset);
    try fixture.settle(24);
    try blessTagged(&harness, &fixture, "settings_input_compact@1.75", "settings-sheet", 8, &settings_sheet.source_files, 0);
}

test "project input settings capture deliberate stick direction and ignore a held stick" {
    var harness = try harness_mod.openShared(allocator, 1100, 900);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.session.ops().setInputMap(.{ .action = "stickprobe", .kind = .axis, .keys = &.{"J"} });
    var held: @import("../runtime/input_map.zig").HostInput = .{};
    held.setAxis("leftx", -0.9);
    fixture.preview.input.device_input = &held;
    fixture.preview.openSettings();
    try fixture.settle(6);
    try fixture.clickTag("settings.input-tab");
    try fixture.clickTag(input_sheet.filter_tag);
    try harness.open();
    try harness.typeText("stickprobe");
    fixture.draw();
    try harness.close();
    try fixture.settle(4);
    try fixture.clickTag(input_sheet.first_binding_tag);
    try fixture.settle(3);
    try expect(fixture.preview.input.isListening());
    held.clear();
    held.setAxis("leftx", -0.3);
    try fixture.settle(3);
    try expect(fixture.preview.input.isListening());
    held.clear();
    held.setAxis("leftx", -0.8);
    try fixture.settle(3);
    try expect(!fixture.preview.input.isListening());
    const map = try fixture.session.ops().getInputMap(allocator);
    defer Session.freeInputMap(allocator, map);
    var bound = false;
    for (map) |action| {
        if (!std.mem.eql(u8, action.name, "stickprobe")) continue;
        for (action.axes) |axis| {
            if (std.mem.eql(u8, axis, "-leftx")) bound = true;
        }
    }
    try expect(bound);
}

test "project input settings capture mouse buttons and let navigation cancel capture" {
    var harness = try harness_mod.openShared(allocator, 1100, 900);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.session.ops().setInputMap(.{ .action = "mouseprobe", .mouse = &.{"left"} });
    fixture.preview.openInput("mouseprobe");
    try fixture.settle(6);
    try fixture.clickTag(input_sheet.first_binding_tag);
    try expect(fixture.preview.input.isListening());
    try harness.open();
    try harness.pressButton(.right);
    try harness.releaseButton(.right);
    fixture.draw();
    try harness.close();
    try fixture.settle(3);
    try expect(!fixture.preview.input.isListening());
    const map = try fixture.session.ops().getInputMap(allocator);
    defer Session.freeInputMap(allocator, map);
    var bound = false;
    for (map) |action| {
        if (!std.mem.eql(u8, action.name, "mouseprobe")) continue;
        for (action.mouse) |button| {
            if (std.mem.eql(u8, button, "Mouse2")) bound = true;
        }
    }
    try expect(bound);
    try fixture.clickTag(input_sheet.first_binding_tag);
    try fixture.clickTag("input-close");
    try expect(!fixture.preview.input.open);
    try expect(!fixture.preview.input.isListening());
    fixture.preview.openSettings();
    try fixture.settle(6);
    try fixture.clickTag("settings.input-tab");
    try fixture.clickTag(input_sheet.filter_tag);
    try harness.open();
    try harness.typeText("mouseprobe");
    fixture.draw();
    try harness.close();
    try fixture.settle(4);
    try fixture.clickTag(input_sheet.first_binding_tag);
    try fixture.clickTag("settings.appearance-tab");
    try expect(fixture.preview.settings_sheet.page == .appearance);
    try expect(!fixture.preview.input.isListening());
    try fixture.clickTag("settings.input-tab");
    try fixture.clickTag(input_sheet.first_binding_tag);
    try fixture.clickTag("settings.close");
    try expect(!fixture.preview.settings_sheet.open);
    try expect(!fixture.preview.input.isListening());
}

fn expectCleanInputLayout(harness: *Harness, fixture: *Fixture) !void {
    try fixture.settle(12);
    var result = try harness.lintUi(fixture, allocator);
    defer result.dump.deinit();
    defer result.findings.deinit();
    var found: usize = 0;
    for (result.findings.items) |finding| {
        if (!settings_sheet.isOwnSource(finding.src_file)) continue;
        std.debug.print("{s}:{d}: {s}: {s}\n", .{ finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        found += 1;
    }
    // And every word of the page is whole.
    found += @import("settings_pages_tests.zig").wordsWrong(result.dump.frame.widgets, .input, harness.scale);
    try expectEqual(@as(usize, 0), found);
}

test "reset puts every default action back" {
    var harness = try harness_mod.openShared(allocator, 1100, 900);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);
    fixture.preview.openInput("");
    try fixture.settle(6);

    // Break one action on purpose, through the op the sheet uses.
    try fixture.session.ops().setInputMap(.{ .action = "jump", .keys = &.{"Q"} });
    fixture.preview.input.refresh(fixture.session, allocator);
    try fixture.settle(2);
    {
        const map = try fixture.session.ops().getInputMap(allocator);
        defer Session.freeInputMap(allocator, map);
        for (map) |row| {
            if (!std.mem.eql(u8, row.name, "jump")) continue;
            try expectEqual(@as(usize, 1), row.keys.len);
            try expectEqualStrings("Q", row.keys[0]);
        }
    }

    try fixture.clickTag(input_sheet.reset_tag);
    try fixture.settle(3);
    const map = try fixture.session.ops().getInputMap(allocator);
    defer Session.freeInputMap(allocator, map);
    var space = false;
    for (map) |row| {
        if (!std.mem.eql(u8, row.name, "jump")) continue;
        for (row.keys) |key| {
            if (std.mem.eql(u8, key, "Space")) space = true;
        }
    }
    try expect(space);
}

// ─── The fixture helper the three Phase 10 surfaces share ───────────────────
//
// It lives in a `_tests.zig` file on purpose: it reads `@import("ui_paths")`,
// which the build adds to the FULL TEST module only, so a file the engine
// itself can reach may not name it (`zig build` would stop compiling). The
// other two Phase 10 test files import this one for it.

const ui_dump = @import("ui_dump.zig");

const reference_picture = @import("../gpu/reference_picture.zig");

/// **A PNG of one tagged surface, and the lint over the same frame.**
///
/// A new surface has to measure right and look right, and both questions are
/// asked of the frame that is on screen right now (docs/TESTING.md → "The
/// fixtures"). The picture is cropped to the tagged widget plus `margin`
/// logical pixels, so a fixture of the `/input` sheet fails when the SHEET
/// changes and not when anything else in the window does.
///
/// `own_files` are the source files whose findings count as this surface's;
/// `allowed` is how many of them the ratchet still tolerates — 0 at every
/// caller since dvui rounds laid-out rects to whole physical pixels (the half
/// pixel a `ds.glass` panel used to hand its rows went with it, 2026-09-24).
pub fn blessTagged(
    harness: *Harness,
    body: anytype,
    key: []const u8,
    tag: []const u8,
    margin: f32,
    own_files: []const []const u8,
    allowed: usize,
) !void {
    return bless(harness, body, key, tag, .{ .margin = margin }, own_files, allowed);
}

/// **The same of a popover or a menu, alone.** It hangs over a pane, so what is beside
/// it, and outside its round corners, is that pane: a line more in the chat is no other
/// picker. `radius` is its corners', in logical pixels.
pub fn blessPopover(
    harness: *Harness,
    body: anytype,
    key: []const u8,
    tag: []const u8,
    radius: f32,
    own_files: []const []const u8,
) !void {
    return bless(harness, body, key, tag, .{ .none = radius }, own_files, 0);
}

/// What a picture shows of what is around its surface.
const Around = union(enum) {
    /// This many logical pixels.
    margin: f32,
    /// Nothing, not even at its corners, which have this radius in logical pixels.
    none: f32,
};

fn bless(
    harness: *Harness,
    body: anytype,
    key: []const u8,
    tag: []const u8,
    around: Around,
    own_files: []const []const u8,
    allowed: usize,
) !void {
    // With a real clock a fade or a caret's blink is wherever a busier
    // machine's frames left it (docs/TESTING.md → "The fixtures").
    if (!harness.fixed_clock) {
        std.debug.print("[pictures] {s}: the harness's clock is real; a picture needs `harness.fixed_clock = true`\n", .{key});
        return error.PictureOnRealClock;
    }
    // The frame it measures is the picture, whatever the test draws besides.
    const drawn = harness.drawn;
    defer harness.drawn = drawn;
    try harness.drawPicture(body);
    var result = try harness.lintUi(body, allocator);
    defer result.dump.deinit();
    defer result.findings.deinit();
    var ours: usize = 0;
    for (result.findings.items) |finding| {
        var mine = false;
        for (own_files) |name| {
            if (std.mem.endsWith(u8, finding.src_file, name)) mine = true;
        }
        if (!mine) continue;
        std.debug.print("{s}: {s}:{d}: {s}: {s}\n", .{
            key,
            finding.src_file,
            finding.src_line,
            @tagName(finding.rule),
            finding.message,
        });
        ours += 1;
    }
    if (ours != allowed) {
        std.debug.print("{s}: {d} finding(s) in this surface's own files, the ratchet allows {d}\n", .{ key, ours, allowed });
        return error.LintRatchetMoved;
    }

    const found = harness.window().tags.get(tag) orelse return error.TagNotFound;
    // Every sentence and every button's caption on the surface is whole
    // (`ui_lint.wordsCut`), whichever file drew it — a button's label is
    // dvui-ds's — so a note that outgrew its row at 13 px is a failure here,
    // not a "…" in the picture.
    var cut_words: usize = 0;
    for (result.dump.frame.widgets) |*widget| {
        if (!widget.visible or !insidePhysical(widget.physical, found.rect)) continue;
        const cut = ui_lint.wordsCut(result.dump.frame.widgets, widget);
        if (cut == 0) continue;
        std.debug.print("{s}: \"{s}\" at {s}:{d} is cut by {d:.2} px\n", .{ key, widget.text[0..@min(widget.text.len, 60)], widget.src_file, widget.src_line, cut });
        cut_words += 1;
    }
    if (cut_words != 0) return error.WordsCut;
    const full = try harness.readback(allocator);
    defer allocator.free(full);
    const pad = switch (around) {
        .margin => |margin| margin * harness.scale,
        .none => 0,
    };
    var image = try cropShot(full, harness.width, harness.height, .{
        .x = found.rect.x - pad,
        .y = found.rect.y - pad,
        .w = found.rect.w + 2 * pad,
        .h = found.rect.h + 2 * pad,
    });
    defer image.deinit(allocator);
    switch (around) {
        .margin => {},
        .none => |radius| clearCorners(image, radius * harness.scale),
    }

    try reference_picture.expect(.ui, key, image.picture());
}

/// How far inside a round corner what is behind still shows, in physical pixels: the
/// border and the fill under it both end softly there.
const soft_rim: f32 = 4;

/// Paint what is outside the round corners black, their rim with it. `radius` in physical
/// pixels.
fn clearCorners(image: ui_dump.Shot, radius: f32) void {
    const side: u32 = @min(@as(u32, @intFromFloat(@ceil(radius))), @min(image.width, image.height) / 2);
    for (0..side) |down| for (0..side) |across| {
        const x = radius - (@as(f32, @floatFromInt(across)) + 0.5);
        const y = radius - (@as(f32, @floatFromInt(down)) + 0.5);
        if (@sqrt(x * x + y * y) <= radius - soft_rim) continue;
        for ([_]usize{ down, image.height - 1 - down }) |row| for ([_]usize{ across, image.width - 1 - across }) |column| {
            image.pixels[(row * image.width + column) * 4 ..][0..4].* = .{ 0, 0, 0, 255 };
        };
    };
}

/// Whether a widget's physical rect lies within a tagged surface's (half a
/// pixel of slack): what a fixture of that surface shows whole.
fn insidePhysical(rect: ui_lint.Rect, surface: anytype) bool {
    const slack: f32 = 0.5;
    return rect.x >= surface.x - slack and rect.y >= surface.y - slack and
        rect.x + rect.w <= surface.x + surface.w + slack and rect.y + rect.h <= surface.y + surface.h + slack;
}

const CropRect = struct { x: f32, y: f32, w: f32, h: f32 };

/// Cut a rect out of a full-window readback, clamped to it. (`ui_dump.crop` is
/// private and takes a lint rect; twelve lines is cheaper than widening it.)
fn cropShot(pixels: []const u8, width: u32, height: u32, rect: CropRect) !ui_dump.Shot {
    const left: u32 = @intFromFloat(@max(0, @floor(rect.x)));
    const top: u32 = @intFromFloat(@max(0, @floor(rect.y)));
    const right: u32 = @min(width, @as(u32, @intFromFloat(@max(0, @ceil(rect.x + rect.w)))));
    const bottom: u32 = @min(height, @as(u32, @intFromFloat(@max(0, @ceil(rect.y + rect.h)))));
    if (right <= left or bottom <= top) return error.EmptyCrop;
    const out_width = right - left;
    const out_height = bottom - top;
    const out = try allocator.alloc(u8, @as(usize, out_width) * out_height * 4);
    var row: u32 = 0;
    while (row < out_height) : (row += 1) {
        const source = (@as(usize, top + row) * width + left) * 4;
        @memcpy(out[@as(usize, row) * out_width * 4 ..][0 .. out_width * 4], pixels[source..][0 .. out_width * 4]);
    }
    return .{ .pixels = out, .width = out_width, .height = out_height };
}

test "the /input sheet, at 175 %" {
    var harness = try harness_mod.openShared(allocator, 1100 * 7 / 4, 900 * 7 / 4);
    defer harness.deinit();
    harness.scale = 1.75;
    // A synthetic clock, or the same frames land at a different point of dvui's
    // own fades on a busier machine (docs/TESTING.md → "The fixtures").
    harness.fixed_clock = true;
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(24);
    fixture.preview.openInput("");
    try fixture.settle(24);
    try blessTagged(
        &harness,
        &fixture,
        "input_sheet@1.75",
        input_sheet.sheet_tag,
        8,
        &.{"input_sheet.zig"},
        0,
    );
}

// ─── Controllers and Test rumble ───────────────
//
// Written before the card existed (2026-09-24): the first run was
// `error.TagNotFound` on `input-test-rumble-2`.

const haptics = @import("../runtime/haptics.zig");

test "the /input sheet lists every controller and Test rumble shakes the one beside it, at 1.0 and 1.75, lint clean" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 1100, 900);
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        // The fake device stands in for SDL: two named pads, every call kept.
        var pads: haptics.RecordingDevice = .{ .names = &.{ "Test Pad A", "Test Pad B" } };
        fixture.session.setHaptics(pads.device());
        defer fixture.session.setHaptics(null);
        try fixture.settle(6);
        fixture.preview.openInput("");
        try fixture.settle(6);

        try expect(fixture.tagged("input-controllers") != null);
        try expect(fixture.tagged("input-test-rumble-1") != null);
        try expect(fixture.tagged("input-test-rumble-2") != null);
        try expect(fixture.tagged("input-test-rumble-3") == null);
        try expectCleanInputLayout(&harness, &fixture);

        // The second pad's button shakes the second pad, and only it.
        try fixture.clickTag("input-test-rumble-2");
        try expectEqual(@as(usize, 1), pads.slice().len);
        try expectEqual(@as(usize, 1), pads.slice()[0].index);
        try expectEqual((haptics.Rumble{ .low = input_sheet.test_strength, .high = input_sheet.test_strength, .seconds = input_sheet.test_seconds }).motors(), pads.slice()[0].motors);
        // It went through the op: a `rumble` row that names pad 2.
        {
            const rows = try fixture.session.ops().events(allocator, .{ .kind = "rumble" });
            defer Session.freeEventRecords(allocator, rows);
            try expectEqual(@as(usize, 1), rows.len);
            try expect(std.mem.indexOf(u8, rows[0].detail_json, "\"pad\":2") != null);
            try expect(std.mem.indexOf(u8, rows[0].detail_json, "\"from\":\"op\"") != null);
        }
        // …and a test rumble writes no file, so it is not a checkpoint.
        try expectEqual(@as(usize, 0), fixture.preview.direct_edits.count());
        try expectCleanInputLayout(&harness, &fixture);

        // Whose each is: both player 1's, until the project has two players.
        const controllers = &fixture.session.controllers;
        try expectEqual(@as(usize, 2), controllers.count);
        for (controllers.slice()) |row| try expectEqual(@as(u8, 1), row.player);
        try fixture.clickTag("input-local-players");
        try expectEqual(@as(u8, 2), fixture.session.input_map.local_players);
        try expectEqual(@as(u8, 2), controllers.rows[1].player);
        try expectEqual(@as(usize, 1), fixture.preview.direct_edits.count());
        try fixture.settle(6);
        try expectCleanInputLayout(&harness, &fixture);
        // A click gives it to the next: nobody, then player 1.
        try fixture.clickTag("input-player-2");
        try expectEqual(@as(u8, 0), controllers.rows[1].player);
        try fixture.clickTag("input-player-2");
        try expectEqual(@as(u8, 1), controllers.rows[1].player);
        try fixture.clickTag("input-player-2");
        try expectEqual(@as(u8, 2), controllers.rows[1].player);

        // The switch: off through `set_input_map`, into project.json, one
        // direct edit — and a Test rumble after it reaches nothing.
        try fixture.clickTag("input-haptics");
        const manifest = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
        defer allocator.free(manifest);
        try expect(std.mem.indexOf(u8, manifest, "\"haptics\": false") != null);
        try expectEqual(@as(usize, 2), fixture.preview.direct_edits.count());
        pads.clear();
        try fixture.clickTag("input-test-rumble-1");
        try expectEqual(@as(usize, 0), pads.slice().len);
        try expectCleanInputLayout(&harness, &fixture);
    }
}

test "the /input sheet says so when no controller is connected" {
    var harness = try harness_mod.openShared(allocator, 1100, 900);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    var pads: haptics.RecordingDevice = .{ .names = &.{} };
    fixture.session.setHaptics(pads.device());
    defer fixture.session.setHaptics(null);
    fixture.preview.openInput("");
    try fixture.settle(6);
    try expect(fixture.tagged("input-controllers") != null);
    try expect(fixture.tagged("input-no-controller") != null);
    try expect(fixture.tagged("input-test-rumble-1") == null);
    try expectCleanInputLayout(&harness, &fixture);
}

test "the /input sheet's Controllers card, at 175 %" {
    var harness = try harness_mod.openShared(allocator, 1100 * 7 / 4, 900 * 7 / 4);
    defer harness.deinit();
    harness.scale = 1.75;
    harness.fixed_clock = true;
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    var pads: haptics.RecordingDevice = .{ .names = &.{ "Xbox Series X Controller", "DualSense Wireless Controller" } };
    fixture.session.setHaptics(pads.device());
    defer fixture.session.setHaptics(null);
    try fixture.session.ops().setInputMap(.{ .action = "", .local_players = 2 });
    try fixture.settle(24);
    fixture.preview.openInput("");
    try fixture.settle(24);
    // One pad tested, so the card shows what that looks like too.
    try fixture.clickTag("input-test-rumble-1");
    try fixture.settle(24);
    try blessTagged(&harness, &fixture, "input_controllers@1.75", input_sheet.controllers_tag, 8, &.{"input_sheet.zig"}, 0);
}

test "the Settings Input tab carries the same Controllers card, lint clean in a compact editor at 175 %" {
    var harness = try harness_mod.openShared(allocator, 1280, 720);
    defer harness.deinit();
    harness.scale = 1.75;
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    var pads: haptics.RecordingDevice = .{};
    fixture.session.setHaptics(pads.device());
    defer fixture.session.setHaptics(null);
    try fixture.settle(6);
    fixture.preview.openSettings();
    try fixture.settle(6);
    try fixture.clickTag("settings.input-tab");
    try expect(fixture.tagged("input-controllers") != null);
    try expectCleanInputLayout(&harness, &fixture);
    try fixture.scrollTo("input-test-rumble-1");
    try fixture.clickTag("input-test-rumble-1");
    try expectEqual(@as(usize, 1), pads.slice().len);
    try expectEqual(@as(usize, 0), pads.slice()[0].index);
    try expectCleanInputLayout(&harness, &fixture);
}
