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

    /// `project.json` as it is on the disk.
    fn manifest(self: *Fixture, arena: std.mem.Allocator) !std.json.Value {
        const bytes = try self.session.project.readFile(arena, "project.json", 1 << 20);
        return std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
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

test "Apply writes what was changed on the page: what a hand wrote meanwhile stays, and nothing else gets into the file" {
    const Case = struct { tab: []const u8, field: []const u8, typed: []const u8, apply: []const u8, key: []const u8, before: []const u8, by_hand: []const u8, after: []const u8 };
    const cases = [_]Case{
        .{
            .tab = "settings.window-tab",
            .field = "settings.window.title",
            .typed = "Two",
            .apply = "settings.window.apply",
            .key = "window",
            .before = "{\"title\":\"One\",\"width\":800}",
            .by_hand = "{\"title\":\"One\",\"width\":1024}",
            .after = "{\"title\":\"Two\",\"width\":1024}",
        },
        .{
            .tab = "settings.physics-tab",
            .field = physics_page.gravity_tags[1],
            .typed = "-5",
            .apply = "physics.apply",
            .key = "collision",
            .before = "{\"layers\":[\"default\",\"player\"]}",
            .by_hand = "{\"layers\":[\"default\",\"player\",\"wall\"]}",
            .after = "{\"layers\":[\"default\",\"player\",\"wall\"]}",
        },
        .{
            .tab = "settings.metadata.open",
            .field = "metadata.author",
            .typed = "Moon Studio",
            .apply = "metadata.apply",
            .key = "version",
            .before = "\"1.0.0\"",
            .by_hand = "\"2.0.0\"",
            .after = "\"2.0.0\"",
        },
        .{
            .tab = "settings.audio-tab",
            .field = "audio.gain.0",
            .typed = "0.5",
            .apply = "audio.apply",
            .key = "audio",
            .before = "{\"buses\":{\"music\":0.75}}",
            .by_hand = "{\"buses\":{\"music\":0.25}}",
            .after = "{\"buses\":{\"music\":0.25,\"master\":0.5}}",
        },
        .{
            .tab = "settings.snap.open",
            .field = "snap.grid",
            .typed = "0.25",
            .apply = "snap.apply",
            .key = "editor",
            .before = "{\"snap\":{\"angle_degrees\":30}}",
            .by_hand = "{\"snap\":{\"angle_degrees\":45}}",
            .after = "{\"snap\":{\"angle_degrees\":45,\"grid\":0.25}}",
        },
    };
    var harness = try openHarness();
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);
    for (cases) |case| try fixture.editByHand(case.key, case.before);
    fixture.preview.openSettings();
    try fixture.settle(4);
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (cases) |case| {
        try fixture.click(case.tab);
        try fixture.type_(case.field, case.typed);
        const keys_before = (try fixture.manifest(arena)).object.count();
        try fixture.editByHand(case.key, case.by_hand);
        try fixture.settle(2);
        try fixture.click(case.apply);
        const written = try fixture.manifest(arena);
        const wanted = try std.json.parseFromSliceLeaky(std.json.Value, arena, case.after, .{});
        if (!sameJson(written.object.get(case.key).?, wanted)) {
            std.debug.print("{s}: {f}\n", .{ case.key, std.json.fmt(written, .{ .whitespace = .indent_2 }) });
            return error.WroteMore;
        }
        // The key that was typed in, if it is another one: `gravity`, `author`.
        try expect(written.object.count() <= keys_before + 1);
        try expect(written.object.get("icon") == null);

        // Nothing was changed since: nothing is written, and no edit is noted.
        const bytes = try fixture.session.project.readFile(arena, "project.json", 1 << 20);
        const edits = fixture.preview.direct_edits.count();
        try fixture.click(case.apply);
        try expectEqualStrings(bytes, try fixture.session.project.readFile(arena, "project.json", 1 << 20));
        try expectEqual(edits, fixture.preview.direct_edits.count());
    }
    const manifest = fixture.session.project.manifest();
    try expectEqual(@as(f32, -5), (try manifest.physicsSettings()).gravity[1]);
    try expectEqualStrings("Moon Studio", manifest.author.?);
}

