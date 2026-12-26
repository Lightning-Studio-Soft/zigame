//! **The tour through the real panes.** Every step of the basics and of every
//! chapter, and "Show me" of every feature of the list, drawn over the real
//! window at 1.0 and 1.75 in a 1280 x 720 window and in the smallest one: its
//! control is on screen, the bubble is in the window and off the control, and no
//! word of it is cut. The rows are `tour_steps.zig`'s, so a new step is measured
//! as soon as it is written. The same again while a card of the chat waits for an
//! answer: then no bubble is over the conversation.
//!
//! Then the walk itself: by the keyboard alone, by the mouse alone, and that it
//! sends, writes and starts nothing. What it leaves as it was is
//! `tour_sheets_tests.zig`'s, and somebody without an agent
//! `tour_first_launch_tests.zig`'s.
//!
//! `ZIGAME_TOUR_SHOTS=<folder>` writes each step as a picture, and so do the
//! tests of the sheet, the help menu, the tips and the empty chat.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const features = @import("../project/features.zig");
const feature_door = @import("feature_door.zig");
const tour = @import("tour.zig");
const tour_place = @import("tour_place.zig");
const tour_steps = @import("tour_steps.zig");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const settings = @import("settings.zig");
const settings_rows = @import("settings_rows.zig");
const chat_pane = @import("chat_pane.zig");
const chat_history_actions = @import("chat_history_actions.zig");
const chat_waiting = @import("chat_waiting.zig");
const help_menu = @import("help_menu.zig");
const input_sheet = @import("input_sheet.zig");
const publish_sheet = @import("publish_sheet.zig");
const preview_pane = @import("preview_pane.zig");
const harness_mod = @import("pane_test_harness.zig");
const ops = @import("../ops/ops.zig");
const update = @import("../package/update.zig");
const blocking_io = @import("../util/blocking_io.zig");
const folder_walk = @import("../util/folder_walk.zig");

const Rect = tour.Rect;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Where a run asked for pictures writes them (docs/TESTING.md → "The UI dump and lint").
fn pictureFolder() ?[]const u8 {
    return std.mem.span(std.c.getenv("ZIGAME_TOUR_SHOTS") orelse return null);
}

/// Whether this run's frames are for somebody to look at.
pub fn wantsPictures() bool {
    return pictureFolder() != null;
}

/// What `harness` shows, as `<name>@<scale>-<width>x<height>.png` in that folder.
pub fn savePicture(harness: *harness_mod.Harness, name: []const u8) !void {
    const folder = pictureFolder() orelse return;
    const pixels = try harness.readback(allocator);
    defer allocator.free(pixels);
    const path = try std.fmt.allocPrint(allocator, "{s}/{s}@{d}-{d}x{d}.png", .{ folder, name, harness.scale, harness.width, harness.height });
    defer allocator.free(path);
    try ui_dump.writeShot(allocator, .{ .pixels = pixels, .width = harness.width, .height = harness.height }, path);
}

