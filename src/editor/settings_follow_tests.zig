//! **A sheet that shows the project's settings never keeps a stale value**
//! (docs/PROJECT_FORMAT.md → "Hot reload").
//!
//! `/settings`, `/input` and the game-theme sheet read the project when they
//! open. A hand edit of `project.json` — or the agent's `set_*` op, or an
//! undo — while one is open used to leave it showing what the file said
//! before, and an Apply then wrote those stale values back over the edit.
//! Now every draft the person has not touched follows the file; one they are
//! editing stays theirs. Each test writes `project.json` the way an outsider
//! does (plain bytes), lets the session apply it (two watcher scans and the
//! frame's `pump`, which the editor's loop runs) and draws.
//!
//! Written before the fix (2026-10-13): the sheets kept the values they read
//! when they opened, and every test here failed on its first follow.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const harness_mod = @import("pane_test_harness.zig");
const preview_pane_mod = @import("preview_pane.zig");
const context_mod = @import("context.zig");
const physics_page = @import("physics_settings_page.zig");
const ops_mod = @import("../ops/ops.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Harness = harness_mod.Harness;
const SettingsSheet = @import("settings_sheet.zig").SettingsSheet;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The preview alone over a sandbox project, the way the other `/settings`
/// tests draw it.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    preview: preview_pane_mod.PreviewPane,
    ctx: context_mod.Context,
    harness: *Harness,

    fn init(harness: *Harness) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "sandbox3d", "Follow", .{ .git = false });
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

    fn deinit(self: *Fixture) void {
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

    fn settle(self: *Fixture, count: usize) !void {
        for (0..count) |_| {
            try self.harness.open();
            self.draw();
            try self.harness.close();
        }
    }

    fn click(self: *Fixture, tag: []const u8) !void {
        try @import("settings_pages_tests.zig").reachPage(self.harness, self, tag);
        try self.harness.open();
        errdefer if (self.harness.encoder != null) self.harness.close() catch {};
        try self.harness.moveToTag(tag);
        try self.harness.press();
        self.draw();
        try self.harness.close();
        try self.harness.open();
        try self.harness.release();
        self.draw();
        try self.harness.close();
        try self.settle(4);
    }

    fn type_(self: *Fixture, tag: []const u8, value: []const u8) !void {
        try self.click(tag);
        try self.harness.open();
        errdefer if (self.harness.encoder != null) self.harness.close() catch {};
        try self.harness.selectAll();
        self.draw();
        try self.harness.close();
        try self.harness.open();
        try self.harness.typeText(value);
        self.draw();
        try self.harness.close();
        try self.settle(3);
    }

    /// `project.json` with one top-level key replaced, written as a text
    /// editor would, then applied the way the editor's frame loop applies a
    /// change on disk: the watcher's two scans and the session's `pump`.
    fn editByHand(self: *Fixture, key: []const u8, value_json: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        const bytes = try self.session.project.readFile(scratch, "project.json", 1 << 20);
        var parsed = try std.json.parseFromSliceLeaky(std.json.Value, scratch, bytes, .{});
        try parsed.object.put(scratch, key, try std.json.parseFromSliceLeaky(std.json.Value, scratch, value_json, .{}));
        var out: std.Io.Writer.Allocating = .init(scratch);
        try std.json.Stringify.value(parsed, .{ .whitespace = .indent_2 }, &out.writer);
        try self.save(out.written());
    }

    /// The same with all of `project.json`.
    fn save(self: *Fixture, bytes: []const u8) !void {
        const path = try std.fs.path.join(allocator, &.{ self.root, "project.json" });
        defer allocator.free(path);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
        const watcher = self.session.watcher.?;
        watcher.scanOnce();
        watcher.scanOnce();
        _ = self.session.pump();
    }

    fn windowTitle(self: *Fixture) []const u8 {
        return std.mem.sliceTo(&self.preview.settings_sheet.window_page.title, 0);
    }

    fn gravityY(self: *Fixture) []const u8 {
        return std.mem.sliceTo(&self.preview.settings_sheet.physics_page.gravity[1], 0);
    }
};

fn openHarness() !Harness {
    var harness = try harness_mod.openShared(allocator, 1280, 900);
    harness.scale = 1;
    harness.fixed_clock = true;
    return harness;
}

test "an open /settings follows a hand edit of project.json, and keeps the draft being edited" {
    var harness = try openHarness();
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);
    fixture.preview.openSettings();
    try fixture.settle(4);
    try expect(!std.mem.eql(u8, "Edited by hand", fixture.windowTitle()));

    try fixture.editByHand("window", "{\"title\":\"Edited by hand\",\"width\":800,\"height\":600}");
    try fixture.editByHand("gravity", "[0,-3,0]");
    try fixture.settle(2);
    try expectEqualStrings("Edited by hand", fixture.windowTitle());
    try expectEqualStrings("800", std.mem.sliceTo(&fixture.preview.settings_sheet.window_page.width, 0));
    try expectEqualStrings("-3", fixture.gravityY());

    // The person starts editing gravity on the Physics tab and has not
    // applied it when the file changes again: their draft stays, the window
    // (untouched) follows.
    try fixture.click("settings.physics-tab");
    try fixture.type_(physics_page.gravity_tags[1], "-5");
    try expectEqualStrings("-5", fixture.gravityY());
    try fixture.editByHand("window", "{\"title\":\"Second edit\",\"width\":800,\"height\":600}");
    try fixture.editByHand("gravity", "[0,-7,0]");
    try fixture.settle(2);
    try expectEqualStrings("-5", fixture.gravityY());
    try expectEqualStrings("Second edit", fixture.windowTitle());
}

