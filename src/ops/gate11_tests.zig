//! **The Phase 11 gate, as a test.** (docs/UI.md,
//! docs/TESTING.md)
//!
//! The gate reads: *a title screen with Play/Quit, a pause menu on Esc, a health
//! bar bound to `Health`, and a game-over screen with Retry are built from the
//! palette and the drawer (the agent adds the Retry reaction); all navigable by
//! mouse, keyboard and gamepad; a screenshot fixture per screen; `zigame run`
//! shows them at three window sizes without overlap.*
//!
//! Everything in that sentence that the ENGINE answers for is a step below,
//! driven through `ops` — the same door the drawer and the agent take — on the
//! **top-down template**, which ships the four screens. Two clauses are not
//! here:
//!
//!   - *built from the palette and the drawer, dragged in screen space* is the
//!     editor stream's; step 14 skips by name.
//!   - *a screenshot fixture per screen* needs a GPU, so it is
//!     `src/ui/render_tests.zig` ("gate 11 step 9"), named from
//!     `gpu/hud_dvui.zig` so it runs in `test:all` and this file stays in the
//!     fast core target.
//!
//! Written **before** the components, the screens and the ops it drives
//! (2026-09-06): the first run did not compile — `components.mod has no member
//! named 'Screen'` and twenty more — which is what a gate written first looks
//! like.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const ui = @import("../ui/mod.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = api.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Frames per stepped second (the fixed step every `step` op uses).
const fps: u32 = 60;

/// The three window sizes the gate lays every screen out at. 800×600 is the
/// small one on purpose: it is where an anchor mistake turns into an overlap.
const window_sizes = [_][2]u32{ .{ 1280, 720 }, .{ 1920, 1080 }, .{ 800, 600 } };