/// The whole window over a fresh project with a history of its own (git ON: the
/// row of undo and history is only drawn over one), driven as the editor's own
/// loop drives it: a layout pass with the input, then the visible pass.
pub const Editor = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    /// Where this person's Tripo key would be, and their certificates: they have
    /// connected nothing yet.
    key_file: []u8,
    signing_file: []u8,
    /// And what they always allow: nothing yet.
    allowed_file: []u8,
    session: *ops.Session,
    network: Network,
    harness: harness_mod.Harness,
    scene: *ui_dump.Scene,
    store: settings.Store,
    /// One pass a frame instead of the loop's two: enough to measure with, in
    /// half the time.
    one_pass: bool = false,

    /// A window `width` x `height` in logical pixels, drawn at `scale`.
    pub fn create(template: []const u8, width: f32, height: f32, scale: f32) !*Editor {
        const self = try allocator.create(Editor);
        errdefer allocator.destroy(self);
        // The window first: without one the test is skipped, with nothing begun.
        self.harness = try harness_mod.openShared(allocator, @intFromFloat(@round(width * scale)), @intFromFloat(@round(height * scale)));
        errdefer self.harness.deinit();
        self.tmp = std.testing.tmpDir(.{});
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(std.testing.io, &buffer);
        self.root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        var project = try ops.Project.createWithOptions(allocator, self.root, template, "Sky Jumper", .{ .git = true });
        project.deinit();
        self.session = try ops.Session.open(allocator, blocking_io.io(), self.root);
        errdefer self.session.deinit();
        const pictures = wantsPictures();
        // The page shows where the key is kept: in a picture, no folder of the
        // computer it was taken on.
        self.key_file = if (pictures) try allocator.dupe(u8, "/home/you/.config/zigame/tripo.json") else try std.fs.path.join(allocator, &.{ buffer[0..length], "tripo-key" });
        self.session.tripo_host.key_file = self.key_file;
        self.signing_file = try std.fs.path.join(allocator, &.{ buffer[0..length], "signing.json" });
        self.session.signing_config = self.signing_file;
        self.allowed_file = try std.fs.path.join(allocator, &.{ buffer[0..length], "permissions.json" });
        self.session.permissions_file = self.allowed_file;
        self.network = .{};
        self.session.asset_host.fetcher = self.network.fetcher();
        self.session.blender_host.fetcher = self.network.fetcher();
        self.session.engine_update_host.fetcher = self.network.fetcher();
        self.session.engine_versions_host.fetcher = self.network.fetcher();
        self.session.publish_host.runtime_fetcher = self.network.fetcher();
        self.session.publish_host.broth = self.network.fetcher();
        // And no itch.io.
        self.session.publish_host.env = .{};
        try self.session.loadDefaultScene();
        self.harness.scale = scale;
        self.harness.fixed_clock = true;
        // Only measured, unless somebody will look at it. A test that reads a
        // pixel sets it itself.
        self.harness.drawn = pictures;
        self.scene = try ui_dump.Scene.create(allocator, &self.harness, self.session);
        self.scene.title_bar = true;
        // The game in its picture, and the pictures of the art styles, only
        // for somebody who will look at them.
        self.scene.live_preview = pictures;
        if (pictures) self.session.setRenderer(self.scene.preview.scene.sessionRenderer());
        self.scene.claim_window_keys = true;
        self.scene.hand_over = true;
        self.store = .{ .allocator = allocator, .path = null, .current = .{}, .saved = .{} };
        self.scene.preview.settings_store = &self.store;
        self.one_pass = false;
        self.answerCards();
        return self;
    }

    pub fn destroy(self: *Editor) void {
        self.session.setRenderer(null);
        self.scene.destroy();
        self.harness.deinit();
        self.session.deinit();
        allocator.free(self.root);
        allocator.free(self.key_file);
        allocator.free(self.signing_file);
        allocator.free(self.allowed_file);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    /// The scripted chat opens with a reply still arriving, which is a turn
    /// that runs: this ends it.
    pub fn endTurn(self: *Editor) void {
        const chat = &self.scene.chat;
        if (chat.mode.demo.streaming) |index| if (chat.convo.assistantAt(index)) |reply| reply.revealAll();
        chat.mode.demo.streaming = null;
    }

    /// And one that runs again.
    pub fn startTurn(self: *Editor) void {
        self.scene.chat.mode.demo.streaming = self.scene.chat.convo.count() - 1;
    }

    /// Everything the chat asks is answered: it opens so, and a test that wants a
    /// card up says which (`ask`).
    pub fn answerCards(self: *Editor) void {
        for (self.scene.chat.convo.entries.items) |*entry| switch (entry.*) {
            .approval => |*card| card.choice = .deny,
            .question => |*card| card.submitted = true,
            .plan => |*card| card.choice = .reject,
            .play_changes => |*card| card.answered = true,
            .history_confirm => |*card| card.answered = true,
            .console => |*card| card.handled_exit = true,
            else => {},
        };
    }

    pub const Card = enum { approval, question };

    /// The agent asks, at the end of the conversation.
    pub fn ask(self: *Editor, card: Card) !void {
        const convo = &self.scene.chat.convo;
        switch (card) {
            .approval => try convo.append(.{ .approval = .{ .title = "Allow Bash?", .detail = "npm install", .summary = "npm install" } }),
            .question => try convo.append(.{ .question = .{ .questions = &.{.{
                .header = "Look",
                .question = "What should the ball be made of?",
                .options = &.{ .{ .label = "Rubber" }, .{ .label = "Steel" } },
            }} } }),
        }
        std.debug.assert(chat_waiting.unanswered(&self.scene.chat));
    }

    /// What is typed in the chat box.
    pub fn typedIn(self: *Editor) []const u8 {
        return std.mem.sliceTo(&self.scene.chat.composer_buffer, 0);
    }

    /// Whether the tour's bubble says `words`.
    pub fn bubbleSays(self: *Editor, words: []const u8) !bool {
        var dump = try self.measured(.tour);
        defer dump.deinit();
        for (dump.frame.widgets) |*widget| {
            if (widget.visible and std.ascii.findIgnoreCase(widget.text, words) != null) return true;
        }
        return false;
    }

    /// "Show me" on `feature`, by its key, once it stands still.
    pub fn showFeature(self: *Editor, feature: []const u8) !void {
        self.walk().show(.{ .feature = tour_steps.find(feature) orelse return error.NoSuchFeature });
        try self.settleStep();
    }

    pub fn walk(self: *Editor) *tour.Tour {
        return &self.scene.tour;
    }

    /// One frame. What `input` puts in the window's queue lands in the layout
    /// pass, as a person's does.
    pub fn frameWith(self: *Editor, input: anytype) !void {
        if (self.one_pass) {
            self.scene.pass = .only;
            try self.harness.open();
            try input.send(&self.harness);
            self.scene.draw();
            return self.harness.close();
        }
        self.scene.pass = .settle;
        try self.harness.openSettle();
        try input.send(&self.harness);
        self.scene.draw();
        // What the editor's loop hands the next frame (`game.zig`).
        const typing = self.harness.window().textInputRequested() != null;
        try self.harness.closeSettle();
        self.scene.pass = .visible;
        try self.harness.open();
        self.scene.draw();
        try self.harness.close();
        self.scene.ctx.text_input_active = typing;
    }

    pub fn frames(self: *Editor, count: usize) !void {
        for (0..count) |_| try self.frameWith(NoInput{});
    }

    /// Every widget of `pane` in one more frame, with its place and its words. The
    /// game stands still in that one: a window of its own (its screen, its words)
    /// would take the capture.
    pub fn measured(self: *Editor, pane: ui_dump.Pane) !ui_dump.Dump {
        const live = self.scene.live_preview;
        self.scene.live_preview = false;
        defer self.scene.live_preview = live;
        self.scene.pass = .only;
        return ui_dump.captureUi(allocator, &self.harness, self.scene, .{ .pane = pane, .scale = self.harness.scale });
    }

    pub fn key(self: *Editor, code: dvui.enums.Key) !void {
        try self.keyWith(code, .none);
    }

    pub fn keyWith(self: *Editor, code: dvui.enums.Key, mod: dvui.enums.Mod) !void {
        const Press = struct {
            code: dvui.enums.Key,
            mod: dvui.enums.Mod,
            fn send(input: @This(), harness: *harness_mod.Harness) !void {
                try harness.pressKeyMod(input.code, input.mod);
            }
        };
        try self.frameWith(Press{ .code = code, .mod = mod });
        try self.frames(2);
    }

    pub fn typeText(self: *Editor, text: []const u8) !void {
        const Typed = struct {
            text: []const u8,
            fn send(input: @This(), harness: *harness_mod.Harness) !void {
                try harness.typeText(input.text);
            }
        };
        try self.frameWith(Typed{ .text = text });
        try self.frames(1);
    }

    pub fn click(self: *Editor, name: []const u8) !void {
        const target = self.harness.window().tags.get(name) orelse {
            std.debug.print("no \"{s}\" on screen to click\n", .{name});
            return error.TagNotFound;
        };
        try self.clickAt(target.rect.center());
        try self.frames(2);
    }

    /// A press and its release at `at`.
    pub fn clickAt(self: *Editor, at: dvui.Point.Physical) !void {
        const Point = struct {
            at: dvui.Point.Physical,
            down: bool,
            fn send(input: @This(), harness: *harness_mod.Harness) !void {
                try harness.moveTo(input.at.x, input.at.y);
                try if (input.down) harness.press() else harness.release();
            }
        };
        try self.frameWith(Point{ .at = at, .down = true });
        try self.frameWith(Point{ .at = at, .down = false });
    }

    /// The wheel over `name`, where the tour's bubble leaves it free; a positive
    /// count goes up.
    pub fn wheelOver(self: *Editor, name: []const u8, ticks: f32) !void {
        const Turn = struct {
            at: dvui.Point.Physical,
            ticks: f32,
            fn send(input: @This(), harness: *harness_mod.Harness) !void {
                try harness.moveTo(input.at.x, input.at.y);
                try harness.wheel(input.ticks);
            }
        };
        const target = self.physical(name) orelse return error.TagNotFound;
        const inset = 12 * self.harness.naturalScale();
        const across = [_]f32{ target.x + target.w / 2, target.x + inset, target.x + target.w - inset };
        const down = [_]f32{ target.y + target.h / 2, target.y + inset, target.y + target.h - inset };
        for (down) |y| for (across) |x| {
            const spot = self.logical(.{ .x = x, .y = y, .w = 1, .h = 1 });
            const edge = tour_place.arrow_size;
            if (self.walk().last_bubble) |bubble| {
                const covered: Rect = .{ .x = bubble.x - edge, .y = bubble.y - edge, .w = bubble.w + 2 * edge, .h = bubble.h + 2 * edge };
                if (covered.overlaps(spot)) continue;
            }
            return self.frameWith(Turn{ .at = .{ .x = x, .y = y }, .ticks = ticks });
        };
        return error.CoveredByTheBubble;
    }

    /// Frames until the step's bubble is there, and it and its control stand still:
    /// a page scrolls to its setting under a bubble that keeps its place.
    pub fn settleStep(self: *Editor) !void {
        var bubble: ?Rect = null;
        var control: ?Rect = null;
        var still: usize = 0;
        for (0..60) |_| {
            try self.frames(1);
            const now = self.walk();
            still = if (now.last_bubble != null and stands(now.last_bubble, bubble) and stands(now.last_target, control)) still + 1 else 0;
            bubble = now.last_bubble;
            control = now.last_target;
            if (still >= 2) return;
        }
        return error.NeverStill;
    }

    fn stands(now: ?Rect, before: ?Rect) bool {
        return sameRect(now orelse return before == null, before orelse return false);
    }

    pub fn physical(self: *Editor, name: []const u8) ?dvui.Rect.Physical {
        const found = self.harness.window().tags.get(name) orelse return null;
        return if (found.visible and found.rect.w > 0 and found.rect.h > 0) found.rect else null;
    }

    pub fn logical(self: *Editor, rect: dvui.Rect.Physical) Rect {
        const scale = self.harness.naturalScale();
        return .{ .x = rect.x / scale, .y = rect.y / scale, .w = rect.w / scale, .h = rect.h / scale };
    }

    /// The window as it is, for somebody who asked for pictures.
    pub fn picture(self: *Editor, name: []const u8) !void {
        if (pictureFolder() == null) return;
        // The art styles' sheet draws one picture a frame.
        const styles = &self.scene.preview.style_sheet;
        if (styles.open) try self.frames(styles.thumbs.len + 1);
        try savePicture(&self.harness, name);
    }
};

