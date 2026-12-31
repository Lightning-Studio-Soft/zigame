//! **Keyboard-only navigation, walked** (Phase 16, "Accessibility and
//! privacy").
//!
//! The scenario a person without a pointer lives in, through the pane harness
//! and nothing else: Tab, Shift+Tab, the arrows, Enter, Esc, `F6` and the
//! editor's own keys, never a click. Each panel is walked until the keyboard
//! comes back to where it started, and what it reached is held against what
//! the UI dump says is interactive in that panel (`ui_lint.isClickable`: every
//! dvui button and text field, every widget tagged as a button, chip, toggle,
//! checkbox, tab …). Every widget the dump names has to be reached; the only
//! ones that may not are in `exceptions`, each with its reason.
//!
//! On every stop the walk also asks whether a person can SEE where the keyboard
//! is: the frame with the stop focused and the same frame with nothing focused
//! are read back and compared along the stop's edge, and at least three
//! quarters of its perimeter has to change by 3:1 or more (WCAG 2.4.13's
//! focus-appearance contrast). That is the editor's ring
//! (`keyboard_focus.drawRing`), because the design system's checkbox, radio,
//! switch and tabs show focus as a 10 % tint and its composer as a 60 %-alpha
//! border.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const keyboard_focus = @import("keyboard_focus.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// The platform's primary modifier: Cmd on macOS, Ctrl elsewhere (Ctrl+K, the command line).
const ctrl: dvui.enums.Mod = @import("shortcuts.zig").primary_mod;
const shift: dvui.enums.Mod = .lshift;
const ctrl_shift: dvui.enums.Mod = @fromBackingInt(@intCast(@backingInt(ctrl) | @backingInt(dvui.enums.Mod.lshift)));

/// More stops than any panel has; a walk that has not come back by then is
/// stuck (or the panel leaks the keyboard somewhere).
const max_steps: usize = 400;

/// What the dump calls interactive and Tab does not stop on — each with the
/// reason, matched by the widget's dvui name or tag in its file.
const Exception = struct { file: []const u8, name: []const u8, why: []const u8 };
const exceptions = [_]Exception{
    .{
        .file = "assets_sheet.zig",
        .name = "assets-row-button",
        .why = "a row of a LIST: Tab stops on the list's filter field, and Up / Down / Home / End walk the rows from there and Enter takes one (the listbox pattern, `AssetsSheet.handleKeys`) — the sheet test walks every row with the arrows",
    },
    .{
        .file = "assets_sheet.zig",
        .name = "assets-cursor-row",
        .why = "the same row, tagged as the one the arrows are on",
    },
};

fn excused(widget: *const ui_lint.Widget) ?[]const u8 {
    for (exceptions) |exception| {
        if (!std.mem.eql(u8, widget.src_file, exception.file)) continue;
        if (!std.mem.eql(u8, widget.name, exception.name) and !std.mem.eql(u8, widget.tag, exception.name)) continue;
        return exception.why;
    }
    return null;
}

/// Where the keyboard is.
const Focus = struct { panel: u64, widget: ?u64 };