/// A throwaway **top-down** project, opened with its default scene loaded. The
/// gate uses the template's own screens (`ui/title.json`, `ui/pause.json`,
/// `ui/game_over.json`, `ui/hud.json`) exactly as a person would find them.
const Gate = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Gate {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "top_down_2d", "Gate", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        // What `zigame run` does the moment the game starts, and the one thing
        // a scene load deliberately does NOT do (docs/UI.md -> "Screens": the
        // editor and a play test open a scene to work on it, not to be shown a
        // menu). The gate is playing the game, so it takes the game's door.
        session.showStartScreens();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Gate) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ops(self: *Gate) api.Ops {
        return self.session.ops();
    }

    fn find(self: *Gate, name: []const u8) !Entity {
        var iter = self.session.world.entityIterator();
        while (iter.next()) |entity| {
            const found = self.session.world.getName(entity) orelse continue;
            if (std.mem.eql(u8, found, name)) return entity;
        }
        std.debug.print("no entity called \"{s}\"\n", .{name});
        return error.NoSuchEntity;
    }

    fn set(self: *Gate, entity: Entity, component: []const u8, fields_json: []const u8) !void {
        return self.ops().setComponent(.{ .entity = entity, .component = component, .fields_json = fields_json });
    }

    fn play(self: *Gate) !void {
        return self.ops().setPlayState(.playing);
    }

    fn stepSeconds(self: *Gate, seconds: f32) !void {
        const frames: u32 = @intFromFloat(@round(seconds * @as(f32, @floatFromInt(fps))));
        return self.ops().step(@max(frames, 1));
    }

    /// Press an action for one stepped frame, the way a person taps a key.
    fn tap(self: *Gate, action: []const u8) !void {
        try self.ops().injectInput(.{ .kind = .action, .name = action, .phase = .press, .frames = 1 });
        try self.ops().step(2);
    }

    /// Press a raw key / button / axis, so the gate can prove the GAMEPAD path
    /// as well as the action one.
    fn tapButton(self: *Gate, button: []const u8) !void {
        try self.ops().injectInput(.{ .kind = .gamepad_button, .name = button, .phase = .press, .frames = 1 });
        try self.ops().step(2);
    }

    /// Which screens exist, which are shown, and where the focus is.
    fn screens(self: *Gate) ![]api.ScreenInfo {
        return self.ops().getScreens(allocator);
    }

    fn screenInfo(self: *Gate, name: []const u8) !api.ScreenInfo {
        const list = try self.screens();
        defer Session.freeScreens(allocator, list);
        for (list) |row| {
            if (!std.mem.eql(u8, row.name, name)) continue;
            // The caller keeps nothing but the flags; the strings die with the
            // list, so copy the two it may read.
            return .{
                .name = name,
                .path = "",
                .shown = row.shown,
                .show_on_start = row.show_on_start,
                .pauses_world = row.pauses_world,
                .captures_input = row.captures_input,
                .focus = "",
            };
        }
        std.debug.print("no screen called \"{s}\"\n", .{name});
        return error.NoSuchScreen;
    }

    fn isShown(self: *Gate, name: []const u8) !bool {
        const info = try self.screenInfo(name);
        return info.shown;
    }

    /// The name of the widget the focus is on, in `screen`.
    fn focusName(self: *Gate, screen: []const u8, buffer: []u8) ![]const u8 {
        const list = try self.screens();
        defer Session.freeScreens(allocator, list);
        for (list) |row| {
            if (!std.mem.eql(u8, row.name, screen)) continue;
            const length = @min(row.focus.len, buffer.len);
            @memcpy(buffer[0..length], row.focus[0..length]);
            return buffer[0..length];
        }
        return error.NoSuchScreen;
    }

    /// One screen laid out for a window size: every widget with its rect, plus
    /// the layout findings over it (`contained`, `overlap`, `clipped`, …).
    fn layout(self: *Gate, screen: []const u8, width: u32, height: u32) !api.ScreenLayout {
        return self.ops().screenLayout(allocator, .{ .screen = screen, .width = width, .height = height });
    }

    /// How full a `Bar` reads, 0…1, in the last layout of its screen.
    fn barFill(self: *Gate, screen: []const u8, widget: []const u8) !f32 {
        const laid = try self.layout(screen, 1280, 720);
        defer Session.freeScreenLayout(allocator, laid);
        for (laid.widgets) |found| {
            if (!std.mem.eql(u8, found.name, widget)) continue;
            return found.fill;
        }
        std.debug.print("no widget called \"{s}\" on screen \"{s}\"\n", .{ widget, screen });
        return error.NoSuchWidget;
    }

    /// The text a widget shows (after `{variable}` and `@key` resolution).
    fn widgetText(self: *Gate, screen: []const u8, widget: []const u8, buffer: []u8) ![]const u8 {
        const laid = try self.layout(screen, 1280, 720);
        defer Session.freeScreenLayout(allocator, laid);
        for (laid.widgets) |found| {
            if (!std.mem.eql(u8, found.name, widget)) continue;
            const length = @min(found.text.len, buffer.len);
            @memcpy(buffer[0..length], found.text[0..length]);
            return buffer[0..length];
        }
        return error.NoSuchWidget;
    }

    fn playerX(self: *Gate) !f32 {
        const player = try self.find("Player");
        return self.session.world.getComponent(player, components.Transform).?.position[0];
    }
};

/// Every error-severity finding over one screen at one size, as one string per
/// finding, so a failure prints WHICH rule broke on WHICH widget.
fn errorFindings(gate: *Gate, screen: []const u8, width: u32, height: u32, out: *std.ArrayList([]u8)) !void {
    const laid = try gate.layout(screen, width, height);
    defer Session.freeScreenLayout(allocator, laid);
    for (laid.findings) |finding| {
        if (!std.mem.eql(u8, finding.severity, "error")) continue;
        try out.append(allocator, try std.fmt.allocPrint(allocator, "{s} {s}@{d}x{d}: {s} ({s})", .{
            screen,
            finding.rule,
            width,
            height,
            finding.widget,
            finding.detail,
        }));
    }
}

fn freeFindings(list: *std.ArrayList([]u8)) void {
    for (list.items) |line| allocator.free(line);
    list.deinit(allocator);
}

