//! **The Environment card's Noon / Sunset / Night row**, pressed with a real
//! mouse in a real dvui frame at 100 % and 175 %: the click reaches the
//! `set_environment` op, the sky and the sun change together, the drawer
//! writes one caption that becomes one `edit:` checkpoint in git, a click
//! while playing is written into the play-mode edit log, and the row passes
//! the layout lint.
//!
//! With the row switched off, all four fail (three with `error.TagNotFound`
//! on the preset they press) — the fail-first run.
const std = @import("std");
const dvui = @import("dvui");
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const environment_card = @import("environment_card.zig");
const preview_pane = @import("preview_pane.zig");
const context_mod = @import("context.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const presets = @import("../environment/presets.zig");
const fixtures = @import("input_sheet_tests.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = context_mod.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn hasGit() bool {
    const result = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

/// The sandbox (which opens under a noon sky), a session over it, and the
/// drawer with its `Environment` entity selected.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    drawer: inspect_drawer.InspectDrawer = .{},
    pending: preview_pane.PendingCheckpoint = .{},
    ctx: context_mod.Context,
    now: f64 = 1.0,

    fn init(git: bool) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "sandbox3d", "proj", .{ .git = git });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .ctx = .{
                .window = undefined,
                .now = 1,
                .dt = 1.0 / 60.0,
                .settle_pass = true,
                .text_input_active = false,
                .fps = 60,
                .frame_ms = 16,
            },
        };
    }

    fn deinit(self: *Fixture) void {
        self.drawer.deinit(allocator);
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn select(self: *Fixture, entity: Entity) void {
        self.drawer.state.select(entity);
        self.drawer.state.open = true;
        self.drawer.reveal = 1;
    }

    fn environment(self: *Fixture) *const components.Environment {
        return components.environment_mod.active(&self.session.world).?;
    }

    fn sun(self: *Fixture) *const components.LightComponent {
        return self.session.world.getComponent(presets.firstDirectional(&self.session.world).?, components.LightComponent).?;
    }

    /// What `PreviewPane.draw` does with a drawer edit, minus the GPU.
    fn drainEdit(self: *Fixture) void {
        if (self.drawer.takeEdit()) |edit| self.pending.add(edit.caption, edit.key, self.now);
    }

    fn flush(self: *Fixture) void {
        var buffer: [preview_pane.PendingCheckpoint.caption_bytes]u8 = undefined;
        const caption = self.pending.take(&buffer) orelse return;
        preview_pane.commitDirectEdit(self.session, allocator, caption);
    }

    /// HEAD's subject (caller frees).
    fn headSubject(self: *Fixture) ![]u8 {
        const result = try std.process.run(allocator, std.testing.io, .{
            .argv = &.{ "git", "log", "-1", "--format=%s" },
            .cwd = .{ .path = self.root },
        });
        defer allocator.free(result.stderr);
        defer allocator.free(result.stdout);
        return allocator.dupe(u8, std.mem.trim(u8, result.stdout, " \r\n"));
    }
};

/// The drawer alone in the window.
const Body = struct {
    fixture: *Fixture,

    pub fn draw(self: *Body) void {
        var area = dvui.overlay(@src(), .{ .expand = .both });
        const viewport = dvui.windowRectScale().rectFromPhysical(area.data().contentRectScale().r);
        self.fixture.drawer.draw(&self.fixture.ctx, self.fixture.session, viewport, .{ .backdrop = null });
        area.deinit();
        self.fixture.drainEdit();
    }
};

/// A tagged widget's rect, from one frame (`dvui.tagGet` answers only inside one).
fn tagRect(harness: *harness_mod.Harness, body: *Body, name: []const u8) !?dvui.Rect.Physical {
    try harness.open();
    body.draw();
    const found = dvui.tagGet(name);
    try harness.close();
    const tagged = found orelse return null;
    if (!tagged.visible) return null;
    return tagged.rect;
}

/// Press the preset button tagged `name` in the middle, with a real mouse.
fn press(harness: *harness_mod.Harness, body: *Body, name: []const u8) !void {
    const rect = (try tagRect(harness, body, name)) orelse return error.TagNotFound;
    try harness.clickAt(body, rect.x + rect.w / 2, rect.y + rect.h / 2);
}

fn environmentEntity(fixture: *Fixture) Entity {
    return components.environment_mod.owner(&fixture.session.world).?;
}

test "the Environment card leads with Noon, Sunset and Night; a card of anything else has none" {
    var harness = try harness_mod.openShared(allocator, 420, 900);
    defer harness.deinit();
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    var body = Body{ .fixture = &fixture };

    fixture.select(environmentEntity(&fixture));
    try harness.settle(&body, 6);
    for (environment_card.tags) |tag| try expect((try tagRect(&harness, &body, tag)) != null);
    try expectEqual(@as(usize, 0), try ownFindings(&harness, &body, "1.00"));

    // The Camera's cards have no such row.
    fixture.select(0);
    try harness.settle(&body, 6);
    for (environment_card.tags) |tag| try expect((try tagRect(&harness, &body, tag)) == null);
}