const NoInput = struct {
    fn send(_: NoInput, _: *harness_mod.Harness) !void {}
};

fn near(left: f32, right: f32, slack: f32) bool {
    return @abs(left - right) <= slack;
}

fn sameRect(left: Rect, right: Rect) bool {
    return near(left.x, right.x, 0.01) and near(left.y, right.y, 0.01) and near(left.w, right.w, 0.01) and near(left.h, right.h, 0.01);
}

// ─── Every step, measured ───────────────────────────────────────────────────

/// A control that shows less than this can't be pressed (`ui_lint`'s hit
/// target), and a setting cut to less shows neither its name nor its help whole.
const least_control: f32 = 24;
const least_setting: f32 = 48;

/// Where the conversation has its cards, as far in from the column's edges as it
/// draws them, less the pixel a bubble may share with them (`tour_place.rightOf`)
/// and what the pixel grid adds to that.
pub fn cardsOf(editor: *Editor) !Rect {
    const column = editor.logical(editor.physical(chat_pane.messages_tag) orelse return error.NoConversation);
    const margin = ds.tokens.current.space_md;
    return .{ .x = column.x + margin, .y = column.y, .w = column.w - 2 * margin - 1.5, .h = column.h };
}

/// What is wrong with the step on screen, or null.
pub fn faultOf(editor: *Editor) !?[]const u8 {
    const walk = editor.walk();
    const step = walk.step() orelse return "the tour is closed";
    const bubble = walk.last_bubble orelse return "no bubble";
    const window: Rect = .{ .x = 0, .y = 0, .w = @as(f32, @floatFromInt(editor.harness.width)) / editor.harness.scale, .h = @as(f32, @floatFromInt(editor.harness.height)) / editor.harness.scale };
    if (!window.contains(bubble, 0.01)) return "the bubble leaves the window";
    const waits = chat_waiting.waits(&editor.scene.chat);
    if (waits and bubble.overlaps(try cardsOf(editor))) return "the bubble is over the conversation, where something waits for an answer";
    if (step.at == .nowhere) return null;
    const target = walk.last_target orelse return "its control is not on screen";
    if (editor.physical(preview_pane.toolbar_tag)) |bar_pixels| {
        // The tool bar stays free where there is room: a small window has none,
        // a sheet covers it, and what is about the title bar hangs over it.
        const bar = editor.logical(bar_pixels);
        const free = step.place() == .none and window.h > 600 and target.y >= bar.y and !waits;
        if (free and bubble.overlaps(bar)) return "the bubble is over the tool bar";
    }
    if (!window.contains(target, 1)) return "its control leaves the window";
    if (@min(target.w, target.h) < least_control - 0.5) return "only a strip of its control shows";
    if (step.place() == .settings) if (settings_rows.pointed()) |setting| {
        if (setting.above > 1) return "its setting is scrolled past its first line";
        const shown = setting.rect.h + 1;
        if (shown < @min(setting.tall, setting.room)) return "its page has room for more of its setting";
        if (shown < @min(setting.tall, least_setting * editor.harness.scale)) return "only a strip of its setting shows";
    };
    // Only a window with little room makes a bubble say less.
    const small = window.w < 740 or window.h < 420;
    if (walk.less != .nothing and !(small and (waits or window.h < 400))) return "the bubble leaves words away, and there is room for them";
    // Beside a card that waits there may be no room left but over what the step is
    // about: over its edge, and in a small window over more of it as long as enough is
    // still to be seen.
    if (waits and small) return if (tour_place.hides(bubble, target)) "the bubble hides its own control" else null;
    if (waits and step.at != .picture and bubble.overlaps(target)) {
        return if (20 * bubble.shared(target) <= target.w * target.h) null else "the bubble is over its own control";
    }
    if (step.at == .picture) {
        return if (walk.last_side == .inside or !bubble.overlaps(target)) null else "the bubble is over the picture it is about";
    }
    if (bubble.overlaps(target)) return "the bubble is over its own control";
    if (walk.last_side == .centred) return "it does not point at its control";
    return null;
}