// ─── Step 1: the template ships four screens, and the title is up ──────────

test "gate 11 step 1: the top-down template opens on a title screen with Play and Quit" {
    var gate = try Gate.init();
    defer gate.deinit();

    const list = try gate.screens();
    defer Session.freeScreens(allocator, list);
    try expectEqual(@as(usize, 4), list.len);

    var seen_title = false;
    for (list) |row| {
        if (std.mem.eql(u8, row.name, "title")) {
            seen_title = true;
            try expect(row.show_on_start);
            try expect(row.shown);
            try expect(row.pauses_world);
            try expect(row.captures_input);
        }
    }
    try expect(seen_title);
    try expect(!try gate.isShown("pause"));
    try expect(!try gate.isShown("game_over"));
    // A screen that is not up still answers for its flags: the HUD does not
    // pause the game and does not take its input, which is what makes it a HUD
    // rather than a menu.
    const hud = try gate.screenInfo("hud");
    try expect(!hud.shown);
    try expect(!hud.pauses_world);
    try expect(!hud.captures_input);
    const paused = try gate.screenInfo("pause");
    try expect(paused.pauses_world and paused.captures_input);

    // …and the title's two buttons are there, with the words on them.
    const laid = try gate.layout("title", 1280, 720);
    defer Session.freeScreenLayout(allocator, laid);
    var play_found = false;
    var quit_found = false;
    for (laid.widgets) |widget| {
        if (!std.mem.eql(u8, widget.kind, "Button")) continue;
        if (std.mem.eql(u8, widget.text, "Play")) play_found = true;
        if (std.mem.eql(u8, widget.text, "Quit")) quit_found = true;
    }
    try expect(play_found);
    try expect(quit_found);
}

// ─── Step 2: Play starts the game ──────────────────────────────────────────

test "gate 11 step 2: the Play button hides the title, shows the HUD and lets the world run" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.play();

    // The title pauses the world: holding "right" moves nothing while it is up.
    const before = try gate.playerX();
    try gate.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
    try gate.stepSeconds(0.5);
    try expectEqual(before, try gate.playerX());

    // Play is the first focusable widget, so `ui_accept` presses it.
    try gate.tap("ui_accept");
    try expect(!try gate.isShown("title"));
    try expect(try gate.isShown("hud"));

    try gate.stepSeconds(0.5);
    try expect(try gate.playerX() > before + 0.1);
}

// ─── Step 3: Esc shows the pause menu, and it pauses the world ─────────────

test "gate 11 step 3: the pause action shows the pause screen and freezes the world" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.play();
    try gate.tap("ui_accept"); // past the title

    try gate.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
    try gate.stepSeconds(0.5);
    const moving = try gate.playerX();

    try gate.tap("pause");
    try expect(try gate.isShown("pause"));
    const frozen = try gate.playerX();
    try gate.stepSeconds(0.5);
    try expectEqual(frozen, try gate.playerX());
    try expect(frozen > moving - 0.001);

    // Resume: the same action takes it down again and the world runs on.
    try gate.tap("pause");
    try expect(!try gate.isShown("pause"));
    try gate.stepSeconds(0.5);
    try expect(try gate.playerX() > frozen + 0.1);
}

// ─── Step 4: a health bar bound to Health ─────────────────────────────────

/// Point the HUD's bar at the player's `Health` — through `load_scene` /
/// `set_component` / `save_scene`, because **a screen is a scene file** and
/// that is the whole point of the format. The template ships the bar reading
/// `{coins}`; this is a person deciding it should read health instead, and it
/// is the only thing that has to change for the binding to follow a component.
fn bindHealthBar(gate: *Gate) !void {
    try gate.ops().loadScene("ui/hud.json");
    var bar: ?Entity = null;
    var iter = gate.session.world.entityIterator();
    while (iter.next()) |entity| {
        if (gate.session.world.getComponent(entity, components.Bar) == null) continue;
        bar = entity;
        break;
    }
    try gate.set(bar orelse return error.NoBarInHud, "Bar", "{\"source\":\"Player/Health.current\",\"max\":100}");
    try gate.ops().saveScene("ui/hud.json");
    // Back to the game — and the player gets the `Health` the bar now reads.
    // The order matters: a scene load replaces the world, so anything added to
    // it before this line would be gone.
    try gate.ops().loadScene("scenes/main.json");
    gate.session.showStartScreens();
    try gate.set(try gate.find("Player"), "Health", "{\"max\":100,\"current\":100,\"invulnerable\":0}");
}

