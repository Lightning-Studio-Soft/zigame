//! **The drawer lists package behaviours beside the project's** ("Shared behaviours"): the Add-component list ends in a Scripts
//! group — the project's own `scripts/*.lua` first, then every package's —
//! and picking one adds a `Script` that names the file, as one `edit:`
//! checkpoint. Real mouse and real frames through the pane harness, at 1.0
//! and 1.75, and the lint over the drawer stays clean.
const std = @import("std");
const dvui = @import("dvui");
const harness_mod = @import("pane_test_harness.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const preview_pane = @import("preview_pane.zig");
const context_mod = @import("context.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = context_mod.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const window_width: f32 = 420;
/// Tall enough that the whole Add-component list fits: its Scripts group is the
/// last, and a floating menu taller than the window cannot be wheeled past the
/// window's bottom edge in a headless frame.
const window_height: f32 = 2000;

/// The platformer (whose coins and score are `coins`', its camera `camera`'s) with
/// one behaviour of the project's own, the drawer open on its Ground.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    drawer: inspect_drawer.InspectDrawer = .{},
    pending: preview_pane.PendingCheckpoint = .{},
    ctx: context_mod.Context,
    now: f64 = 1.0,
    ground: Entity = 0,

    fn init(git: bool) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "platformer", "proj", .{ .git = git });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        try session.project.writeFile("scripts/lamp.lua", "function on_update(self, dt) end\n");
        var fixture: Fixture = .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .ctx = .{ .window = undefined, .now = 1, .dt = 1.0 / 60.0, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },
        };
        fixture.ground = session.findEntityByName("Ground") orelse return error.NoGround;
        fixture.drawer.state.selectAndOpen(fixture.ground);
        fixture.drawer.reveal = 1;
        if (git) preview_pane.commitDirectEdit(session, allocator, "a behaviour of the project's own");
        return fixture;
    }

    fn deinit(self: *Fixture) void {
        self.drawer.deinit(allocator);
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// What `PreviewPane.draw` does with a drawer edit, minus the GPU.
    fn drainEdit(self: *Fixture) void {
        if (self.drawer.takeEdit()) |edit| self.pending.add(edit.caption, edit.key, self.now);
    }

    /// Commit the pending burst, as the pane does once it goes quiet.
    fn flush(self: *Fixture) void {
        var buffer: [preview_pane.PendingCheckpoint.caption_bytes]u8 = undefined;
        const caption = self.pending.take(&buffer) orelse return;
        preview_pane.commitDirectEdit(self.session, allocator, caption);
    }

    fn headSubject(self: *Fixture) ![]u8 {
        const result = try std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "log", "-1", "--format=%s" }, .cwd = .{ .path = self.root } });
        defer allocator.free(result.stderr);
        defer allocator.free(result.stdout);
        return allocator.dupe(u8, std.mem.trim(u8, result.stdout, " \r\n"));
    }
};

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

fn openHarness(scale: f32) !harness_mod.Harness {
    var harness = try harness_mod.openShared(allocator, @intFromFloat(@round(window_width * scale)), @intFromFloat(@round(window_height * scale)));
    harness.scale = scale;
    return harness;
}

fn clickTag(harness: *harness_mod.Harness, body: *Body, name: []const u8) !void {
    try harness.open();
    body.draw();
    const found = dvui.tagGet(name);
    try harness.close();
    const tagged = found orelse return error.TagNotFound;
    try expect(tagged.visible);
    try harness.clickAt(body, tagged.rect.x + tagged.rect.w / 2, tagged.rect.y + tagged.rect.h / 2);
}

/// Wheel the open menu until the entry tagged `wanted` is on screen — what a
/// person does with a long list. The mouse sits over the middle one of the
/// entries that are visible, and the wheel turns down. (The LAST visible one
/// can be half under the window's bottom edge: at 1.75 the 13 px list put its
/// centre at 3505 in a 3500 px window, and no wheel reached the menu.)
fn scrollMenuTo(harness: *harness_mod.Harness, body: *Body, wanted: []const u8, entries: usize) !void {
    // Visible is not enough: an entry at the menu's edge is visible while
    // clipped, and a click at its centre lands outside the menu (the Scripts
    // group sits at the end of a list that grew to 83 entries with the
    // showcase phases' components). Keep wheeling until the entry stops
    // moving — the menu is at its end — once it is on screen.
    var last_y: ?f32 = null;
    // A turn of the wheel can be less than one entry, so how many turns there are goes by the list.
    for (0..entries * 4) |_| {
        try harness.open();
        body.draw();
        const found = dvui.tagGet(wanted);
        var first_visible: ?usize = null;
        var last_visible: usize = 0;
        for (inspect_drawer.item_tags[0..entries], 0..) |tag, index| {
            const item = dvui.tagGet(tag) orelse continue;
            if (!item.visible) continue;
            if (first_visible == null) first_visible = index;
            last_visible = index;
        }
        var over: ?dvui.Rect.Physical = null;
        if (first_visible) |first| {
            // A heading between them carries no tag: step down to the next entry that does.
            for (inspect_drawer.item_tags[(first + last_visible) / 2 .. last_visible + 1]) |tag| {
                const item = dvui.tagGet(tag) orelse continue;
                if (!item.visible) continue;
                over = item.rect;
                break;
            }
        }
        try harness.close();
        if (found) |item| if (item.visible) {
            if (last_y) |previous| if (previous == item.rect.y) return;
            last_y = item.rect.y;
        };
        const rect = over orelse return error.MenuNotOpen;
        try harness.open();
        try harness.moveTo(rect.x + rect.w / 2, rect.y + rect.h / 2);
        try harness.wheel(-20);
        body.draw();
        try harness.close();
    }
    return error.EntryNeverOnScreen;
}