/// The findings of the layout lint in the bubble's own tree.
pub fn lintBubble(editor: *Editor) !usize {
    var dump = try editor.measured(.tour);
    defer dump.deinit();
    if (dump.frame.widgets.len == 0) {
        std.debug.print("  the bubble was not drawn on the frame that is measured\n", .{});
        return 1;
    }
    var findings = try dump.lint(allocator, .{});
    defer findings.deinit();
    for (findings.items) |finding| {
        std.debug.print("  {s}:{d} {s}: {s}\n", .{ finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
    }
    var wrong = findings.items.len;
    for (dump.frame.widgets) |*widget| {
        // dvui ends a label in "…" once it is any part of a pixel too wide,
        // which is less than the lint's tolerance.
        const cut = ui_lint.labelCut(widget);
        if (!widget.visible or widget.may_cut or cut <= 0.02) continue;
        std.debug.print("  \"{s}\" ends in an ellipsis: {d:.2} px too wide\n", .{ widget.text, cut });
        wrong += 1;
    }
    return wrong;
}

/// Walk `request` and count the steps that are wrong, each printed with its
/// numbers.
pub fn wrongSteps(editor: *Editor, request: tour.Request, name: []const u8) !usize {
    const walk = editor.walk();
    walk.show(request);
    var wrong: usize = 0;
    for (0..request.count()) |index| {
        try expectEqual(index + 1, walk.position());
        editor.settleStep() catch {};
        const step = walk.step().?;
        const fault = try faultOf(editor);
        const findings = if (walk.last_bubble == null) 0 else try lintBubble(editor);
        if (fault != null or findings > 0) {
            wrong += 1;
            std.debug.print("{s} {d} \"{s}\" ({s}): {s}; {d} findings; bubble {?any} {s}, control {?any}\n", .{
                name, index + 1, step.title, step.feature, fault orelse "placed well", findings, walk.last_bubble, @tagName(walk.last_side), walk.last_target,
            });
        }
        var file: [64]u8 = undefined;
        try editor.picture(try std.fmt.bufPrint(&file, "{s}-{d}", .{ name, index + 1 }));
        // As a person goes on: the caret leaves the chat box after the first step.
        try editor.key(.right);
    }
    try expect(!walk.isOpen());
    try editor.frames(1);
    return wrong;
}

/// Every walk in one window: the basics, the chapters, and "Show me" of each
/// feature that is in none of them.
fn measureWindow(width: f32, height: f32, scale: f32) !void {
    const editor = try Editor.create("sandbox3d", width, height, scale);
    defer editor.destroy();
    editor.one_pass = true;
    try editor.frames(ui_dump.Run.settle_frames);
    try measureAll(editor, "");
}

/// The same in the window `editor` is, whatever waits in its chat; the pictures'
/// names begin with `prefix`.
pub fn measureAll(editor: *Editor, prefix: []const u8) !void {
    var name: [64]u8 = undefined;
    var wrong = try wrongSteps(editor, .basics, try std.fmt.bufPrint(&name, "{s}basics", .{prefix}));
    // Its last button leads to the list; the rest starts without a sheet.
    try expect(editor.scene.preview.features_sheet.open);
    editor.scene.preview.closeSheets();
    for (&tour_steps.chapters) |*chapter| wrong += try wrongSteps(editor, .{ .chapter = chapter }, try std.fmt.bufPrint(&name, "{s}{s}", .{ prefix, chapter.key }));
    for (tour_steps.list()) |*feature| {
        if (!isWalked(feature)) wrong += try wrongSteps(editor, .{ .feature = feature }, try std.fmt.bufPrint(&name, "{s}{s}", .{ prefix, feature.key }));
    }
    if (wrong > 0) {
        std.debug.print("{d} steps are wrong in a {d} x {d} window at {d}\n", .{ wrong, editor.harness.width, editor.harness.height, editor.harness.scale });
        return error.StepsAreWrong;
    }
    // The sheets it opened are closed again.
    try expect(!editor.scene.preview.sheetOpen());
}

/// Whether the first tour or a chapter has a step about `feature`.
fn isWalked(feature: *const features.Feature) bool {
    for (tour_steps.basics()) |*step| if (std.mem.eql(u8, step.feature, feature.key)) return true;
    for (&tour_steps.chapters) |*chapter| for (chapter.steps) |*step| {
        if (std.mem.eql(u8, step.feature, feature.key)) return true;
    };
    return false;
}

test "every step points at its own control and covers nothing, in a 1280 x 720 window" {
    try measureWindow(1280, 720, 1);
}

test "every step points at its own control and covers nothing, in a 1280 x 720 window at 175 %" {
    try measureWindow(1280.0 / 1.75, 720.0 / 1.75, 1.75);
}

test "every step points at its own control and covers nothing, in the smallest window" {
    try measureWindow(smallest_width, smallest_height, 1);
}

test "every step points at its own control and covers nothing, in the smallest window at 175 %" {
    try measureWindow(smallest_width, smallest_height, 1.75);
}

/// Whether `measureAll` found a step that is wrong; what it printed says which.
pub fn isWrong(editor: *Editor, prefix: []const u8) !bool {
    measureAll(editor, prefix) catch |err| switch (err) {
        error.StepsAreWrong => return true,
        else => return err,
    };
    return false;
}

/// The windows a person's step is looked at in: the usual one, the same at 175 %,
/// and the smallest.
pub const Window = struct { width: f32, height: f32, scale: f32, name: []const u8 };
pub const windows = [_]Window{
    .{ .width = 1280, .height = 720, .scale = 1, .name = "usual" },
    .{ .width = 1280.0 / 1.75, .height = 720.0 / 1.75, .scale = 1.75, .name = "large-text" },
    .{ .width = smallest_width, .height = smallest_height, .scale = 1, .name = "smallest" },
};

test "while the agent waits for an answer no step's bubble is over the conversation, in any window" {
    var wrong: usize = 0;
    for (windows, [_]Editor.Card{ .approval, .question, .approval }) |window, card| {
        errdefer std.debug.print("in the {s} window\n", .{window.name});
        const editor = try Editor.create("sandbox3d", window.width, window.height, window.scale);
        defer editor.destroy();
        editor.one_pass = true;
        editor.endTurn();
        try editor.ask(card);
        try editor.frames(ui_dump.Run.settle_frames);
        if (try isWrong(editor, "waiting-")) wrong += 1;
    }
    try expectEqual(0, wrong);
}

test "a card that comes up under the first step's bubble moves it aside, and answered it may be there again" {
    for (windows) |window| for ([_]Editor.Card{ .approval, .question }) |card| {
        errdefer std.debug.print("{s} in the {s} window\n", .{ @tagName(card), window.name });
        const editor = try Editor.create("sandbox3d", window.width, window.height, window.scale);
        defer editor.destroy();
        try editor.frames(ui_dump.Run.settle_frames);
        editor.walk().start();
        try editor.settleStep();
        // They write, as the step says, and the agent asks back.
        try editor.typeText("make the ball bounce");
        try editor.key(.enter);
        editor.endTurn();
        try editor.ask(card);
        try editor.frames(4);
        try editor.settleStep();
        try expectEqual(null, try faultOf(editor));
        try expect(!editor.walk().last_bubble.?.overlaps(try cardsOf(editor)));
        try expectEqual(0, try lintBubble(editor));
        var file: [64]u8 = undefined;
        try editor.picture(try std.fmt.bufPrint(&file, "first-step-{s}", .{@tagName(card)}));
        editor.answerCards();
        try editor.settleStep();
        try expectEqual(null, try faultOf(editor));
    };
}

test "in the smallest window a bubble says less rather than hide its control beside a card, and all of it once there is room" {
    const editor = try Editor.create("sandbox3d", smallest_width, smallest_height, 1);
    defer editor.destroy();
    editor.endTurn();
    try editor.ask(.approval);
    try editor.frames(ui_dump.Run.settle_frames);
    // What fits as it is, without the sentence it offers, without its caption too
    // (there a title of two lines leaves the close button its size), and with no more
    // than the first sentence of its text. `alone`: with nothing in its way. All of
    // the longest one is taller than this window.
    const Less = @FieldType(tour.Tour, "less");
    const cases = [_]struct { key: []const u8, less: Less, alone: Less = .nothing }{
        .{ .key = "camera", .less = .nothing },
        .{ .key = "shortcuts", .less = .nothing },
        .{ .key = "controls", .less = .quote },
        .{ .key = "physics", .less = .caption },
        .{ .key = "identity", .less = .caption },
        .{ .key = "import", .less = .words, .alone = .quote },
    };
    for (cases) |case| {
        errdefer std.debug.print("\"{s}\" leaves away: {s}\n", .{ case.key, @tagName(editor.walk().less) });
        const feature = tour_steps.find(case.key).?;
        const quote = feature.ask[0..16];
        const caption = feature.area.title();
        editor.walk().show(.{ .feature = feature });
        try editor.settleStep();
        try expectEqual(case.less, editor.walk().less);
        try expectEqual(null, try faultOf(editor));
        try expectEqual(0, try lintBubble(editor));
        const step = editor.walk().step().?;
        const start = step.text[0 .. std.mem.find(u8, step.text, ". ") orelse step.text.len];
        const end = step.text[step.text.len - 16 ..];
        try expect(try editor.bubbleSays(step.title) and try editor.bubbleSays(start));
        try expectEqual(case.less == .nothing, try editor.bubbleSays(quote));
        try expectEqual(case.less == .nothing or case.less == .quote, try editor.bubbleSays(caption));
        try expectEqual(case.less != .words, try editor.bubbleSays(end));
        // Nothing waits any more: it is beside its control, and says its words again.
        editor.answerCards();
        try editor.frames(4);
        try editor.settleStep();
        try expectEqual(case.alone, editor.walk().less);
        try expectEqual(null, try faultOf(editor));
        try expectEqual(case.alone == .nothing, try editor.bubbleSays(quote));
        try expect(try editor.bubbleSays(caption) and try editor.bubbleSays(end));
        editor.walk().dismiss();
        try editor.ask(.approval);
        try editor.frames(4);
    }
    // They make the window bigger, and the card still waits.
    try editor.showFeature("physics");
    try expectEqual(.caption, editor.walk().less);
    editor.harness.drawn = false;
    editor.harness.width = 1280;
    editor.harness.height = 720;
    try editor.frames(4);
    try editor.settleStep();
    try expectEqual(.nothing, editor.walk().less);
    try expectEqual(null, try faultOf(editor));
}

test "without git the steps about going back say what is missing, whole in the smallest window too" {
    for ([_]struct { width: f32, height: f32, scale: f32 }{
        .{ .width = 1280, .height = 720, .scale = 1 },
        .{ .width = smallest_width, .height = smallest_height, .scale = 1 },
        .{ .width = smallest_width, .height = smallest_height, .scale = 1.75 },
    }) |window| {
        const editor = try Editor.create("sandbox3d", window.width, window.height, window.scale);
        defer editor.destroy();
        editor.one_pass = true;
        try editor.frames(ui_dump.Run.settle_frames);
        const missing = "need Git, a free program";
        for ([_][]const u8{ "undo", "history" }) |key| {
            const request: tour.Request = .{ .feature = features.find(key).? };
            editor.scene.chat.history_problem = "";
            editor.walk().show(request);
            try editor.settleStep();
            try expect(!try editor.bubbleSays(missing));

            editor.scene.chat.history_problem = chat_history_actions.no_git;
            editor.walk().show(request);
            try editor.settleStep();
            try expect(try editor.bubbleSays(missing));
            const fault = try faultOf(editor);
            errdefer std.debug.print("{s} in a {d} x {d} window at {d}: {s}\n", .{ key, window.width, window.height, window.scale, fault orelse "placed well" });
            try expect(fault == null);
            try expectEqual(0, try lintBubble(editor));
            var file: [64]u8 = undefined;
            try editor.picture(try std.fmt.bufPrint(&file, "{s}-without-git", .{key}));
        }
        // What does not need it says nothing of it.
        editor.walk().start();
        try editor.settleStep();
        try expect(!try editor.bubbleSays(missing));
    }
}

/// The smallest window the editor can be made (`game.zig`'s limit).
const smallest_width = 642;
const smallest_height = 360;

// ─── The walk ───────────────────────────────────────────────────────────────

/// The network behind every host of the session: it answers nothing, and counts
/// who asked.
const Network = struct {
    asked: usize = 0,

    fn fetcher(self: *Network) update.Fetcher {
        return .{ .context = self, .vtable = &.{ .fetch = fetch, .send = send } };
    }

    fn fetch(context: *anyopaque, _: []const u8, _: *std.Io.Writer) update.FetchError!void {
        const self: *Network = @ptrCast(@alignCast(context));
        self.asked += 1;
        return error.FetchFailed;
    }

    fn send(context: *anyopaque, _: update.SendRequest, _: *std.Io.Writer) update.FetchError!u16 {
        const self: *Network = @ptrCast(@alignCast(context));
        self.asked += 1;
        return error.FetchFailed;
    }
};

/// What a person would find changed after the tour.
pub const Footprint = struct {
    /// Every file of the project, its history included.
    files: u64,
    /// What went to the network.
    asked: usize,
    /// The messages of the chat.
    messages: usize,
    /// Writes to the world.
    world: u64,
    running: bool,

    pub fn of(editor: *Editor) !Footprint {
        const session = editor.session;
        return .{
            .files = try filesOf(editor.root),
            .asked = editor.network.asked,
            .messages = editor.scene.chat.convo.entries.items.len,
            .world = session.world.write_revision,
            .running = session.play_state != .stopped or session.tripo_jobs.background() or session.blender_jobs.background() or editor.scene.chat.isBusy(),
        };
    }
};

/// A sum over the names and the contents of every file under `root`.
fn filesOf(root: []const u8) !u64 {
    var folder = try std.Io.Dir.cwd().openDir(blocking_io.io(), root, .{ .iterate = true });
    defer folder.close(blocking_io.io());
    var walker = try folder.walk(allocator);
    defer folder_walk.end(&walker, blocking_io.io());
    // The walk's order is the file system's, so the sum may not depend on it.
    var sum: u64 = 0;
    while (try walker.next(blocking_io.io())) |entry| {
        var hash = std.hash.Wyhash.init(1);
        hash.update(entry.path);
        if (entry.kind == .file) {
            const bytes = try entry.dir.readFileAlloc(blocking_io.io(), entry.basename, allocator, .unlimited);
            defer allocator.free(bytes);
            hash.update(bytes);
        }
        sum +%= hash.final();
    }
    return sum;
}

/// Every walk there is, one after the other, with `goOn` for each step.
fn walkEverything(editor: *Editor, comptime goOn: fn (*Editor) anyerror!void) !void {
    var requests: [1 + tour_steps.chapters.len]tour.Request = undefined;
    requests[0] = .basics;
    for (&tour_steps.chapters, requests[1..]) |*chapter, *request| request.* = .{ .chapter = chapter };
    for (requests) |request| {
        editor.walk().show(request);
        for (0..request.count()) |index| {
            try expectEqual(index + 1, editor.walk().position());
            try editor.settleStep();
            try goOn(editor);
        }
        try expect(!editor.walk().isOpen());
        try editor.frames(2);
        // The first tour ends in the sheet that has the rest.
        try expectEqual(request == .basics, editor.scene.preview.features_sheet.open);
        if (request == .basics) try editor.key(.escape);
        try expect(!editor.scene.preview.sheetOpen());
    }
}

test "the whole tour by the keyboard alone, and nothing was sent, written or started" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    try editor.frames(ui_dump.Run.settle_frames);
    const before = try Footprint.of(editor);
    try walkEverything(editor, struct {
        fn goOn(at: *Editor) anyerror!void {
            try at.key(.enter);
        }
    }.goOn);
    try expectEqual(before, try Footprint.of(editor));
    try expect(editor.scene.chat.composerIsEmpty());
    try expect(editor.scene.tour_done);
}

test "the whole tour by the mouse alone, and nothing was sent, written or started" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    try editor.frames(ui_dump.Run.settle_frames);
    const before = try Footprint.of(editor);
    try walkEverything(editor, struct {
        fn goOn(at: *Editor) anyerror!void {
            try at.click(tour.next_tag);
        }
    }.goOn);
    try expectEqual(before, try Footprint.of(editor));
    try expect(editor.scene.chat.composerIsEmpty());
}