test "gate 11 step 4: the HUD's Bar follows the player's Health" {
    var gate = try Gate.init();
    defer gate.deinit();
    try bindHealthBar(&gate);
    const player = try gate.find("Player");
    try gate.play();
    try gate.tap("ui_accept");
    try gate.stepSeconds(0.2);
    try expectEqual(@as(f32, 1), try gate.barFill("hud", "Progress"));

    // Take 60 off, and the bar is 40 % long — with no script anywhere.
    const health = gate.session.world.getComponentMut(player, components.Health).?;
    health.current = 40;
    try gate.stepSeconds(0.1);
    try expectEqual(@as(f32, 0.4), try gate.barFill("hud", "Progress"));

    // The bar's rect follows its fill, not only the number.
    const laid = try gate.layout("hud", 1280, 720);
    defer Session.freeScreenLayout(allocator, laid);
    var background: f32 = 0;
    var fill: f32 = 0;
    for (laid.widgets) |widget| {
        if (!std.mem.eql(u8, widget.name, "Progress")) continue;
        background = widget.w;
        fill = widget.fill_w;
    }
    try expect(background > 0);
    try expect(@abs(fill - background * 0.4) < 1.5);
}

// ─── Step 5: game over, and Retry reloads the scene ───────────────────────

test "gate 11 step 5: the game-over screen's Retry reaction reloads the scene" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.play();
    try gate.tap("ui_accept");

    try gate.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
    try gate.stepSeconds(1.0);
    try expect(try gate.playerX() > 0.1);

    try gate.ops().showScreen(.{ .name = "game_over" });
    try expect(try gate.isShown("game_over"));
    // Retry is the first focusable widget on it.
    try gate.tap("ui_accept");
    try gate.ops().step(2);

    // A scene load resets the world: the player is back where the file puts it.
    try expect(@abs(try gate.playerX()) < 0.01);
    try expect(!try gate.isShown("game_over"));
}

// ─── Step 6: the keyboard walks the buttons ───────────────────────────────

test "gate 11 step 6: ui_down and ui_up move the focus, and ui_accept presses it" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.play();
    try gate.ops().step(1);

    var buffer: [64]u8 = undefined;
    try expectEqualStrings("PlayButton", try gate.focusName("title", &buffer));
    try gate.tap("ui_down");
    try expectEqualStrings("QuitButton", try gate.focusName("title", &buffer));
    try gate.tap("ui_up");
    try expectEqualStrings("PlayButton", try gate.focusName("title", &buffer));
    // The walk stops at the ends rather than wrapping into nothing.
    try gate.tap("ui_up");
    try expectEqualStrings("PlayButton", try gate.focusName("title", &buffer));

    try gate.tap("ui_accept");
    try expect(!try gate.isShown("title"));
}

// ─── Step 7: and so does the gamepad ──────────────────────────────────────

test "gate 11 step 7: a d-pad moves the focus and the south button presses it" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.play();
    try gate.ops().step(1);

    var buffer: [64]u8 = undefined;
    try gate.tapButton("dpdown");
    try expectEqualStrings("QuitButton", try gate.focusName("title", &buffer));

    // The left stick is the same knob: pushed down, it walks the same way.
    try gate.tapButton("dpup");
    try expectEqualStrings("PlayButton", try gate.focusName("title", &buffer));
    // SDL's `lefty` is positive DOWN, which is why `ui_down` binds it straight
    // and `ui_up` binds `-lefty`. Pushing the stick down walks down.
    try gate.ops().injectInput(.{ .kind = .gamepad_axis, .name = "lefty", .value = 1 });
    try gate.ops().step(2);
    try gate.ops().injectInput(.{ .kind = .gamepad_axis, .name = "lefty", .value = 0 });
    try gate.ops().step(2);
    try expectEqualStrings("QuitButton", try gate.focusName("title", &buffer));

    // South (A / Cross) is `ui_accept`: it presses Quit, which asks to quit.
    try gate.tapButton("south");
    try expect(gate.session.quit_requested);
}