fn indexOf(drawer: *const inspect_drawer.InspectDrawer, count: usize, label: []const u8) ?usize {
    for (drawer.add_names[0..count], 0..) |name, index| {
        if (std.mem.eql(u8, name, label)) return index;
    }
    return null;
}

test "the Add-component list ends in the project's behaviours and then each package's" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    const count = fixture.drawer.fillAddChoicesForTest(fixture.session, fixture.ground);
    const heading = indexOf(&fixture.drawer, count, inspect_drawer.scripts_group_title) orelse return error.NoScriptsGroup;
    try expect(fixture.drawer.add_headings[heading]);
    // The project's own, then the package's, each named by its file and where it is from.
    try expectEqualStrings("lamp.lua", fixture.drawer.add_names[heading + 1]);
    const coin = indexOf(&fixture.drawer, count, "coin.lua \u{00B7} coins") orelse return error.PackageBehaviourNotListed;
    try expect(coin > heading + 1);
    try expectEqualStrings("packages/coins/scripts/coin.lua", fixture.drawer.add_tooltips[coin]);
    try expect(indexOf(&fixture.drawer, count, "camera.lua \u{00B7} camera") != null);
    try expect(indexOf(&fixture.drawer, count, "score.lua \u{00B7} coins") != null);
    // Every entry is within the tagged items a real mouse can reach.
    try expect(count <= inspect_drawer.max_tagged_items);

    // A package added later is listed on the next read, without a restart.
    var added = try fixture.session.ops().addPackage(allocator, .{ .url = "zigame:pickups" });
    defer added.deinit();
    const after = fixture.drawer.fillAddChoicesForTest(fixture.session, fixture.ground);
    try expect(indexOf(&fixture.drawer, after, "pickup.lua \u{00B7} pickups") != null);

    // An entity that has a Script already is offered none (one Script each).
    const camera = fixture.session.findEntityByName("Camera") orelse return error.NoCamera;
    const for_camera = fixture.drawer.fillAddChoicesForTest(fixture.session, camera);
    try expect(indexOf(&fixture.drawer, for_camera, inspect_drawer.scripts_group_title) == null);
}

test "picking a package's behaviour adds a Script naming its file, as one edit: checkpoint" {
    const probe = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return error.SkipZigTest;
    allocator.free(probe.stdout);
    allocator.free(probe.stderr);
    for ([_]f32{ 1.0, 1.75 }) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var fixture = try Fixture.init(true);
        defer fixture.deinit();
        var body = Body{ .fixture = &fixture };
        try harness.settle(&body, 6);

        const count = fixture.drawer.fillAddChoicesForTest(fixture.session, fixture.ground);
        const coin = indexOf(&fixture.drawer, count, "coin.lua \u{00B7} coins") orelse return error.PackageBehaviourNotListed;
        try clickTag(&harness, &body, inspect_drawer.add_component_tag);
        try harness.settle(&body, 2);
        // The Scripts group is the list's last: wheel down to it, as a person would.
        try scrollMenuTo(&harness, &body, inspect_drawer.item_tags[coin], count);
        try clickTag(&harness, &body, inspect_drawer.item_tags[coin]);
        try harness.settle(&body, 2);

        const script = fixture.session.world.getComponent(fixture.ground, components.ScriptComponent) orelse return error.NoScriptAdded;
        try expectEqualStrings("packages/coins/scripts/coin.lua", script.getPath());
        // One checkpoint, and its caption names the behaviour, not "Script".
        fixture.flush();
        const subject = try fixture.headSubject();
        defer allocator.free(subject);
        try expectEqualStrings("edit: Added packages/coins/scripts/coin.lua to Ground", subject);

        // The lint over the drawer finds nothing of this file's.
        var measured = try harness.lintUi(&body, allocator);
        defer measured.findings.deinit();
        defer measured.dump.deinit();
        for (measured.findings.items) |finding| {
            if (!inspect_drawer.isOwnSource(finding.src_file)) continue;
            std.debug.print("scale {d}: {s}:{d}: {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            return error.LintFinding;
        }
    }
}