test "left goes back, Tab reaches the bubble's buttons, and Enter presses the one it is on" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    try editor.frames(ui_dump.Run.settle_frames);
    editor.walk().start();
    try editor.settleStep();
    try editor.key(.right);
    try editor.key(.right);
    try expectEqual(@as(usize, 3), editor.walk().position());
    try editor.key(.left);
    try expectEqual(@as(usize, 2), editor.walk().position());
    try editor.settleStep();
    // The first stop is the close button.
    try editor.key(.tab);
    try expect(editor.walk().isOpen());
    try editor.key(.enter);
    try expect(!editor.walk().isOpen());
    try expect(editor.scene.tour_done);
    // Closed, Esc is somebody else's again.
    try editor.key(.escape);
    try expect(!editor.walk().isOpen());
}

test "the tour never takes a key from the chat box while it is being typed in" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    try editor.frames(ui_dump.Run.settle_frames);
    editor.walk().start();
    try editor.settleStep();
    try editor.click(chat_pane.composer_tag);
    try expect(editor.scene.ctx.text_input_active);
    const messages = editor.scene.chat.convo.entries.items.len;
    try editor.typeText("hi");
    try editor.key(.enter);
    try expectEqual(@as(usize, 1), editor.walk().position());
    try expect(editor.scene.chat.convo.entries.items.len > messages);
    // A press on the bubble gives it the keys back, and Esc closes it.
    try editor.click(tour.bubble_tag);
    try expect(!editor.scene.ctx.text_input_active);
    try editor.key(.escape);
    try expect(!editor.walk().isOpen());
    try expect(editor.scene.tour_done);
}