test "Apply spells a number as it was typed, and one that was not as it was" {
    var harness = try openHarness();
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);
    try fixture.save("{\"name\": \"Numbers\", \"default_scene\": \"scenes/main.json\", \"gravity\": [0, -9.810, 0], \"audio\": {\"buses\": {\"sfx\": 0.80, \"music\": 0.7}}}");
    fixture.preview.openSettings();
    try fixture.settle(4);
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    for ([_]struct { tab: []const u8, field: []const u8, typed: []const u8, apply: []const u8, has: []const []const u8 }{
        .{ .tab = "settings.physics-tab", .field = physics_page.gravity_tags[0], .typed = "1.6", .apply = "physics.apply", .has = &.{ " 1.6,", "-9.810,", "\"sfx\": 0.80,", "\"music\": 0.7\n" } },
        .{ .tab = "settings.audio-tab", .field = "audio.gain.2", .typed = "0.6", .apply = "audio.apply", .has = &.{ " 1.6,", "-9.810,", "\"sfx\": 0.80,", "\"music\": 0.6\n" } },
    }) |case| {
        try fixture.click(case.tab);
        try fixture.type_(case.field, case.typed);
        try fixture.click(case.apply);
        const written = try fixture.session.project.readFile(arena_state.allocator(), "project.json", 1 << 20);
        errdefer std.debug.print("{s}\n", .{written});
        for (case.has) |words| try expect(std.mem.indexOf(u8, written, words) != null);
    }
}

test "Apply on Physics keeps the layers somebody else added while a pair was changed on the page" {
    var harness = try openHarness();
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);
    try fixture.editByHand("collision", "{\"layers\":[\"default\",\"player\"]}");
    fixture.preview.openSettings();
    try fixture.settle(4);
    try fixture.click("settings.physics-tab");
    // Default and player pass through each other from now on.
    const page = &fixture.preview.settings_sheet.physics_page;
    page.collides[0][1] = false;
    page.collides[1][0] = false;
    @memcpy(page.search.buffer[0..4], "play");
    try fixture.settle(2);
    try fixture.editByHand("collision", "{\"layers\":[\"default\",\"player\",\"wall\"],\"ignore\":[[\"player\",\"wall\"]]}");
    try fixture.settle(2);
    try fixture.click("physics.apply");
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const wanted = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"layers\":[\"default\",\"player\",\"wall\"],\"ignore\":[[\"default\",\"player\"],[\"player\",\"wall\"]]}", .{});
    const written = try fixture.manifest(arena);
    errdefer std.debug.print("{f}\n", .{std.json.fmt(written.object.get("collision").?, .{})});
    try expect(sameJson(written.object.get("collision").?, wanted));
    // And the page shows the three.
    try expectEqual(@as(usize, 3), page.count);
    try expectEqualStrings("play", page.search.text());
}

test "a page on which somebody else writes what was typed has nothing to apply, and follows the file again" {
    var harness = try openHarness();
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);
    try fixture.editByHand("window", "{\"title\":\"One\",\"width\":800}");
    fixture.preview.openSettings();
    try fixture.settle(4);
    try fixture.click("settings.window-tab");
    try fixture.type_("settings.window.title", "Two");
    try expect(fixture.preview.settings_sheet.changedPages().contains(.window));
    try fixture.editByHand("window", "{\"title\":\"Two\",\"width\":800}");
    try fixture.settle(2);
    try expect(!fixture.preview.settings_sheet.changedPages().contains(.window));
    // Typed back, it is a change again, and Apply writes it.
    try fixture.type_("settings.window.title", "One");
    try fixture.click("settings.window.apply");
    try expectEqualStrings("One", fixture.session.project.manifest().window.?.title);
    try fixture.editByHand("window", "{\"title\":\"Three\",\"width\":800}");
    try fixture.settle(2);
    try expectEqualStrings("Three", fixture.windowTitle());
}