/// The shell over a sandbox project, driven only by keys.
const Walker = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    run: ui_dump.Run,

    fn init() !*Walker {
        return initPane(.shell);
    }

    fn initPane(pane: ui_dump.Pane) !*Walker {
        const self = try allocator.create(Walker);
        errdefer allocator.destroy(self);
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(std.testing.io, &buffer);
        self.root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(self.root);
        var project = try project_mod.Project.createWithOptions(allocator, self.root, "sandbox3d", "Keys", .{ .git = true });
        project.deinit();
        self.session = try Session.open(allocator, blocking_io.io(), self.root);
        errdefer self.session.deinit();
        try self.session.loadDefaultScene();
        self.run = try ui_dump.Run.open(allocator, self.session, pane, 1.0, .rest);
        // The shell's own two hand-overs: the `.window` chords at the top of
        // the frame (F6, Ctrl+K), and the sheets a `/` command asks for.
        self.run.scene.claim_window_keys = true;
        self.run.scene.hand_over = true;
        return self;
    }

    fn deinit(self: *Walker) void {
        self.run.deinit();
        self.session.deinit();
        self.tmp.cleanup();
        allocator.free(self.root);
        allocator.destroy(self);
    }

    fn window(self: *Walker) *dvui.Window {
        return self.run.harness.window();
    }

    fn focus(self: *Walker) Focus {
        const win = self.window();
        const panel = win.subwindows.focused();
        return .{
            .panel = win.subwindows.focused_id.asU64(),
            .widget = if (panel) |live| if (live.focused_widget_id) |id| id.asU64() else null else null,
        };
    }

    fn base(self: *Walker) u64 {
        return self.window().data().id.asU64();
    }

    /// One frame that presses `code` (with `mod`), then two to settle.
    fn press(self: *Walker, code: dvui.enums.Key, mod: dvui.enums.Mod) !void {
        try self.tap(code, mod);
        try self.run.settle(2);
    }

    /// The one frame that presses `code`.
    fn tap(self: *Walker, code: dvui.enums.Key, mod: dvui.enums.Mod) !void {
        try self.run.harness.open();
        try self.run.harness.pressKeyMod(code, mod);
        self.run.drawBody();
        try self.run.harness.close();
    }

    /// Two frames to settle, drawn: `RingReport` looks at the second.
    fn settleDrawn(self: *Walker) !void {
        const harness = &self.run.harness;
        const drawn = harness.drawn;
        defer harness.drawn = drawn;
        harness.drawn = true;
        try self.run.settle(2);
    }

    fn typeText(self: *Walker, text: []const u8) !void {
        try self.run.harness.open();
        try self.run.harness.typeText(text);
        self.run.drawBody();
        try self.run.harness.close();
        try self.run.settle(2);
    }

    /// Type a `/` command the way a person without a pointer does: `Ctrl+K`
    /// puts the keyboard in the composer with `/` typed, then the name, then
    /// Enter runs the exact match.
    fn command(self: *Walker, name: []const u8) !void {
        try self.press(.k, ctrl);
        try self.typeText(name);
        try self.press(.enter, .none);
        try self.run.settle(ui_dump.Run.settle_frames);
    }

    /// **Walk the panel the keyboard is in** with Tab (or Shift+Tab) until it
    /// comes back to the first stop it reached. Answers every widget it
    /// focused, in order. Fails if the keyboard leaves the panel.
    fn walk(self: *Walker, backwards: bool, rings: ?*RingReport) ![]u64 {
        var reached: std.ArrayList(u64) = .empty;
        errdefer reached.deinit(allocator);
        const panel = self.focus().panel;
        var first: ?u64 = null;
        var steps: usize = 0;
        while (steps < max_steps) : (steps += 1) {
            try self.tap(.tab, if (backwards) shift else .none);
            if (rings == null) try self.run.settle(2) else try self.settleDrawn();
            const now = self.focus();
            if (now.panel != panel) return error.TabLeftThePanel;
            // dvui's Tab wraps through "nothing focused"; that is a step, not
            // a stop.
            const id = now.widget orelse continue;
            if (first) |start| {
                if (id == start) break;
            } else first = id;
            try reached.append(allocator, id);
            if (rings) |report| try report.check(self, id);
        } else return error.WalkNeverCameBack;
        return reached.toOwnedSlice(allocator);
    }

    /// **Everything the dump says is interactive in `panel`**, with each one
    /// reached — or excused — and the ones that were not, printed. Answers how
    /// many were checked.
    fn expectReached(self: *Walker, panel: u64, reached: []const u64, label: []const u8) !usize {
        var dump = try self.run.capture(allocator);
        defer dump.deinit();
        // A widget counts as reached when the keyboard stopped on it OR on
        // something inside it: a tagged cell round a text field (the theme
        // sheet's `theme.field.button_height` names a FIELD, and its field is
        // the stop) is reached by reaching its field.
        const holds_stop = try allocator.alloc(bool, dump.frame.widgets.len);
        defer allocator.free(holds_stop);
        @memset(holds_stop, false);
        for (dump.frame.widgets, 0..) |*widget, index| {
            if (std.mem.indexOfScalar(u64, reached, widget.id) == null) continue;
            var cursor: ?usize = index;
            while (cursor) |at| : (cursor = dump.frame.widgets[at].parent) holds_stop[at] = true;
        }
        var checked: usize = 0;
        var missing: usize = 0;
        for (dump.frame.widgets, 0..) |*widget, index| {
            if (widget.subwindow != panel or !ui_lint.isClickable(widget)) continue;
            checked += 1;
            if (holds_stop[index]) continue;
            if (excused(widget) != null) continue;
            missing += 1;
            std.debug.print("  {s}: the keyboard never reached {s} ({s}:{d} \"{s}\")\n", .{
                label, widget.label(), widget.src_file, widget.src_line, widget.text,
            });
        }
        if (missing > 0) return error.WidgetNotReached;
        return checked;
    }
};