test "\"Type it here\" holds: what is typed at the first step is in the chat box, and with nothing there the keys are the tour's" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    const chat = &editor.scene.chat;
    const walk = editor.walk();
    try editor.frames(ui_dump.Run.settle_frames);
    walk.start();
    try editor.settleStep();
    // On its way the pointer crosses the picture, which takes the keyboard from an
    // empty chat box otherwise.
    const Move = struct {
        at: dvui.Point.Physical,
        fn send(input: @This(), harness: *harness_mod.Harness) !void {
            try harness.moveTo(input.at.x, input.at.y);
        }
    };
    const picture = editor.scene.preview.viewport_rect.?;
    for ([_]f32{ 0.5, 0.6, 0.7 }) |along| try editor.frameWith(Move{ .at = .{ .x = picture.x + along * picture.w, .y = picture.y + 0.5 * picture.h } });

    const messages = chat.convo.entries.items.len;
    // A letter at a time, as a person does.
    for ("hi") |letter| try editor.typeText(&.{letter});
    try expectEqualStrings("hi", std.mem.sliceTo(&chat.composer_buffer, 0));
    try editor.key(.enter);
    try expect(chat.convo.entries.items.len > messages);
    try expectEqual(@as(usize, 1), walk.position());
    // Sent, and nothing is written there any more.
    try editor.key(.right);
    try expectEqual(@as(usize, 2), walk.position());
    try editor.typeText("x");
    try expect(chat.composerIsEmpty());

    // Closed at that step, the caret goes with it.
    try editor.key(.left);
    try editor.settleStep();
    try expect(editor.scene.ctx.text_input_active);
    try editor.key(.escape);
    try expect(!walk.isOpen());
    try expect(!editor.scene.ctx.text_input_active);
}