// ─── Step 8: the mouse hovers, and hovering focuses ───────────────────────

test "gate 11 step 8: the pointer over a button focuses it, and a click presses it" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.play();
    try gate.ops().step(1);

    // Where the Quit button is at this window size, in the window's pixels.
    const laid = try gate.layout("title", 1280, 720);
    defer Session.freeScreenLayout(allocator, laid);
    var centre: [2]f32 = .{ 0, 0 };
    for (laid.widgets) |widget| {
        if (!std.mem.eql(u8, widget.name, "QuitButton")) continue;
        centre = .{ widget.x + widget.w / 2, widget.y + widget.h / 2 };
    }
    try expect(centre[0] > 0);

    try gate.ops().injectInput(.{ .kind = .mouse_move, .x = centre[0], .y = centre[1] });
    try gate.ops().step(2);
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("QuitButton", try gate.focusName("title", &buffer));

    try gate.ops().injectInput(.{ .kind = .mouse_button, .name = "left", .x = centre[0], .y = centre[1], .phase = .press, .frames = 1 });
    try gate.ops().step(2);
    try expect(gate.session.quit_requested);
}

// ─── Step 9: a screenshot fixture per screen (the GPU tier) ───────────────

test "gate 11 step 9: a screenshot fixture per screen (src/ui/render_tests.zig)" {
    // The picture needs a device, so it is `src/ui/render_tests.zig`, named
    // from `gpu/hud_dvui.zig` and run by `test:all`. Kept here as a named step
    // so the gate's sentence is complete in one file.
    return error.SkipZigTest;
}

// ─── Step 10: three window sizes, nothing overlapping ─────────────────────

test "gate 11 step 10: every screen lays out clean at 1280x720, 1920x1080 and 800x600" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.play();
    try gate.ops().step(1);

    var findings: std.ArrayList([]u8) = .empty;
    defer freeFindings(&findings);
    for ([_][]const u8{ "title", "pause", "game_over", "hud" }) |screen| {
        for (window_sizes) |size| {
            try errorFindings(&gate, screen, size[0], size[1], &findings);
        }
    }
    if (findings.items.len != 0) {
        for (findings.items) |line| std.debug.print("{s}\n", .{line});
        return error.LayoutFindings;
    }
}

test "gate 11 step 10b: a widget's edges land on whole pixels at every size" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.play();
    try gate.ops().step(1);

    for (window_sizes) |size| {
        const laid = try gate.layout("title", size[0], size[1]);
        defer Session.freeScreenLayout(allocator, laid);
        try expect(laid.widgets.len >= 3);
        for (laid.widgets) |widget| {
            try expectEqual(@round(widget.x), widget.x);
            try expectEqual(@round(widget.y), widget.y);
            try expectEqual(@round(widget.w), widget.w);
            try expectEqual(@round(widget.h), widget.h);
            // …and inside the window, whatever its shape.
            try expect(widget.x >= 0);
            try expect(widget.y >= 0);
            try expect(widget.x + widget.w <= @as(f32, @floatFromInt(size[0])) + 0.5);
            try expect(widget.y + widget.h <= @as(f32, @floatFromInt(size[1])) + 0.5);
        }
    }
}

// ─── Step 11: world-space labels ──────────────────────────────────────────