/// **Is the focus visible?** For one stop: the frame with it focused and the
/// same frame with nothing focused, compared along its edge.
const RingReport = struct {
    checked: usize = 0,
    faint: usize = 0,
    /// The last frame with nothing focused, and where every stop was in it (`places`).
    unfocused: ?struct { pixels: []u8, places: u64 } = null,

    /// The share of the stop's perimeter that has to change by 3:1.
    const minimum_share: f32 = 0.75;
    /// How far from the edge, in logical pixels, a changed pixel counts.
    const reach: f32 = 3;

    fn deinit(self: *RingReport) void {
        if (self.unfocused) |picture| allocator.free(picture.pixels);
    }

    fn check(self: *RingReport, walker: *Walker, id: u64) !void {
        const harness = &walker.run.harness;
        const win = walker.window();
        const panel = win.subwindows.focused() orelse return;
        const rect = keyboard_focus.ringRect(win.tab_index.items, panel.id, @fromBackingInt(@intCast(id))) orelse return error.StopHasNoRect;
        const focused = try readback(harness);
        defer allocator.free(focused);
        const unfocused = try self.withNothingFocused(walker);

        const scale = harness.naturalScale();
        const changed = ringChange(focused, unfocused, harness.width, harness.height, rect, reach * scale);
        const perimeter = 2 * (rect.w + rect.h);
        self.checked += 1;
        if (changed >= minimum_share * perimeter) return;
        self.faint += 1;
        std.debug.print("  the focus on widget {x} ({d:.0}x{d:.0} at {d:.0},{d:.0}) changes {d:.0} edge pixels of a {d:.0}-pixel perimeter by 3:1\n", .{
            id, rect.w, rect.h, rect.x, rect.y, changed, perimeter,
        });
    }

    /// The same frame with nothing focused: the one there is, while every stop is where it was in it.
    fn withNothingFocused(self: *RingReport, walker: *Walker) ![]const u8 {
        const now = places(walker.window().tab_index.items);
        if (self.unfocused) |picture| {
            if (picture.places == now) return picture.pixels;
            allocator.free(picture.pixels);
            self.unfocused = null;
        }
        // Take the keyboard away between frames, draw two (a text field reads
        // its focus a frame late), and put it back.
        const panel = walker.window().subwindows.focused() orelse return error.NothingFocused;
        const was = panel.focused_widget_id;
        panel.focused_widget_id = null;
        try walker.settleDrawn();
        self.unfocused = .{ .pixels = try readback(&walker.run.harness), .places = now };
        if (walker.window().subwindows.focused()) |again| again.focused_widget_id = was;
        try walker.run.settle(2);
        return self.unfocused.?.pixels;
    }

    fn places(stops: []const dvui.TabIndex) u64 {
        var hash: std.hash.Wyhash = .init(0);
        for (stops) |stop| {
            std.hash.autoHash(&hash, .{ stop.windowId, stop.widgetId });
            const rect = stop.rect orelse continue;
            hash.update(std.mem.asBytes(&rect));
        }
        return hash.final();
    }
};

fn readback(harness: anytype) ![]u8 {
    return harness.readback(allocator);
}

/// Pixels within `reach` of `rect`'s edge (inside or out) whose colour differs
/// between the two frames by 3:1 or more.
fn ringChange(focused: []const u8, unfocused: []const u8, width: u32, height: u32, rect: dvui.Rect.Physical, reach: f32) f32 {
    const left: i64 = @intFromFloat(@floor(rect.x - reach));
    const top: i64 = @intFromFloat(@floor(rect.y - reach));
    const right: i64 = @intFromFloat(@ceil(rect.x + rect.w + reach));
    const bottom: i64 = @intFromFloat(@ceil(rect.y + rect.h + reach));
    var changed: f32 = 0;
    var y = @max(top, 0);
    while (y < @min(bottom, @as(i64, height))) : (y += 1) {
        var x = @max(left, 0);
        while (x < @min(right, @as(i64, width))) : (x += 1) {
            const px: f32 = @floatFromInt(x);
            const py: f32 = @floatFromInt(y);
            const inside_inner = px >= rect.x + reach and px < rect.x + rect.w - reach and
                py >= rect.y + reach and py < rect.y + rect.h - reach;
            if (inside_inner) continue;
            const offset: usize = (@as(usize, @intCast(y)) * width + @as(usize, @intCast(x))) * 4;
            const a: dvui.Color = .{ .r = focused[offset], .g = focused[offset + 1], .b = focused[offset + 2], .a = 255 };
            const b: dvui.Color = .{ .r = unfocused[offset], .g = unfocused[offset + 1], .b = unfocused[offset + 2], .a = 255 };
            if (ds.contrastRatio(a, b) >= 3.0) changed += 1;
        }
    }
    return changed;
}