/// The first tour at its step about `feature`.
fn stepAbout(editor: *Editor, feature: []const u8) !usize {
    editor.walk().start();
    while (!std.mem.eql(u8, editor.walk().step().?.feature, feature)) editor.walk().next();
    try editor.settleStep();
    return editor.walk().position();
}

test "while the game plays the arrows and Enter are the game's, until the bubble is pressed" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    const preview = &editor.scene.preview;
    const walk = editor.walk();
    try editor.frames(ui_dump.Run.settle_frames);
    const at = try stepAbout(editor, "play");
    // What the step tells a person to do: with the mouse, then with the keys while
    // the bubble has the keyboard.
    for ([_]bool{ false, true }) |by_key| {
        errdefer std.debug.print("played by a key: {}\n", .{by_key});
        if (by_key) {
            // The chat box had it before.
            try editor.click(chat_pane.composer_tag);
            try editor.click(tour.bubble_tag);
            try expect(walk.has_keyboard);
            preview.togglePlay();
            try editor.frames(3);
        } else try editor.click(preview_pane.Tool.play.tagName().?);
        try expectEqual(.playing, editor.session.play_state);
        try expect(preview.keepsKeys(&editor.scene.ctx));
        for ([_]dvui.enums.Key{ .right, .enter, .left, .escape }) |code| {
            try editor.key(code);
            try expect(walk.isOpen());
            try expectEqual(at, walk.position());
        }
        preview.stopPlay();
        try editor.frames(3);
        try expectEqual(.stopped, editor.session.play_state);
    }
    // Still playing, and the person comes back to the tour.
    try editor.click(preview_pane.Tool.play.tagName().?);
    try editor.click(tour.bubble_tag);
    try editor.key(.right);
    try expectEqual(at + 1, walk.position());
    try expectEqual(.playing, editor.session.play_state);
    preview.stopPlay();

    // At "Type it here" the caret in the chat box makes room for the game too.
    walk.start();
    try editor.settleStep();
    try expect(editor.scene.ctx.text_input_active);
    preview.togglePlay();
    try editor.frames(4);
    try expect(preview.keepsKeys(&editor.scene.ctx));
}

test "a menu the person opens over a step has the keys until it closes, and then Esc is the tour's again" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    try editor.frames(ui_dump.Run.settle_frames);
    const Menu = struct { opener: []const u8, tag: []const u8 };
    // Two that take the keyboard as they open (`ds.popover`, the model's list too),
    // and one that does not. The step speaks of the first.
    for ([_]Menu{
        .{ .opener = chat_pane.history_button_tag, .tag = chat_pane.history_popover_tag },
        .{ .opener = help_menu.button_tag, .tag = help_menu.menu_tag },
        .{ .opener = preview_pane.Tool.speed.tagName().?, .tag = preview_pane.time_menu_tag },
    }) |menu| {
        errdefer std.debug.print("{s}\n", .{menu.tag});
        const at = try stepAbout(editor, "undo");
        try editor.click(menu.opener);
        try editor.frames(4);
        try expect(editor.physical(menu.tag) != null);
        try editor.key(.left);
        try expectEqual(at, editor.walk().position());
        try editor.key(.escape);
        try editor.frames(20);
        try expect(editor.physical(menu.tag) == null);
        try expectEqual(at, editor.walk().position());
        try editor.key(.escape);
        try expect(!editor.walk().isOpen());
    }
}

test "a key pressed for an action of the game is the action's, an arrow too, and Esc gives up on it, not the tour" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    const input = &editor.scene.preview.input;
    try editor.frames(ui_dump.Run.settle_frames);
    editor.walk().show(tour.Request.parse("controls").?);
    try editor.settleStep();
    // "Click a key to change it."
    try editor.click(input_sheet.first_binding_tag);
    const asked = input.listening orelse return error.NotWaitingForAKey;
    try editor.key(.right);
    try expect(!input.isListening());
    try expect(editor.walk().isOpen());
    const bound = input.rows[asked.row].list(input_sheet.listFor(asked.which, .key));
    try std.testing.expectEqualStrings(input_sheet.keyName(.right), bound.get(asked.index));

    try editor.click(input_sheet.first_binding_tag);
    try expect(input.isListening());
    try editor.key(.escape);
    try expect(!input.isListening());
    try expect(editor.walk().isOpen());
    try editor.key(.escape);
    try expect(!editor.walk().isOpen());
}