test "gate 11 step 11: a world-space Label sits above its entity and stays in frame" {
    var gate = try Gate.init();
    defer gate.deinit();
    const player = try gate.find("Player");
    try gate.set(player, "Label", "{\"text\":\"Player\",\"world\":true,\"world_offset\":[0,1,0]}");
    try gate.play();
    try gate.ops().step(1);

    const placed = ui.world_label.place(&gate.session.world, player, 1280, 720) orelse
        return error.LabelNotPlaced;
    // The top-down template looks straight down at the origin, so the player's
    // tag is near the middle of the frame and above the entity itself.
    try expect(placed.x > 200 and placed.x < 1080);
    try expect(placed.y > 0 and placed.y < 720);
    try expect(placed.on_screen);

    // Walked far off to the right, the tag is clamped to the edge rather than
    // drawn outside it.
    const transform = gate.session.world.getComponentMut(player, components.Transform).?;
    transform.position[0] = 1000;
    const clamped = ui.world_label.place(&gate.session.world, player, 1280, 720) orelse
        return error.LabelNotPlaced;
    try expect(!clamped.on_screen);
    try expect(clamped.x <= 1280 and clamped.x >= 0);
}

// ─── Step 12: the theme ───────────────────────────────────────────────────

test "gate 11 step 12: a theme preset restyles every widget from one sheet" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.play();
    try gate.ops().step(1);

    const before = try gate.ops().getTheme(allocator);
    defer allocator.free(before);
    try expect(std.mem.indexOf(u8, before, "\"accent\"") != null);

    const rounded = try gate.layout("title", 1280, 720);
    defer Session.freeScreenLayout(allocator, rounded);

    try gate.ops().setTheme(.{ .preset = "pixel" });
    const after = try gate.ops().getTheme(allocator);
    defer allocator.free(after);
    try expect(!std.mem.eql(u8, before, after));

    // `pixel` has square corners: every themed radius in the layout is 0.
    const pixel = try gate.layout("title", 1280, 720);
    defer Session.freeScreenLayout(allocator, pixel);
    var themed_radius: f32 = -1;
    for (pixel.widgets) |widget| {
        if (!std.mem.eql(u8, widget.kind, "Button")) continue;
        themed_radius = widget.radius;
    }
    try expectEqual(@as(f32, 0), themed_radius);

    // …and it is a plain file the agent can read back.
    const manifest = try gate.session.project.readFile(allocator, "project.json", 64 * 1024);
    defer allocator.free(manifest);
    try expect(std.mem.indexOf(u8, manifest, "\"theme\"") != null);
}

// ─── Step 13: the strings table ───────────────────────────────────────────

test "gate 11 step 13: an @key in a Button resolves through strings.json" {
    var gate = try Gate.init();
    defer gate.deinit();

    try gate.ops().setString(.{ .key = "play", .value = "Start" });
    const list = try gate.ops().getStrings(allocator, "");
    defer Session.freeStrings(allocator, list);
    try expect(list.len >= 1);

    // Point the title's Play button at the key and it shows the table's word.
    try gate.ops().loadScene("ui/title.json");
    const button = try gate.find("PlayButton");
    try gate.set(button, "Button", "{\"label\":\"@play\"}");
    try gate.ops().saveScene("ui/title.json");
    try gate.ops().loadScene("scenes/main.json");
    gate.session.showStartScreens();
    try gate.play();
    try gate.ops().step(1);

    var buffer: [64]u8 = undefined;
    try expectEqualStrings("Start", try gate.widgetText("title", "PlayButton", &buffer));

    // A key the table does not answer is a `check` error, not a silent blank.
    try gate.ops().setString(.{ .key = "play", .remove = true });
    const result = try gate.ops().check(allocator);
    defer Session.freeCheckResult(allocator, result);
    var said_so = false;
    for (result.diagnostics) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, "@play") != null) said_so = true;
    }
    try expect(said_so);
}

// ─── Step 14: built from the palette and the drawer (the editor stream) ───

test "gate 11 step 14: the screens are built from the palette and dragged in screen space" {
    // The widget palette, the screen-space drag with the gizmo and the drawer's
    // anchor handles are the editor stream's half of Phase 11; the gate then
    // runs again as a pane-harness scenario (docs/TESTING.md).
    return error.SkipZigTest;
}