// ─── The shell ──────────────────────────────────────────────────────────────

test "Tab walks every interactive widget of the shell — chat, tool bar, picture, status strip — each with a visible ring" {
    const walker = try Walker.init();
    defer walker.deinit();
    try expectEqual(walker.base(), walker.focus().panel);
    var rings: RingReport = .{};
    defer rings.deinit();
    const reached = try walker.walk(false, &rings);
    defer allocator.free(reached);
    const checked = try walker.expectReached(walker.base(), reached, "shell");
    // The sandbox shell has 39 interactive widgets in the dump; the walk
    // reaches them and the picture's own stop.
    try expect(checked >= 39);
    try expect(reached.len > checked);
    try expectEqual(@as(usize, 0), rings.faint);
    try expectEqual(reached.len, rings.checked);
}

test "Shift+Tab walks the same stops backwards" {
    const walker = try Walker.init();
    defer walker.deinit();
    const forward = try walker.walk(false, null);
    defer allocator.free(forward);
    const backward = try walker.walk(true, null);
    defer allocator.free(backward);
    try expectEqual(forward.len, backward.len);
    for (forward) |id| try expect(std.mem.indexOfScalar(u64, backward, id) != null);
}

test "on the tool bar the arrows move to the neighbouring chip, and Enter presses it" {
    const walker = try Walker.init();
    defer walker.deinit();
    const play = walker.window().tags.get("preview-tool-play") orelse return error.TagNotFound;
    const pause = walker.window().tags.get("preview-tool-pause") orelse return error.TagNotFound;
    // Tab until the keyboard is on Play.
    var steps: usize = 0;
    while (walker.focus().widget != play.id.asU64()) : (steps += 1) {
        if (steps > max_steps) return error.PlayNeverReached;
        try walker.press(.tab, .none);
    }
    try walker.press(.right, .none);
    try expectEqual(@as(?u64, pause.id.asU64()), walker.focus().widget);
    try walker.press(.left, .none);
    try expectEqual(@as(?u64, play.id.asU64()), walker.focus().widget);
    try expectEqual(.stopped, walker.session.play_state);
    try walker.press(.enter, .none);
    try expectEqual(.playing, walker.session.play_state);
    try walker.press(.p, ctrl_shift);
    try expectEqual(.stopped, walker.session.play_state);
}

test "with the keyboard on the picture the shortcut table is live: E rotates, F1 opens the sheet and Esc closes it" {
    const walker = try Walker.init();
    defer walker.deinit();
    var steps: usize = 0;
    while (!walker.run.scene.preview.picture_focused) : (steps += 1) {
        if (steps > max_steps) return error.PictureNeverReached;
        try walker.press(.tab, .none);
    }
    try walker.press(.e, .none);
    try expectEqual(.rotate, walker.run.scene.preview.gizmo.mode);
    try walker.press(.w, .none);
    try expectEqual(.translate, walker.run.scene.preview.gizmo.mode);

    // F1: the sheet a key opened takes the keyboard, Tab walks it, Esc
    // closes it and the keyboard is back where it was.
    try walker.press(.f1, .none);
    try walker.run.settle(4);
    try expect(walker.run.scene.preview.show_shortcuts);
    const sheet = walker.focus().panel;
    try expect(sheet != walker.base());
    const reached = try walker.walk(false, null);
    defer allocator.free(reached);
    _ = try walker.expectReached(sheet, reached, "F1 sheet");
    try walker.press(.escape, .none);
    try walker.run.settle(2);
    try expect(!walker.run.scene.preview.show_shortcuts);
    try expectEqual(walker.base(), walker.focus().panel);
    try expect(walker.run.scene.preview.picture_focused);
}