test "in photo mode the tour is out of sight and takes no key, and it is there again after it" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    const preview = &editor.scene.preview;
    try editor.frames(ui_dump.Run.settle_frames);
    const at = try stepAbout(editor, "place");
    preview.togglePhotoMode();
    try editor.frames(3);
    try expect(editor.physical(tour.bubble_tag) == null);
    for ([_]dvui.enums.Key{ .right, .enter, .escape }) |code| try editor.key(code);
    try expectEqual(at, editor.walk().position());
    preview.togglePhotoMode();
    try editor.settleStep();
    try expect(editor.physical(tour.bubble_tag) != null);
    try editor.key(.right);
    try expectEqual(at + 1, editor.walk().position());
}

test "a control the person scrolls away is not pulled back, and its bubble stays where it was" {
    const editor = try Editor.create("sandbox3d", smallest_width, smallest_height, 1);
    defer editor.destroy();
    const walk = editor.walk();
    try editor.frames(ui_dump.Run.settle_frames);
    // The Build button, at the end of the form: the sheet went down to it.
    walk.show(tour.Request.parse("sharing").?);
    try editor.settleStep();
    try expect(walk.last_target != null);
    const bubble = walk.last_bubble.?;
    try editor.wheelOver(publish_sheet.form_tag, 2000);
    for (0..30) |_| {
        try editor.frames(1);
        try expect(walk.last_bubble != null);
    }
    try expectEqual(null, walk.last_target);
    try expect(sameRect(bubble, walk.last_bubble.?));
    // Back to it by hand: pointed at again.
    for (0..60) |_| {
        if (walk.last_target != null) return;
        try editor.wheelOver(publish_sheet.form_tag, -40);
        try editor.frames(4);
    }
    return error.NeverPointedAtAgain;
}

test "a step takes the keyboard from the sheet it opened, search field and all" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    try editor.frames(ui_dump.Run.settle_frames);
    editor.walk().show(tour.Request.parse("making").?);
    for (1..editor.walk().count() + 1) |position| {
        try expectEqual(position, editor.walk().position());
        try editor.settleStep();
        try expect(editor.scene.preview.sheetOpen());
        try expect(!editor.scene.ctx.text_input_active);
        try editor.key(.right);
    }
    try expect(!editor.walk().isOpen());
    try expect(!editor.scene.preview.sheetOpen());
}

// ─── The offers ─────────────────────────────────────────────────────────────

test "Connect Tripo leaves the person at the key's field, on Tripo's own card" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    const preview = &editor.scene.preview;
    try editor.frames(ui_dump.Run.settle_frames);
    const before = try Footprint.of(editor);
    editor.walk().show(tour.Request.parse("tripo").?);
    try editor.settleStep();
    try editor.click(tour.offer_tag);
    try editor.frames(4);
    try expect(!editor.walk().isOpen());
    try expectEqual(@as(?feature_door.Sheet, .settings), preview.openedSheet());
    try expectEqual(.art_tools, preview.settings_sheet.page);
    try expect(preview.settings_sheet.tripo_page.linking);
    // The keyboard is in the field.
    try expect(editor.scene.ctx.text_input_active);
    try expectEqual(before, try Footprint.of(editor));
}

test "Put this in the chat puts the words in the chat box, after what is typed there, and sends nothing" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    try editor.frames(ui_dump.Run.settle_frames);
    const before = try Footprint.of(editor);
    const ask = features.find("sounds").?.ask;

    editor.walk().show(tour.Request.parse("sounds").?);
    try editor.settleStep();
    try editor.click(tour.offer_tag);
    try editor.frames(2);
    try expect(!editor.walk().isOpen());
    try expect(!editor.scene.preview.sheetOpen());
    try expectEqualStrings(ask, editor.typedIn());

    editor.walk().show(tour.Request.parse("sounds").?);
    try editor.settleStep();
    try editor.click(tour.offer_tag);
    try editor.frames(2);
    const both = std.mem.trimEnd(u8, editor.typedIn(), " ");
    try expect(both.len > 2 * ask.len and std.mem.startsWith(u8, both, ask) and std.mem.endsWith(u8, both, ask));
    try expectEqual(before, try Footprint.of(editor));
}

// ─── The ways to it ─────────────────────────────────────────────────────────

test "/tour opens the first tour, a chapter or one feature, and says when there is no such tour" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    try editor.frames(ui_dump.Run.settle_frames);
    const cases = [_]struct { typed: []const u8, title: ?[]const u8 }{
        .{ .typed = "/tour", .title = tour_steps.basics()[0].title },
        .{ .typed = "/tour making", .title = tour_steps.chapters[0].steps[0].title },
        .{ .typed = "/tour tripo", .title = "Models from your pictures" },
        .{ .typed = "/tour split screen", .title = "Several players on one screen" },
        .{ .typed = "/tour xyzzyplugh", .title = null },
    };
    for (cases) |case| {
        const messages = editor.scene.chat.convo.entries.items.len;
        try editor.click(chat_pane.composer_tag);
        try editor.typeText(case.typed);
        try editor.key(.enter);
        if (case.title) |title| {
            try editor.settleStep();
            try expectEqualStrings(title, editor.walk().step().?.title);
            editor.walk().dismiss();
            try editor.frames(2);
        } else {
            try expect(!editor.walk().isOpen());
            try expect(editor.scene.chat.convo.entries.items.len > messages);
        }
    }
}

test "Take the tour on the F1 sheet starts the first tour, and the sheet makes room for it" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    try editor.frames(ui_dump.Run.settle_frames);
    editor.scene.preview.openSheet(.shortcuts);
    try editor.frames(4);
    try editor.click(preview_pane.shortcut_tour_tag);
    try editor.settleStep();
    try expectEqualStrings(tour_steps.basics()[0].title, editor.walk().step().?.title);
    try expect(!editor.scene.preview.sheetOpen());
}

test "a closed tour draws nothing" {
    const editor = try Editor.create("sandbox3d", 1280, 720, 1);
    defer editor.destroy();
    try editor.frames(8);
    editor.scene.pass = .only;
    var dump = try ui_dump.captureUi(allocator, &editor.harness, editor.scene, .{ .pane = .tour, .scale = 1 });
    defer dump.deinit();
    try expectEqual(@as(usize, 0), dump.frame.widgets.len);
}