test "picking a behaviour whose file name holds a quote adds a Script naming that file" {
    // The fields were `{"path":"<path>"}` with the path between bare quotes,
    // not JSON for this name. Windows takes no quote in a file name.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var harness = try openHarness(1.0);
    defer harness.deinit();
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    try fixture.session.project.writeFile("scripts/say \"hi\".lua", "function on_update(self, dt) end\n");
    var body = Body{ .fixture = &fixture };
    try harness.settle(&body, 6);

    const count = fixture.drawer.fillAddChoicesForTest(fixture.session, fixture.ground);
    const quoted = indexOf(&fixture.drawer, count, "say \"hi\".lua") orelse return error.BehaviourNotListed;
    try clickTag(&harness, &body, inspect_drawer.add_component_tag);
    try harness.settle(&body, 2);
    try scrollMenuTo(&harness, &body, inspect_drawer.item_tags[quoted], count);
    try clickTag(&harness, &body, inspect_drawer.item_tags[quoted]);
    try harness.settle(&body, 2);
    const script = fixture.session.world.getComponent(fixture.ground, components.ScriptComponent) orelse return error.NoScriptAdded;
    try expectEqualStrings("scripts/say \"hi\".lua", script.getPath());
}

test "every behaviour the engine carries shows its whole path in the editor's own drawer, at 1.0 and 1.75" {
    // `zigame ui lint` of a platformer with a coin selected said, at 1.0:
    // clipped: TextEntry shows "packages/coins/scripts/coin.lua",
    // which needs 257.00 px of width in a 248.00 px box. This is the editor's
    // real layout (`ui_dump.Run`, the size `zigame ui lint` measures), with one
    // entity per carried behaviour holding only its Script, so the card is on
    // screen under the name.
    const ui_dump = @import("ui_dump.zig");
    const packages = @import("../packages/packages.zig");
    for (packages.builtin.all) |package| {
        for ([_]f32{ 1.0, 1.75 }) |scale| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const length = try tmp.dir.realPath(std.testing.io, &buffer);
            const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
            defer allocator.free(root);
            var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
            project.deinit();
            const session = try Session.open(allocator, std.testing.io, root);
            defer session.deinit();
            try session.loadDefaultScene();
            var added = try session.ops().addPackage(allocator, .{ .url = packages.builtin.urlOf(&package) });
            defer added.deinit();

            var run = ui_dump.Run.open(allocator, session, .drawer, scale, .rest) catch |err| switch (err) {
                error.SkipZigTest => return error.SkipZigTest,
                else => return err,
            };
            defer run.deinit();
            for (added.scripts) |path| {
                const entity = try session.world.createEntity();
                var script: components.ScriptComponent = .{};
                script.setPath(path);
                try session.world.setComponent(entity, components.ScriptComponent, script);
                run.scene.preview.drawer.state.selectAndOpen(entity);
                run.scene.preview.drawer.reveal = 1;
                try run.settle(ui_dump.Run.settle_frames);
                var dump = try run.capture(allocator);
                defer dump.deinit();
                var findings = try dump.lint(allocator, .{});
                defer findings.deinit();
                var shown = false;
                for (dump.frame.widgets) |widget| {
                    if (widget.visible and std.mem.eql(u8, widget.text, path)) shown = true;
                }
                try expect(shown);
                for (findings.items) |finding| {
                    if (!inspect_drawer.isOwnSource(finding.src_file)) continue;
                    std.debug.print("{s} at {d}: {s}:{d}: {s}: {s}\n", .{ path, scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
                    return error.LintFinding;
                }
                session.world.destroyEntity(entity);
            }
        }
    }
}

test "a script's last declared field is drawn, as many as a script may declare" {
    // Run 6: the drawer drew a Script's first eight declared fields and no
    // more, so a controller's other tunables stayed Lua constants.
    const script_fields = @import("../scripting/script_fields.zig");
    var harness = try openHarness(1.0);
    defer harness.deinit();
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    var source: std.Io.Writer.Allocating = .init(allocator);
    defer source.deinit();
    try source.writer.writeAll("zigame.fields {\n");
    for (0..script_fields.max_fields) |index| try source.writer.print("  n{d:0>3} = {d},\n", .{ index, index });
    try source.writer.writeAll("}\n");
    try fixture.session.project.writeFile("scripts/many.lua", source.written());
    var script: components.ScriptComponent = .{};
    script.setPath("scripts/many.lua");
    try fixture.session.world.setComponent(fixture.ground, components.ScriptComponent, script);

    // The last alphabetically, the one a short drawer never reaches.
    var last: [8]u8 = undefined;
    fixture.drawer.tag_field = .{ .component = "Script", .field = try std.fmt.bufPrint(&last, "n{d:0>3}", .{script_fields.max_fields - 1}) };
    var body = Body{ .fixture = &fixture };
    try harness.settle(&body, 6);
    try expect(harness.window().tags.get(inspect_drawer.scalar_field_tag) != null);
}