test "I opens the drawer with the keyboard in it, Tab reaches every control, the arrows walk the tree, F6 moves between panels" {
    const walker = try Walker.init();
    defer walker.deinit();
    var steps: usize = 0;
    while (!walker.run.scene.preview.picture_focused) : (steps += 1) {
        if (steps > max_steps) return error.PictureNeverReached;
        try walker.press(.tab, .none);
    }
    try walker.press(.i, .none);
    try walker.run.settle(ui_dump.Run.settle_frames);
    try expect(walker.run.scene.preview.drawer.state.open);
    const drawer = walker.focus().panel;
    try expect(drawer != walker.base());
    var rings: RingReport = .{};
    defer rings.deinit();
    const reached = try walker.walk(false, &rings);
    defer allocator.free(reached);
    const checked = try walker.expectReached(drawer, reached, "drawer");
    try expect(checked >= 10);
    try expectEqual(@as(usize, 0), rings.faint);

    // F6 leaves for the base window and comes back to where it was.
    const was = walker.focus().widget;
    try walker.press(.f6, .none);
    try expectEqual(walker.base(), walker.focus().panel);
    try walker.press(.f6, .none);
    try expectEqual(drawer, walker.focus().panel);
    try expectEqual(was, walker.focus().widget);
    try walker.press(.f6, shift);
    try expectEqual(walker.base(), walker.focus().panel);
    try walker.press(.f6, .none);

    // The tree's own keys, with the keyboard in the drawer (a stop on a row's
    // button, which does not claim the arrows).
    const selection = &walker.run.scene.preview.drawer.state.selection;
    const before = selection.primary();
    try walker.press(.down, .none);
    try expect(!std.meta.eql(before, selection.primary()));

    // Esc closes it, and the keyboard is back in the base window.
    try walker.press(.escape, .none);
    try walker.run.settle(ui_dump.Run.settle_frames);
    try expect(!walker.run.scene.preview.drawer.state.open);
    try expectEqual(walker.base(), walker.focus().panel);
}

/// The sheets a `/` command opens, over the picture and over the chat.
const commands = [_][]const u8{ "settings", "input", "assets", "theme", "camera", "prefabs", "screens", "scenes", "publish", "history" };

test "every sheet a / command opens takes the keyboard, is walked end to end by Tab, and closes on Esc" {
    const walker = try Walker.init();
    defer walker.deinit();
    var sheets: usize = 0;
    for (commands) |name| {
        try walker.command(name);
        // The sheet a key opened has the keyboard; one that does not take it
        // on open is still one F6 away.
        if (walker.focus().panel == walker.base()) try walker.press(.f6, .none);
        const sheet = walker.focus().panel;
        if (sheet == walker.base()) {
            std.debug.print("  /{s}: no panel to move the keyboard into\n", .{name});
            return error.SheetNeverOpened;
        }
        var rings: RingReport = .{};
        defer rings.deinit();
        const reached = walker.walk(false, &rings) catch |err| {
            std.debug.print("  /{s}: {s}\n", .{ name, @errorName(err) });
            return err;
        };
        defer allocator.free(reached);
        var label_buffer: [32]u8 = undefined;
        _ = try walker.expectReached(sheet, reached, std.fmt.bufPrint(&label_buffer, "/{s}", .{name}) catch name);
        if (rings.faint != 0) {
            std.debug.print("  /{s}: {d} stop(s) with no visible ring\n", .{ name, rings.faint });
            return error.FocusNotVisible;
        }
        // The one list Tab steps over (`exceptions`): the arrows walk it, from
        // the first row to the last, and back.
        if (std.mem.eql(u8, name, "assets")) {
            const assets = &walker.run.scene.preview.assets;
            const rows = assets.visible().len;
            try expect(rows > 1);
            for (0..rows + 2) |_| try walker.press(.down, .none);
            try expectEqual(rows - 1, assets.cursor);
            try walker.press(.home, .none);
            try expectEqual(@as(usize, 0), assets.cursor);
        }
        try walker.press(.escape, .none);
        try walker.run.settle(ui_dump.Run.settle_frames);
        if (walker.focus().panel != walker.base()) {
            std.debug.print("  /{s}: Esc left the keyboard in the sheet\n", .{name});
            return error.EscapeDidNotClose;
        }
        sheets += 1;
    }
    try expectEqual(commands.len, sheets);
}

test "the welcome sheet, before any project is open, is walked end to end by Tab with a visible ring" {
    const walker = try Walker.initPane(.welcome);
    defer walker.deinit();
    var rings: RingReport = .{};
    defer rings.deinit();
    const reached = try walker.walk(false, &rings);
    defer allocator.free(reached);
    const checked = try walker.expectReached(walker.base(), reached, "welcome");
    try expect(checked >= 5);
    try expectEqual(@as(usize, 0), rings.faint);
}