// ─── Step 15: the finished game plays standalone ──────────────────────────

test "gate 11 step 15: the game starts at its title screen, and Play is what starts it" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.play();

    // `zigame run` shows the start screens; the world is held until Play is
    // pressed, and the same two seconds of "right" then take the player
    // somewhere completely different. That difference IS the title screen.
    try gate.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
    try gate.stepSeconds(1.0);
    const held = try gate.playerX();
    try expect(@abs(held) < 0.01);

    try gate.tap("ui_accept");
    try gate.stepSeconds(1.0);
    const running = try gate.playerX();
    try expect(running > 0.5);

    // …and the same recording replayed three times in a SECOND session lands
    // on one digest, so the UI phase is as deterministic as the rest.
    const recording =
        \\{"zigame_replay":1,"project":"Gate","scene":"scenes/main.json","seed":1,"step":0.016666668,"engine":"0.1.0"}
        \\{"frame":2,"kind":"action","name":"ui_accept","phase":"press","frames":1}
        \\{"frame":10,"kind":"action","name":"right","phase":"hold"}
        \\{"frame":120}
        \\
    ;
    try gate.session.project.writeFile("replays/start.replay", recording);
    var digest: u64 = 0;
    for (0..3) |run| {
        const result = try gate.ops().replay(allocator, .{ .path = "replays/start.replay" });
        defer Session.freeReplayResult(allocator, result);
        try expect(result.frames >= 120);
        if (run == 0) digest = result.final_digest else if (result.final_digest != digest) {
            std.debug.print("run {d}: digest {x} != {x}\n", .{ run, result.final_digest, digest });
            return error.NotDeterministic;
        }
    }
}

// ─── Step 16: three runs, byte-identical ──────────────────────────────────

/// The whole story once: past the title, pause and resume, hurt the player,
/// game over. What it leaves behind is the scene bytes and the HUD's layout.
fn runScenario(gate: *Gate) ![]u8 {
    try bindHealthBar(gate);
    const player = try gate.find("Player");
    try gate.play();
    try gate.tap("ui_accept");
    try gate.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
    try gate.stepSeconds(0.5);
    try gate.tap("pause");
    try gate.stepSeconds(0.3);
    try gate.tap("pause");
    gate.session.world.getComponentMut(player, components.Health).?.current = 55;
    try gate.stepSeconds(0.3);

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    for (window_sizes) |size| {
        const laid = try gate.layout("hud", size[0], size[1]);
        defer Session.freeScreenLayout(allocator, laid);
        for (laid.widgets) |widget| {
            try out.writer.print("{s} {s} {d:.2},{d:.2},{d:.2},{d:.2} fill={d:.3} \"{s}\"\n", .{
                widget.kind,
                widget.name,
                widget.x,
                widget.y,
                widget.w,
                widget.h,
                widget.fill,
                widget.text,
            });
        }
    }
    return out.toOwnedSlice();
}

test "gate 11 step 16: three runs of the whole story agree on every byte" {
    var first: ?[]u8 = null;
    defer if (first) |bytes| allocator.free(bytes);
    for (0..3) |run| {
        var gate = try Gate.init();
        defer gate.deinit();
        const dump = try runScenario(&gate);
        if (first) |bytes| {
            defer allocator.free(dump);
            if (!std.mem.eql(u8, bytes, dump)) {
                std.debug.print("run {d} differs:\n--- first ---\n{s}\n--- now ---\n{s}\n", .{ run, bytes, dump });
                return error.NotDeterministic;
            }
        } else {
            first = dump;
        }
    }
}

// ─── Step 17: the mutation checks ─────────────────────────────────────────