test "a page follows the file again, also when somebody else wrote another row first, and after an Apply with nothing to write" {
    var harness = try openHarness();
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);
    const sheet = &fixture.preview.settings_sheet;
    const height = &sheet.window_page.height;
    try fixture.editByHand("window", "{\"title\":\"One\",\"width\":800,\"height\":600}");
    fixture.preview.openSettings();
    try fixture.settle(4);
    try fixture.click("settings.window-tab");
    try fixture.type_("settings.window.title", "Two");
    // Another row, and what was typed only then.
    try fixture.editByHand("window", "{\"title\":\"One\",\"width\":800,\"height\":700}");
    try fixture.settle(2);
    try expect(sheet.changedPages().contains(.window));
    try fixture.editByHand("window", "{\"title\":\"Two\",\"width\":800,\"height\":700}");
    try fixture.settle(2);
    try expect(!sheet.changedPages().contains(.window));
    try expectEqualStrings("700", std.mem.sliceTo(height, 0));
    // Typed and typed back while another row changes: Apply writes nothing and reads anew.
    try fixture.type_("settings.window.title", "Three");
    try fixture.editByHand("window", "{\"title\":\"Two\",\"width\":800,\"height\":800}");
    try fixture.settle(2);
    try fixture.type_("settings.window.title", "Two");
    try fixture.click("settings.window.apply");
    try expectEqualStrings("800", std.mem.sliceTo(height, 0));
    try fixture.editByHand("window", "{\"title\":\"Two\",\"width\":800,\"height\":900}");
    try fixture.settle(2);
    try expectEqualStrings("900", std.mem.sliceTo(height, 0));
    // What is typed and not in the file stays, whatever is written beside it.
    try fixture.type_("settings.window.title", "Four");
    try fixture.type_("settings.window.width", "1000");
    try fixture.editByHand("window", "{\"title\":\"Four\",\"width\":800,\"height\":950}");
    try fixture.settle(2);
    try expect(sheet.changedPages().contains(.window));
    try expectEqualStrings("1000", std.mem.sliceTo(&sheet.window_page.width, 0));
}

test "Rendering, Performance and Network, too, have nothing left to apply once somebody else wrote what was typed" {
    var harness = try openHarness();
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);
    try fixture.editByHand("rendering", "{\"post_process\":{\"enabled\":false}}");
    fixture.preview.openSettings();
    try fixture.settle(4);
    const sheet = &fixture.preview.settings_sheet;
    // A key of each page, and an effect.
    sheet.rendering_page.keys.set(.scene_size, "50");
    sheet.rendering_page.fxaa = true;
    sheet.performance_page.keys.set(.memory_budget, "700");
    sheet.network_page.keys.set(.lockstep_rate, "30");
    try expectEqual(@as(usize, 3), sheet.changedPages().count());
    // With something else on the page, which nobody typed here.
    try fixture.editByHand("rendering", "{\"resolution\":{\"scale\":0.5},\"air_quality\":\"low\",\"post_process\":{\"enabled\":false,\"fxaa\":true,\"ssao\":0.4,\"bloom\":0.2}}");
    try fixture.editByHand("perf", "{\"memory_budget_mb\":700}");
    try fixture.editByHand("net", "{\"tick_rate\":30}");
    try fixture.settle(2);
    try expectEqual(@as(usize, 0), sheet.changedPages().count());
    try expectEqualStrings("low", sheet.rendering_page.keys.text(.air_quality));
    // So the pages follow the file.
    try fixture.editByHand("rendering", "{\"resolution\":{\"scale\":0.8},\"post_process\":{\"fxaa\":false}}");
    try fixture.editByHand("perf", "{\"memory_budget_mb\":900}");
    try fixture.editByHand("net", "{\"tick_rate\":20}");
    try fixture.settle(2);
    try expectEqualStrings("80", sheet.rendering_page.keys.text(.scene_size));
    try expect(!sheet.rendering_page.fxaa);
    try expectEqualStrings("900", sheet.performance_page.keys.text(.memory_budget));
    try expectEqualStrings("20", sheet.network_page.keys.text(.lockstep_rate));
}

/// Whether two JSON values say the same, whatever the order of their keys and
/// however a number is written.
fn sameJson(left: std.json.Value, right: std.json.Value) bool {
    switch (left) {
        .object => |object| {
            if (right != .object or object.count() != right.object.count()) return false;
            var entries = object.iterator();
            while (entries.next()) |entry| {
                if (!sameJson(entry.value_ptr.*, right.object.get(entry.key_ptr.*) orelse return false)) return false;
            }
            return true;
        },
        .array => |list| {
            if (right != .array or list.items.len != right.array.items.len) return false;
            for (list.items, right.array.items) |one, other| if (!sameJson(one, other)) return false;
            return true;
        },
        .string => |text| return right == .string and std.mem.eql(u8, text, right.string),
        else => return numberOf(left) == numberOf(right),
    }
}

fn numberOf(value: std.json.Value) f64 {
    return switch (value) {
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        else => std.math.nan(f64),
    };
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