test "a pointer resting on the picture no longer freezes the keyboard" {
    // `consumeKeyEvents` marked Tab handled whenever the pointer was over the
    // picture, and the pointer-over-picture rule cleared the focus of any
    // text field the keyboard walked into.
    const walker = try Walker.init();
    defer walker.deinit();
    const picture = walker.run.scene.preview.content_rect orelse return error.NoPicture;
    try walker.run.harness.open();
    try walker.run.harness.moveTo(picture.x + picture.w / 2, picture.y + picture.h / 2);
    walker.run.scene.draw();
    try walker.run.harness.close();
    try walker.run.settle(2);
    const before = walker.focus().widget;
    try walker.press(.tab, .none);
    try walker.press(.tab, .none);
    try expect(!std.meta.eql(before, walker.focus().widget));
    // Walk on into a text field (the approval card's): it keeps the keyboard.
    var steps: usize = 0;
    while (!walker.run.scene.ctx.text_input_active) : (steps += 1) {
        if (steps > max_steps) return error.NoTextFieldReached;
        try walker.press(.tab, .none);
        walker.run.scene.ctx.text_input_active = walker.window().textInputRequested() != null;
    }
    const field = walker.focus().widget;
    try walker.run.settle(4);
    try expectEqual(field, walker.focus().widget);
}

test "the ring draws whole for a stop inside its viewport, cut at the edge for one half out, and not at all for one scrolled out" {
    const window: dvui.Rect.Physical = .{ .x = 0, .y = 0, .w = 1000, .h = 800 };
    const viewport: dvui.Rect.Physical = .{ .x = 20, .y = 200, .w = 500, .h = 400 };
    // Inside: the whole window, so a stop that touches its container keeps
    // the half of the stroke that lies outside its own rect.
    const inside = keyboard_focus.ringClip(.{ .x = 20, .y = 250, .w = 77, .h = 28 }, viewport, window).?;
    try std.testing.expectEqual(window, inside);
    // Half scrolled out over the top: the viewport, so nothing spills above it.
    const half = keyboard_focus.ringClip(.{ .x = 40, .y = 190, .w = 77, .h = 28 }, viewport, window).?;
    try std.testing.expectEqual(viewport, half);
    // Entirely above the viewport (the live gate's ring over the header): none.
    try std.testing.expectEqual(@as(?dvui.Rect.Physical, null), keyboard_focus.ringClip(.{ .x = 40, .y = 120, .w = 77, .h = 28 }, viewport, window));
    // No registered clip (an older stop): the window, as before.
    try std.testing.expectEqual(window, keyboard_focus.ringClip(.{ .x = 40, .y = 120, .w = 77, .h = 28 }, null, window).?);
}

test "the New project page opens with the keyboard in Name: typing names the game" {
    // The first-hour walk (2026-12-05): the sheet opened with the keyboard
    // nowhere — the first Tab went to the title bar, four more to Name.
    const walker = try Walker.initPane(.welcome);
    defer walker.deinit();
    try walker.typeText("Fox");
    try std.testing.expectEqualStrings("Fox", walker.run.welcome.?.sheet.nameText());
}

test "a newcomer without a pointer reaches every template card with Tab, sees the ring, and picks it with Enter or Space" {
    // The first-hour walk (2026-12-05): the template cards were boxes only a
    // pointer could pick — Tab went Name, Location, Create — so a person
    // without a pointer made every game from the first template.
    const templates = @import("../project/templates.zig");
    const welcome_mod = @import("welcome.zig");
    const walker = try Walker.initPane(.welcome);
    defer walker.deinit();
    walker.run.harness.drawn = true;
    const sheet = &walker.run.welcome.?.sheet;
    comptime std.debug.assert(templates.all.len >= 3);
    for ([_]usize{ 2, 1 }, [_]dvui.enums.Key{ .enter, .space }) |wanted, key| {
        const card = walker.window().tags.get(welcome_mod.template_tags[wanted]) orelse return error.TagNotFound;
        var steps: usize = 0;
        while (walker.focus().widget != card.id.asU64()) : (steps += 1) {
            if (steps > max_steps) return error.TemplateCardNeverReached;
            try walker.press(.tab, .none);
        }
        var rings: RingReport = .{};
        defer rings.deinit();
        try rings.check(walker, card.id.asU64());
        try expectEqual(@as(usize, 0), rings.faint);
        try walker.press(key, .none);
        try expectEqual(wanted, sheet.template);
    }
}