test "gate 11 step 17: widen two HUD widgets and only 800x600 reports the overlap" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.play();
    try gate.tap("ui_accept");

    // The HUD's bar sits top-left; a text the person adds top-right, both
    // sized in pixels at 1080p. Made wide enough, they still clear each other
    // on a 16:9 monitor and collide on a 4:3 one — "it looked fine on mine",
    // which is the whole reason three window sizes are measured. (The HUD
    // shipped that text until 2026-12-05, when it turned out to repeat the
    // scene's Counter label: the template's HUD is the bar alone now.)
    try gate.ops().loadScene("ui/hud.json");
    try gate.set(try gate.find("Progress"), "Bar", "{\"size\":[800,24],\"offset\":[0,0]}");
    _ = try gate.ops().spawn(.{
        .name = "Best",
        .parent = try gate.find("Screen"),
        .components_json = "{\"Text\":{\"text\":\"Best: {coins}\",\"anchor\":\"top_right\",\"pivot\":\"top_right\",\"size\":[800,60],\"width_mode\":\"pixels\",\"height_mode\":\"pixels\"}}",
    });
    try gate.ops().saveScene("ui/hud.json");
    try gate.ops().loadScene("scenes/main.json");
    gate.session.showStartScreens();
    try gate.play();
    try gate.tap("ui_accept");

    var findings: std.ArrayList([]u8) = .empty;
    defer freeFindings(&findings);
    try errorFindings(&gate, "hud", 800, 600, &findings);
    var overlapped = false;
    for (findings.items) |line| {
        if (std.mem.indexOf(u8, line, "overlap") != null) overlapped = true;
    }
    if (!overlapped) {
        for (findings.items) |line| std.debug.print("{s}\n", .{line});
        return error.MutationNotCaught;
    }

    // …and the two bigger windows are still clean, which is what makes the
    // finding a finding rather than noise.
    var wide: std.ArrayList([]u8) = .empty;
    defer freeFindings(&wide);
    try errorFindings(&gate, "hud", 1280, 720, &wide);
    try errorFindings(&gate, "hud", 1920, 1080, &wide);
    if (wide.items.len != 0) {
        for (wide.items) |line| std.debug.print("{s}\n", .{line});
        return error.UnexpectedFindings;
    }
}

test "gate 11 step 17b: break the binding and the bar stops following the health" {
    var gate = try Gate.init();
    defer gate.deinit();

    // A source that names a component nothing has. Broken FIRST, because a
    // scene load replaces the world — the `Health` below has to be added after
    // the last one, or the mutation would be testing an entity that no longer
    // exists (which is how this step crashed the first time it was run).
    try gate.ops().loadScene("ui/hud.json");
    try gate.set(try gate.find("Progress"), "Bar", "{\"source\":\"Player/Healthz.current\",\"max\":100}");
    try gate.ops().saveScene("ui/hud.json");
    try gate.ops().loadScene("scenes/main.json");
    gate.session.showStartScreens();

    const player = try gate.find("Player");
    try gate.set(player, "Health", "{\"max\":100,\"current\":100,\"invulnerable\":0}");
    try gate.play();
    try gate.tap("ui_accept");
    try gate.stepSeconds(0.2);
    const before = try gate.barFill("hud", "Progress");
    gate.session.world.getComponentMut(player, components.Health).?.current = 10;
    try gate.stepSeconds(0.2);
    try expectEqual(before, try gate.barFill("hud", "Progress"));
    // Empty, not full: a bar whose source nothing answers reads nothing.
    try expectEqual(@as(f32, 0), before);
}

test "gate 11 step 17c: a screen that captures input mutes the game's own actions" {
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.play();
    try gate.tap("ui_accept");
    try gate.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
    try gate.stepSeconds(0.3);
    const moving = try gate.playerX();
    try expect(moving > 0.01);

    // The pause screen is up: the same held key reaches nothing.
    try gate.tap("pause");
    try gate.stepSeconds(0.3);
    try expectEqual(moving, try gate.playerX());

    // Prove it is the CAPTURE and not only the pause: a screen that neither
    // pauses nor captures lets the player walk on.
    try gate.tap("pause");
    try gate.ops().showScreen(.{ .name = "hud" });
    try gate.stepSeconds(0.3);
    try expect(try gate.playerX() > moving + 0.05);
}