test "a click on Sunset sets the sky and the sun together and is one edit: checkpoint" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 420, 900);
    defer harness.deinit();
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    var body = Body{ .fixture = &fixture };
    fixture.select(environmentEntity(&fixture));
    try harness.settle(&body, 6);

    try press(&harness, &body, environment_card.tags[1]);
    const sunset = presets.values(.sunset);
    try expectEqual(sunset.horizon, fixture.environment().horizon_color);
    try expectEqual(sunset.sun_intensity, fixture.sun().intensity);

    fixture.now += 5;
    fixture.flush();
    const subject = try fixture.headSubject();
    defer allocator.free(subject);
    try expectEqualStrings("edit: Set the sky to sunset", subject);
    // The scene file on disk says what the click did.
    const bytes = try fixture.session.project.readFile(allocator, fixture.session.project.defaultScenePath(), 1 << 20);
    defer allocator.free(bytes);
    try expect(std.mem.indexOf(u8, bytes, "\"horizon_color\": [1, 0.45, 0.18, 1]") != null);
}

test "at 175 %, Night lands, and the row passes the layout lint" {
    var harness = try harness_mod.openShared(allocator, 420 * 7 / 4, 900 * 7 / 4);
    defer harness.deinit();
    harness.scale = 1.75;
    harness.fixed_clock = true;
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    var body = Body{ .fixture = &fixture };
    fixture.select(environmentEntity(&fixture));
    try harness.settle(&body, 12);

    try press(&harness, &body, environment_card.tags[2]);
    try expectEqual(presets.values(.night).zenith, fixture.environment().zenith_color);
    try expectEqual(presets.values(.night).sun_intensity, fixture.sun().intensity);

    // Linted (no finding in the drawer's own files) and compared with the
    // fixture a look change is reviewed against.
    try fixtures.blessTagged(&harness, &body, "drawer_environment@1.75", inspect_drawer.glass_tag, 0, &(inspect_drawer.source_files ++ [_][]const u8{"environment_card.zig"}), 0);
}

/// Where the first visible widget whose text starts with `text` is, or null.
fn findText(harness: *harness_mod.Harness, body: *Body, text: []const u8) !?ui_lint.Rect {
    var dump = try ui_dump.captureUi(allocator, harness, body, .{ .pane = .drawer, .scale = harness.scale });
    defer dump.deinit();
    for (dump.frame.widgets) |widget| {
        if (widget.visible and std.mem.startsWith(u8, widget.text, text)) return widget.physical;
    }
    return null;
}

/// The card's shadow fields that came after 1.0.0, in the card's order.
const shadow_rows = [_][]const u8{ "shadow_memory", "shadow_lights", "contact_shadows" };

test "the Environment card has a row for each shadow setting, and its help on the name" {
    var harness = try harness_mod.openShared(allocator, 420, 900);
    defer harness.deinit();
    harness.fixed_clock = true;
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    var body = Body{ .fixture = &fixture };
    fixture.select(environmentEntity(&fixture));
    try harness.settle(&body, 6);

    for (shadow_rows) |name| {
        const row = components.environment_mod.meta.field(name).?;
        // Down the card until the whole name shows, the wheel left of the fields:
        // a text field would take it.
        const label = for (0..60) |_| {
            const panel = fixture.drawer.panelMeasure().viewport;
            if (try findText(&harness, &body, row.display_name)) |rect| if (rect.y >= panel.y and rect.y + rect.h < panel.y + panel.h) break rect;
            try harness.open();
            try harness.moveTo(panel.x + panel.w * 0.15, panel.y + panel.h * 0.5);
            try harness.wheel(-60);
            body.draw();
            try harness.close();
            try harness.settle(&body, 6);
        } else {
            std.debug.print("no row says \"{s}\"\n", .{row.display_name});
            return error.NoSuchRow;
        };
        try harness.open();
        try harness.moveTo(label.x + label.w / 2, label.y + label.h / 2);
        body.draw();
        try harness.close();
        try harness.settle(&body, 60);
        if (try findText(&harness, &body, row.tooltip) == null) {
            std.debug.print("resting on \"{s}\" shows no help\n", .{row.display_name});
            return error.NoHelp;
        }
        try expectEqual(@as(usize, 0), try ownFindings(&harness, &body, "1.00"));
    }
}

/// Layout-lint findings in the drawer's own files (the card and the grid).
fn ownFindings(harness: *harness_mod.Harness, body: *Body, scale: []const u8) !usize {
    var result = try harness.lintUi(body, allocator);
    defer result.dump.deinit();
    defer result.findings.deinit();
    var ours: usize = 0;
    for (result.findings.items) |finding| {
        if (!inspect_drawer.isOwnSource(finding.src_file) and !std.mem.endsWith(u8, finding.src_file, "environment_card.zig")) continue;
        std.debug.print("environment card @{s}: {s}:{d}: {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        ours += 1;
    }
    return ours;
}

test "a preset clicked while playing goes into the play-mode edit log for Keep" {
    var harness = try harness_mod.openShared(allocator, 420, 900);
    defer harness.deinit();
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    var body = Body{ .fixture = &fixture };
    fixture.select(environmentEntity(&fixture));
    try harness.settle(&body, 6);

    try fixture.session.ops().setPlayState(.playing);
    try press(&harness, &body, environment_card.tags[1]);
    // The Environment, and the Sun's Transform and Light.
    try expectEqual(@as(usize, 3), fixture.session.play_changes.count());
    try expectEqual(presets.values(.sunset).sun_intensity, fixture.sun().intensity);
}