/// What `page` says is wrong, or its rows do.
fn problemOf(page: anytype) []const u8 {
    const Draft = @TypeOf(page.*);
    if (@hasField(Draft, "keys")) if (page.keys.problem.len > 0) return page.keys.problem;
    return if (@hasField(Draft, "problem")) page.problem else "";
}

test "a page opened while project.json is broken has its settings once the file is mended, as it was or changed" {
    var harness = try openHarness();
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);
    const good = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(good);
    const renamed = try std.mem.replaceOwned(u8, allocator, good, "\"Follow\"", "\"Mended\"");
    defer allocator.free(renamed);
    try expect(!std.mem.eql(u8, good, renamed));
    const sheet = &fixture.preview.settings_sheet;
    const pages = comptime std.meta.fieldNames(SettingsSheet.Baselines);
    var wrong: usize = 0;
    for ([_][]const u8{ good, renamed }) |mended| {
        try fixture.save(good[0 .. good.len / 2]);
        fixture.preview.openSettings();
        try fixture.settle(4);
        var unread: usize = 0;
        inline for (pages) |name| {
            if (problemOf(&@field(sheet, name)).len > 0) unread += 1;
        }
        // Not every page asks the file itself.
        try expect(unread > 3);
        try expect(!sheet.rendering_page.read_ok and !sheet.metadata_page.read_ok);
        // What somebody does there meanwhile is no draft: the page has no values yet.
        sheet.rendering_page.keys.set(.scene_size, "50");

        try fixture.save(mended);
        try fixture.settle(2);
        inline for (pages) |name| {
            const said = problemOf(&@field(sheet, name));
            if (said.len > 0) {
                std.debug.print("{s} still says \"{s}\"\n", .{ name, said });
                wrong += 1;
            }
        }
        try expect(sheet.rendering_page.read_ok and sheet.metadata_page.read_ok);
        try expectEqualStrings("100", sheet.rendering_page.keys.text(.scene_size));
        try expectEqual(@as(usize, 0), sheet.changedPages().count());
    }
    try expectEqual(@as(usize, 0), wrong);
}

test "an open /input re-reads the map when project.json's input changes on disk" {
    var harness = try openHarness();
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);
    fixture.preview.openInput("");
    try fixture.settle(4);
    for (fixture.preview.input.slice()) |row| try expect(!std.mem.eql(u8, row.name(), "dash"));

    try fixture.editByHand("input", "{\"dash\":{\"keys\":[\"LShift\"]},\"jump\":{\"keys\":[\"Space\"]}}");
    try fixture.settle(2);
    var found = false;
    for (fixture.preview.input.slice()) |row| {
        if (std.mem.eql(u8, row.name(), "dash")) found = true;
    }
    try expect(found);
}

test "the game-theme sheet follows a hand edit of the theme, and keeps a field being edited" {
    var harness = try openHarness();
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);
    fixture.preview.openTheme();
    try fixture.settle(4);
    const sheet = &fixture.preview.theme_sheet;
    try expectEqualStrings("sans", std.mem.sliceTo(&sheet.values[0], 0));

    try fixture.editByHand("theme", "{\"font\":\"mono\"}");
    try fixture.settle(2);
    try expectEqualStrings("mono", std.mem.sliceTo(&sheet.values[0], 0));

    // The accent (field 4) is being edited; the font follows the next edit,
    // the accent keeps what the person typed.
    try fixture.type_("theme.field.accent", "#00ff00ff");
    try fixture.editByHand("theme", "{\"font\":\"sans\",\"accent\":\"#ff0000ff\"}");
    try fixture.settle(2);
    try expectEqualStrings("sans", std.mem.sliceTo(&sheet.values[0], 0));
    try expectEqualStrings("#00ff00ff", std.mem.sliceTo(&sheet.values[4], 0));
}

test "a page that follows the file stays scrolled where the person left it" {
    // Found by `settings_rendering_compact@1.75` while this was written: the
    // pages' `show` resets their scroll, so following the person's OWN Apply
    // threw the Rendering page back to its top. A followed page takes the
    // file's values and keeps how it is viewed.
    var harness = try openHarness();
    defer harness.deinit();
    harness.scale = 1.75;
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);
    fixture.preview.openSettings();
    try fixture.settle(4);
    try fixture.click("settings.rendering-tab");
    try fixture.editByHand("rendering", "{\"post_process\":{\"exposure\":1.5}}");
    try fixture.settle(2);
    const page = &fixture.preview.settings_sheet.rendering_page;
    for (0..5) |_| {
        const viewport = harness.window().tags.get("rendering.viewport") orelse return error.TagNotFound;
        try harness.open();
        errdefer if (harness.encoder != null) harness.close() catch {};
        try harness.moveTo(viewport.rect.center().x, viewport.rect.center().y);
        try harness.wheel(-160);
        fixture.draw();
        try harness.close();
        try fixture.settle(3);
    }
    const scrolled = page.scroll.viewport.y;
    try expect(scrolled > 0);

    try fixture.editByHand("rendering", "{\"post_process\":{\"exposure\":2.5}}");
    try fixture.settle(2);
    try expectEqualStrings("2.5", std.mem.sliceTo(&page.values[0], 0));
    try expectEqual(scrolled, page.scroll.viewport.y);
}
