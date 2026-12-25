//! **The rows of Settings that are one key of `project.json`**
//! (`settings_keys.zig`), used as a person uses them: a press or a typed number
//! and Apply leave in the file what the command and the agent's tool leave there,
//! and nothing else of it changes. That their words are whole at every size is
//! `settings_pages_tests.zig`'s to say.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const blur = @import("sheet_blur_tests.zig");
const catalog = @import("settings_catalog.zig");
const harness_mod = @import("pane_test_harness.zig");
const keyboard_focus = @import("keyboard_focus.zig");
const performance_page = @import("performance_settings_page.zig");
const preview_pane = @import("preview_pane.zig");
const rendering_page = @import("rendering_settings_page.zig");
const settings_keys = @import("settings_keys.zig");
const settings_nav = @import("settings_nav.zig");
const settings_rows = @import("settings_rows.zig");
const ui_dump = @import("ui_dump.zig");
const editor_settings = @import("settings.zig");
const live_mod = @import("../net/live.zig");
const sim_network = @import("../net/sim_network.zig");
const gameflow_ops = @import("../ops/gameflow_ops.zig");
const net_ops = @import("../ops/net_ops.zig");
const ops_mod = @import("../ops/ops.zig");
const Manifest = @import("../project/manifest.zig").Manifest;
const test_project = @import("../project/test_project.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Allocator = std.mem.Allocator;
const Block = catalog.Block;
const Page = catalog.Page;
const Setting = catalog.Setting;
const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

// ─── The rows and their tools ───────────────────────────────────────────────

/// One thing a person does on a row, and what the command and the agent's tool
/// are told for the same.
const Case = struct {
    setting: Setting,
    /// The block before it, with a key no zigame knows.
    before: []const u8 = "{\"future\":{\"kept\":[1,2]}}",
    /// The value whose button is pressed, or what is typed into the field.
    value: []const u8,
    patch: []const u8,
};

/// **Every row has its line here, and every button of a row**: a new row of
/// `settings_catalog.zig` without one fails the test below by its name.
const cases = [_]Case{
    .{ .setting = .scene_size, .value = "80", .patch = "{\"resolution\":{\"scale\":0.8}}" },
    .{ .setting = .scene_size, .value = "67", .patch = "{\"resolution\":{\"scale\":0.67}}" },
    .{ .setting = .scene_size, .value = "50", .patch = "{\"resolution\":{\"scale\":0.5}}" },
    .{ .setting = .upscaler, .value = "temporal", .patch = "{\"resolution\":{\"upscaler\":\"temporal\"}}" },
    .{ .setting = .upscaler, .value = "spatial", .patch = "{\"resolution\":{\"upscaler\":\"spatial\"}}" },
    .{ .setting = .held_frame_rate, .value = "30", .patch = "{\"resolution\":{\"frame_rate\":30}}" },
    .{ .setting = .held_frame_rate, .value = "60", .patch = "{\"resolution\":{\"frame_rate\":60}}" },
    .{ .setting = .held_frame_rate, .value = "120", .patch = "{\"resolution\":{\"frame_rate\":120}}" },
    .{ .setting = .least_scene_size, .value = "40", .patch = "{\"resolution\":{\"min_scale\":0.4}}" },
    .{ .setting = .most_scene_size, .value = "150", .patch = "{\"resolution\":{\"max_scale\":1.5}}" },
    .{ .setting = .sharpness, .value = "20", .patch = "{\"resolution\":{\"sharpness\":0.2}}" },
    .{ .setting = .air_quality, .value = "low", .patch = "{\"air_quality\":\"low\"}" },
    .{ .setting = .air_quality, .value = "medium", .patch = "{\"air_quality\":\"medium\"}" },
    .{ .setting = .air_quality, .value = "high", .patch = "{\"air_quality\":\"high\"}" },
    .{ .setting = .texture_budget, .value = " 1024 ", .patch = "{\"textures\":{\"budget_mb\":1024}}" },
    .{ .setting = .texture_streaming, .value = "false", .patch = "{\"textures\":{\"streaming\":false}}" },
    .{ .setting = .cloud_quality, .value = "low", .patch = "{\"cloud_quality\":\"low\"}" },
    .{ .setting = .cloud_quality, .value = "medium", .patch = "{\"cloud_quality\":\"medium\"}" },
    .{ .setting = .cloud_quality, .value = "high", .patch = "{\"cloud_quality\":\"high\"}" },
    .{ .setting = .weather_quality, .value = "low", .patch = "{\"weather_quality\":\"low\"}" },
    .{ .setting = .weather_quality, .value = "medium", .patch = "{\"weather_quality\":\"medium\"}" },
    .{ .setting = .weather_quality, .value = "high", .patch = "{\"weather_quality\":\"high\"}" },
    .{ .setting = .lockstep_rate, .value = "30", .patch = "{\"tick_rate\":30}" },
    .{ .setting = .lockstep_rate, .value = "20", .patch = "{\"tick_rate\":20}" },
    .{ .setting = .lockstep_rate, .value = "15", .patch = "{\"tick_rate\":15}" },
    .{ .setting = .player_traffic, .value = "12000", .patch = "{\"bytes_per_second\":12000}" },
    .{ .setting = .told_distance, .value = "60", .patch = "{\"relevance\":60}" },
    .{ .setting = .told_by_sight, .value = "true", .patch = "{\"sight\":true}" },
    .{ .setting = .fair_hits, .value = "true", .patch = "{\"fair_hits\":true}" },
    .{ .setting = .cover_time, .value = "0", .patch = "{\"cover_ms\":0}" },
    .{ .setting = .look_back, .value = "650", .patch = "{\"rewind_max_ms\":650}" },
    .{ .setting = .frame_budget, .value = "33.3", .patch = "{\"budget_ms\":33.3}" },
    .{ .setting = .memory_budget, .value = "512", .patch = "{\"memory_budget_mb\":512}" },
    .{ .setting = .effects_budget, .value = "4.5", .patch = "{\"effects_ms\":4.5}" },
    .{ .setting = .download_budget, .value = "0.5", .patch = "{\"download_budget_mb\":0.5}" },

    // What a key is when it is left out leaves it out.
    .{ .setting = .air_quality, .before = "{\"air_quality\":\"high\"}", .value = "auto", .patch = "{\"air_quality\":null}" },
    .{ .setting = .cloud_quality, .before = "{\"cloud_quality\":\"high\"}", .value = "auto", .patch = "{\"cloud_quality\":null}" },
    .{ .setting = .weather_quality, .before = "{\"weather_quality\":\"low\"}", .value = "auto", .patch = "{\"weather_quality\":null}" },
    .{ .setting = .lockstep_rate, .before = "{\"tick_rate\":30}", .value = "60", .patch = "{\"tick_rate\":null}" },
    .{ .setting = .player_traffic, .before = "{\"bytes_per_second\":12000}", .value = "30000", .patch = "{\"bytes_per_second\":null}" },
    .{ .setting = .told_distance, .before = "{\"relevance\":60}", .value = "0", .patch = "{\"relevance\":null}" },
    .{ .setting = .told_by_sight, .before = "{\"sight\":true}", .value = "false", .patch = "{\"sight\":null}" },
    .{ .setting = .fair_hits, .before = "{\"fair_hits\":true}", .value = "false", .patch = "{\"fair_hits\":null}" },
    .{ .setting = .cover_time, .before = "{\"cover_ms\":0}", .value = "200", .patch = "{\"cover_ms\":null}" },
    .{ .setting = .look_back, .before = "{\"rewind_max_ms\":650}", .value = "", .patch = "{\"rewind_max_ms\":null}" },
    .{ .setting = .frame_budget, .before = "{\"budget_ms\":33.3}", .value = "16.6", .patch = "{\"budget_ms\":null}" },
    .{ .setting = .memory_budget, .before = "{\"memory_budget_mb\":512,\"budget_ms\":8.3}", .value = "", .patch = "{\"memory_budget_mb\":null}" },
    .{ .setting = .download_budget, .before = "{\"download_budget_mb\":0.5}", .value = "", .patch = "{\"download_budget_mb\":null}" },
    .{ .setting = .texture_budget, .before = "{\"textures\":{\"budget_mb\":512,\"streaming\":false}}", .value = "2048", .patch = "{\"textures\":{\"budget_mb\":null}}" },
    .{ .setting = .texture_streaming, .before = "{\"textures\":{\"streaming\":false}}", .value = "true", .patch = "{\"textures\":null}" },

    // As large as the window, and nothing else: a block that is there draws the
    // scene over time all the same, so it goes, whatever it said of that.
    .{ .setting = .scene_size, .before = "{\"resolution\":{\"scale\":0.67}}", .value = "100", .patch = "{\"resolution\":null}" },
    .{ .setting = .scene_size, .before = "{\"resolution\":{\"scale\":0.67,\"upscaler\":\"temporal\"}}", .value = "100", .patch = "{\"resolution\":null}" },
    .{ .setting = .scene_size, .before = "{\"resolution\":{\"scale\":0.67,\"frame_rate\":0,\"sharpness\":0.5}}", .value = "100", .patch = "{\"resolution\":null}" },
    .{ .setting = .held_frame_rate, .before = "{\"resolution\":{\"frame_rate\":60}}", .value = "0", .patch = "{\"resolution\":null}" },
    // What else it says keeps it: a rate, the other way to fill the window (for
    // a player who chooses a smaller size), and what only a later zigame knows.
    .{ .setting = .scene_size, .before = "{\"resolution\":{\"scale\":0.67,\"frame_rate\":60}}", .value = "100", .patch = "{\"resolution\":{\"scale\":null}}" },
    .{ .setting = .scene_size, .before = "{\"resolution\":{\"scale\":0.67,\"upscaler\":\"spatial\"}}", .value = "100", .patch = "{\"resolution\":{\"scale\":null}}" },
    .{ .setting = .scene_size, .before = "{\"resolution\":{\"scale\":0.67,\"future\":1}}", .value = "100", .patch = "{\"resolution\":{\"scale\":null}}" },
};

test "settings_keys: every row that is a key has its line here, and every button of it" {
    var missing: usize = 0;
    for (std.enums.values(Setting)) |setting| {
        const key = setting.info().key orelse continue;
        const values: []const catalog.Choice = switch (key.control) {
            .choices => |choices| choices,
            .toggle => &.{ .{ .value = "true", .label = "" }, .{ .value = "false", .label = "" } },
            // Any number stands for the others.
            .number => &.{.{ .value = "", .label = "" }},
        };
        for (values) |value| {
            const there = for (cases) |case| {
                if (case.setting == setting and (key.control == .number or std.mem.eql(u8, case.value, value.value))) break true;
            } else false;
            if (there) continue;
            std.debug.print("{t} \"{s}\" has no line in `cases` (settings_keys_tests.zig): what is its tool told for it?\n", .{ setting, value.value });
            missing += 1;
        }
    }
    try expectEqual(@as(usize, 0), missing);
}

/// Where a person sets what no row's `key` does: a page that draws it itself, or
/// why Settings has nothing for it.
const Place = union(enum) { page: Page, elsewhere: []const u8 };
const Placed = struct { key: []const u8, place: Place };

/// **What of `project.json` has no row that is its key.** An object that is named
/// here is named with all that is in it.
const placed_in_project = [_]Placed{
    .{ .key = "name", .place = .{ .elsewhere = "given to a new game, and the first line of its project.json" } },
    .{ .key = "version", .place = .{ .page = .metadata } },
    .{ .key = "author", .place = .{ .page = .metadata } },
    .{ .key = "icon", .place = .{ .page = .metadata } },
    .{ .key = "engine", .place = .{ .elsewhere = "an upgrade writes it" } },
    .{ .key = "default_scene", .place = .{ .elsewhere = "the list of scenes" } },
    .{ .key = "window.title", .place = .{ .page = .window } },
    .{ .key = "window.width", .place = .{ .page = .window } },
    .{ .key = "window.height", .place = .{ .page = .window } },
    .{ .key = "window.fullscreen", .place = .{ .page = .window } },
    .{ .key = "window.vsync", .place = .{ .page = .window } },
    .{ .key = "agent", .place = .{ .elsewhere = "the button under the message box" } },
    .{ .key = "physics", .place = .{ .page = .physics } },
    .{ .key = "gravity", .place = .{ .page = .physics } },
    .{ .key = "collision", .place = .{ .page = .physics } },
    .{ .key = "audio", .place = .{ .page = .audio } },
    .{ .key = "rendering.post_process", .place = .{ .page = .rendering } },
    .{ .key = "publish", .place = .{ .elsewhere = "the Publish sheet" } },
    .{ .key = "editor", .place = .{ .page = .snap } },
    .{ .key = "packages", .place = .{ .elsewhere = "adding a package writes it" } },
    .{ .key = "art_style", .place = .{ .elsewhere = "the sheet of art styles" } },
    .{ .key = "behaviour", .place = .{ .page = .metadata } },
    .{ .key = "seed", .place = .{ .elsewhere = "another one makes every recorded run another run: for a test, by hand" } },
    .{ .key = "fonts", .place = .{ .elsewhere = "bringing a font in writes it" } },
};

/// And of the person's own `editor.json`.
const placed_in_editor = [_]Placed{
    .{ .key = "split_ratio", .place = .{ .elsewhere = "the line between the two panes is dragged" } },
    .{ .key = "drawer_width", .place = .{ .elsewhere = "its edge is dragged" } },
    .{ .key = "reduced_transparency", .place = .{ .page = .appearance } },
    .{ .key = "reduced_motion", .place = .{ .page = .appearance } },
    .{ .key = "ui_scale_percent", .place = .{ .page = .appearance } },
    .{ .key = "theme", .place = .{ .page = .appearance } },
    .{ .key = "tips", .place = .{ .page = .appearance } },
    .{ .key = "crash_reports", .place = .{ .page = .privacy } },
    .{ .key = "agent_compact_tokens", .place = .{ .page = .agent } },
    .{ .key = "update_check", .place = .{ .page = .updates } },
    .{ .key = "tour_done", .place = .{ .elsewhere = "remembered, not chosen" } },
    .{ .key = "git_offered", .place = .{ .elsewhere = "remembered, not chosen" } },
    .{ .key = "news_seen", .place = .{ .elsewhere = "remembered, not chosen" } },
    .{ .key = "accounts_that_answer", .place = .{ .elsewhere = "remembered, not chosen" } },
};

fn placeFor(comptime placed: []const Placed, comptime key: []const u8) bool {
    for (placed) |line| {
        if (std.mem.eql(u8, line.key, key)) return true;
    }
    return false;
}

/// Whether a row sets `key` of `project.json`, its block's name first.
fn hasRow(key: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, key, '.') orelse return false;
    for (std.enums.values(Setting)) |setting| {
        const sets = setting.info().key orelse continue;
        if (std.mem.eql(u8, @tagName(sets.block), key[0..dot]) and std.mem.eql(u8, sets.path, key[dot + 1 ..])) return true;
    }
    return false;
}

fn Bare(comptime Value: type) type {
    return if (@typeInfo(Value) == .optional) @typeInfo(Value).optional.child else Value;
}

/// How many keys of `Container` have neither a row nor a line in `placed`.
fn keysWithoutPlace(comptime Container: type, comptime before: []const u8, comptime placed: []const Placed) usize {
    @setEvalBranchQuota(200_000);
    var missing: usize = 0;
    inline for (@typeInfo(Container).@"struct".field_names) |name| {
        const key = before ++ name;
        const Value = Bare(@FieldType(Container, name));
        if (comptime !placeFor(placed, key)) {
            if (@typeInfo(Value) == .@"struct") {
                missing += keysWithoutPlace(Value, key ++ ".", placed);
            } else if (!hasRow(key)) {
                std.debug.print("\"{s}\" has no row in Settings: give it one (the steps are at the top of settings_catalog.zig), or say in settings_keys_tests.zig where a person sets it\n", .{key});
                missing += 1;
            }
        }
    }
    return missing;
}

/// Whether `Container` still has `key`.
fn isThere(comptime Container: type, comptime key: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, key, '.') orelse return @hasField(Container, key);
    return @hasField(Container, key[0..dot]) and isThere(Bare(@FieldType(Container, key[0..dot])), key[dot + 1 ..]);
}

test "settings_keys: every setting there is has a row, or a word on where a person sets it" {
    var missing = keysWithoutPlace(Manifest, "", &placed_in_project) + keysWithoutPlace(editor_settings.Settings, "", &placed_in_editor);
    inline for (.{ Manifest, editor_settings.Settings }, .{ &placed_in_project, &placed_in_editor }) |Container, placed| {
        inline for (placed) |line| {
            if (comptime isThere(Container, line.key)) continue;
            std.debug.print("\"{s}\" is no setting any more\n", .{line.key});
            missing += 1;
        }
    }
    // Two lines for one key.
    for (std.enums.values(Setting), 0..) |setting, index| {
        const key = setting.info().key orelse continue;
        for (std.enums.values(Setting)[0..index]) |other| {
            const others = other.info().key orelse continue;
            if (key.block != others.block or !std.mem.eql(u8, key.path, others.path)) continue;
            std.debug.print("{t} and {t} are the same key\n", .{ setting, other });
            missing += 1;
        }
    }
    try expectEqual(@as(usize, 0), missing);
}

// ─── The sheet, as a person uses it ─────────────────────────────────────────

/// All of a field's text selected.
const EverythingSelected = struct {
    pub fn send(_: @This(), harness: *harness_mod.Harness) !void {
        try harness.selectAll();
    }
};

/// What a frame types into the field; nothing clears it.
const Typed = struct {
    text: []const u8,

    pub fn send(input: @This(), harness: *harness_mod.Harness) !void {
        if (input.text.len == 0) return harness.pressKey(.backspace);
        try harness.typeText(input.text);
    }
};

/// The pages whose rows are keys.
const pages_of_keys = [_]Page{ .rendering, .performance, .network };

/// The editor over a new game, with a page of Settings up.
const Bench = struct {
    editor: *blur.Editor,

    fn open(page: Page) !Bench {
        return openIn(page, 1280, 720, 1);
    }

    fn openIn(page: Page, width: f32, height: f32, scale: f32) !Bench {
        const self: Bench = .{ .editor = try blur.Editor.create("empty", width, height, scale) };
        errdefer self.deinit();
        self.editor.harness.drawn = false;
        // Only one of these tests looks at the picture.
        self.editor.scene.live_preview = false;
        try self.editor.frames(4);
        try self.openAt(page);
        return self;
    }

    fn deinit(self: Bench) void {
        self.editor.destroy();
    }

    /// Settings opened, or opened again, with what the file says now.
    fn openAt(self: Bench, page: Page) !void {
        const preview = &self.editor.scene.preview;
        preview.openSettings();
        preview.settings_sheet.go(page, self.editor.session, allocator);
        try self.editor.frames(6);
    }

    /// The same with `block` of `project.json` as `json` says it.
    fn openWith(self: Bench, page: Page, block: Block, json: ?[]const u8) !void {
        try self.editor.session.project.setManifestKey(allocator, @tagName(block), json);
        try self.openAt(page);
    }

    fn tagged(self: Bench, tag: []const u8) ?dvui.TagData {
        return self.editor.harness.window().tags.get(tag);
    }

    /// Where the page that is up is scrolled to.
    fn scroll(self: Bench) *dvui.ScrollInfo {
        const sheet = &self.editor.scene.preview.settings_sheet;
        return switch (sheet.page) {
            .performance => &sheet.performance_page.scroll,
            .network => &sheet.network_page.scroll,
            else => &sheet.rendering_page.scroll,
        };
    }

    /// What of the page that is up is tagged `name`.
    fn part(self: Bench, buffer: []u8, name: []const u8) ![]const u8 {
        return std.fmt.bufPrint(buffer, "{t}.{s}", .{ self.editor.scene.preview.settings_sheet.page, name });
    }

    /// The part of it that is in sight.
    fn room(self: Bench) !dvui.Rect.Physical {
        var buffer: [40]u8 = undefined;
        return (self.tagged(try self.part(&buffer, "viewport")) orelse return error.TagNotFound).rect;
    }

    fn toTop(self: Bench) !void {
        self.scroll().viewport.y = 0;
        try self.editor.frames(3);
    }

    /// The control tagged `tag` at the top of the page, or as far up as it goes.
    /// Not with the wheel: the smallest window shows less than a notch of it.
    fn reveal(self: Bench, tag: []const u8) !void {
        const found = (self.tagged(tag) orelse return error.TagNotFound).rect;
        const above = (found.y - (try self.room()).y) / self.editor.harness.scale;
        const page = self.scroll();
        page.viewport.y = std.math.clamp(page.viewport.y + above, 0, page.scrollMax(.vertical));
        try self.editor.frames(3);
    }

    /// A press on the control tagged `tag`, behind "More" or not.
    fn press(self: Bench, tag: []const u8) !void {
        if (self.tagged(tag) == null) try self.pressDrawn(rendering_page.more_tag);
        try self.pressDrawn(tag);
    }

    fn pressDrawn(self: Bench, tag: []const u8) !void {
        errdefer std.debug.print("no press on {s}\n", .{tag});
        try self.reveal(tag);
        try self.editor.click(tag);
        try self.editor.frames(2);
    }

    /// `text` typed over what the field `tag` has.
    fn enter(self: Bench, tag: []const u8, text: []const u8) !void {
        try self.press(tag);
        try self.editor.frameWith(EverythingSelected{});
        try self.editor.frameWith(Typed{ .text = text });
        try self.editor.frames(2);
    }

    /// What a person does on `setting`'s row for `value`.
    fn use(self: Bench, setting: Setting, value: []const u8) !void {
        var buffer: [80]u8 = undefined;
        const info = setting.info();
        switch (info.key.?.control) {
            .choices => try self.press(try std.fmt.bufPrint(&buffer, "{t}.{t}.{s}", .{ info.page, setting, value })),
            .number => try self.enter(try std.fmt.bufPrint(&buffer, "{t}.{t}", .{ info.page, setting }), value),
            .toggle => try self.press(try std.fmt.bufPrint(&buffer, "{t}.{t}", .{ info.page, setting })),
        }
    }

    fn apply(self: Bench) !void {
        var buffer: [40]u8 = undefined;
        try self.editor.click(try self.part(&buffer, "apply"));
        try self.editor.frames(3);
    }

    /// The file, whole.
    fn file(self: Bench, arena: Allocator) ![]const u8 {
        return self.editor.session.project.readFile(arena, "project.json", 1 << 20);
    }

    /// What it says of `block`, in one line, or "none".
    fn says(self: Bench, arena: Allocator, block: Block) ![]const u8 {
        const document = try std.json.parseFromSliceLeaky(std.json.Value, arena, try self.file(arena), .{});
        return std.json.Stringify.valueAlloc(arena, document.object.get(@tagName(block)) orelse return "none", .{});
    }
};

/// What the command and the agent's tool do.
fn tell(session: *Session, block: Block, patch: []const u8) !void {
    return switch (block) {
        .rendering => session.ops().setRenderingSettings(patch),
        .perf => session.ops().setPerfSettings(patch),
        .net => session.ops().setNetSettings(patch),
    };
}

test "settings_keys: a row leaves in project.json what its tool leaves there, byte for byte" {
    const bench: Bench = try .open(.rendering);
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const session = bench.editor.session;
    const new_game = try bench.file(arena);
    var wrong: usize = 0;
    for (cases) |case| {
        errdefer std.debug.print("at {t} \"{s}\"\n", .{ case.setting, case.value });
        const block = case.setting.info().key.?.block;
        try session.project.replaceManifest(new_game);
        try session.project.setManifestKey(allocator, @tagName(block), case.before);
        const before = try bench.file(arena);
        try tell(session, block, case.patch);
        const told = try bench.file(arena);

        try session.project.replaceManifest(before);
        try bench.openAt(case.setting.info().page);
        try bench.use(case.setting, case.value);
        try expectEqualStrings(before, try bench.file(arena));
        try bench.apply();
        const applied = try bench.file(arena);
        if (std.mem.eql(u8, told, applied) and !std.mem.eql(u8, told, before)) continue;
        wrong += 1;
        std.debug.print("{t} \"{s}\" over {s}: the file says {s}, and its tool makes it\n{s}\n", .{ case.setting, case.value, case.before, try bench.says(arena, block), told });
    }
    try expectEqual(@as(usize, 0), wrong);
}

test "settings_keys: Over time at the window's own size is a choice, and a second press takes it back" {
    const bench: Bench = try .open(.rendering);
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sheet = &bench.editor.scene.preview.settings_sheet;
    const keys = &sheet.rendering_page.keys;
    try expectEqualStrings("100", keys.text(.scene_size));
    try expectEqualStrings("", keys.text(.upscaler));
    try bench.use(.upscaler, "temporal");
    try bench.apply();
    try expectEqualStrings("{\"resolution\":{\"upscaler\":\"temporal\"}}", try bench.says(arena, .rendering));
    try bench.use(.upscaler, "temporal");
    try bench.apply();
    try expectEqualStrings("{}", try bench.says(arena, .rendering));

    // A smaller scene is drawn that way anyway: there it is no change at all.
    try bench.use(.scene_size, "50");
    try bench.apply();
    try bench.use(.upscaler, "temporal");
    try expect(!sheet.changedPages().contains(.rendering));
    // And 100 %, pressed where it is chosen already, ends an empty block that
    // somebody wrote by hand: it draws over time as one with a size does.
    try bench.openWith(.rendering, .rendering, "{\"resolution\":{}}");
    try expectEqualStrings("temporal", keys.text(.upscaler));
    try bench.use(.scene_size, "100");
    try bench.apply();
    try expectEqualStrings("{}", try bench.says(arena, .rendering));
}

test "settings_keys: the preview's next picture has the size that was applied, whatever a player chose for themselves" {
    const bench: Bench = try .open(.rendering);
    defer bench.deinit();
    bench.editor.scene.live_preview = true;
    try bench.editor.frames(24);
    const drawn = &bench.editor.scene.preview.scene.renderer.frame_size;
    try expect(drawn.shown_width > 200 and !drawn.resized());

    // The player's own half is no part of the project: neither shown nor drawn.
    gameflow_ops.setRenderScale(bench.editor.session, 0.5);
    try bench.editor.frames(2);
    try expect(!drawn.resized());
    try bench.openAt(.rendering);
    try expectEqualStrings("100", bench.editor.scene.preview.settings_sheet.rendering_page.keys.text(.scene_size));

    try bench.use(.scene_size, "80");
    try expect(!drawn.resized());
    try bench.editor.click("rendering.apply");
    const wide: f32 = @floatFromInt(drawn.shown_width);
    try expectEqual(@as(u32, @round(wide * 0.8)), drawn.width);

    try bench.use(.scene_size, "100");
    try bench.editor.click("rendering.apply");
    try expect(!drawn.resized());
}

test "settings_keys: a value of the file's that has no button is one more, and stays until Settings opens again" {
    const bench: Bench = try .open(.rendering);
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const own = "rendering.scene_size.own";
    try expect(bench.tagged(own) == null);
    try bench.openWith(.rendering, .rendering, "{\"resolution\":{\"scale\":0.72,\"frame_rate\":144}}");
    try expect(bench.tagged(own) != null and bench.tagged("rendering.held_frame_rate.own") != null);
    try expectEqualStrings("72", bench.editor.scene.preview.settings_sheet.rendering_page.keys.text(.scene_size));

    // Another one chosen and applied, and applied once more with nothing new.
    try bench.use(.scene_size, "50");
    for (0..2) |_| {
        try bench.apply();
        try expect(bench.tagged(own) != null);
    }
    try expectEqualStrings("{\"resolution\":{\"scale\":0.5,\"frame_rate\":144}}", try bench.says(arena, .rendering));
    try bench.press(own);
    try bench.apply();
    try expectEqualStrings("{\"resolution\":{\"scale\":0.72,\"frame_rate\":144}}", try bench.says(arena, .rendering));

    try bench.use(.scene_size, "80");
    try bench.apply();
    try bench.openAt(.rendering);
    try expect(bench.tagged(own) == null);
}

test "settings_keys: Apply writes only what was changed, as one edit, and what was written meanwhile stays" {
    const bench: Bench = try .open(.rendering);
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const preview = &bench.editor.scene.preview;
    try bench.use(.scene_size, "67");
    try bench.use(.air_quality, "high");
    try expect(preview.settings_sheet.changedPages().contains(.rendering));
    // The agent's tool, while the page has a change that is not applied.
    try bench.editor.session.ops().setRenderingSettings("{\"resolution\":{\"frame_rate\":60},\"post_process\":{\"bloom\":0.3}}");
    try bench.editor.frames(2);
    try expectEqualStrings("67", preview.settings_sheet.rendering_page.keys.text(.scene_size));
    const edits = preview.direct_edits.count();
    try bench.apply();
    try expectEqualStrings("{\"resolution\":{\"frame_rate\":60,\"scale\":0.67},\"post_process\":{\"bloom\":0.3},\"air_quality\":\"high\"}", try bench.says(arena, .rendering));
    try expectEqual(edits + 1, preview.direct_edits.count());
    try expectEqualStrings("Updated rendering settings", preview.notice[0..preview.notice_len]);
    // The page has it all now, and nothing left to apply.
    try expectEqualStrings("60", preview.settings_sheet.rendering_page.keys.text(.held_frame_rate));
    try expect(!preview.settings_sheet.changedPages().contains(.rendering));
    try bench.apply();
    try expectEqual(edits + 1, preview.direct_edits.count());

    // A page that has no change follows.
    try bench.openAt(.performance);
    try bench.editor.session.ops().setPerfSettings("{\"memory_budget_mb\":256}");
    try bench.editor.frames(2);
    try expectEqualStrings("256", preview.settings_sheet.performance_page.keys.text(.memory_budget));
    try bench.use(.frame_budget, "8.3");
    try bench.apply();
    try expectEqualStrings("Updated performance settings", preview.notice[0..preview.notice_len]);
    try expectEqualStrings("{\"memory_budget_mb\":256,\"budget_ms\":8.3}", try bench.says(arena, .perf));
    // What the running game is held to is the file's at once.
    try expectEqual(@as(f64, 8.3), bench.editor.session.perf.budget_ms);
}

test "settings_keys: Reset shows what a file with none of these keys does, and Apply makes it that" {
    const bench: Bench = try .open(.rendering);
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try bench.openWith(.rendering, .rendering, "{\"resolution\":{\"scale\":0.5,\"upscaler\":\"spatial\",\"sharpness\":0.2},\"air_quality\":\"low\",\"textures\":{\"budget_mb\":512,\"streaming\":false},\"post_process\":{\"bloom\":0.3}}");
    try bench.editor.click("rendering.reset");
    try expect(!std.mem.eql(u8, "{}", try bench.says(arena, .rendering)));
    try bench.apply();
    try expectEqualStrings("{}", try bench.says(arena, .rendering));

    try bench.openWith(.performance, .perf, "{\"budget_ms\":33.3,\"memory_budget_mb\":512,\"download_budget_mb\":0.5}");
    try bench.editor.click("performance.reset");
    try bench.apply();
    try expectEqualStrings("{}", try bench.says(arena, .perf));

    try bench.openWith(.network, .net, "{\"tick_rate\":20,\"relevance\":60,\"sight\":true,\"bytes_per_second\":9000,\"fair_hits\":true,\"cover_ms\":50,\"rewind_max_ms\":300}");
    try bench.editor.click("network.reset");
    try bench.apply();
    try expectEqualStrings("{}", try bench.says(arena, .net));
}

test "settings_keys: a number the file cannot have says which row and why, and nothing is written" {
    const bench: Bench = try .open(.rendering);
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Refused = struct { setting: Setting, value: []const u8, says: []const u8 };
    const before = try bench.file(arena);
    const sheet = &bench.editor.scene.preview.settings_sheet;
    for ([_]Refused{
        .{ .setting = .least_scene_size, .value = "20", .says = "Smallest size a player may choose (%): use 33 to 200." },
        .{ .setting = .least_scene_size, .value = "", .says = "Smallest size a player may choose (%): enter a number." },
        // The largest is what the file has, and only the two together are wrong.
        .{ .setting = .least_scene_size, .value = "120", .says = "Smallest size a player may choose (%): the largest is 100." },
        .{ .setting = .sharpness, .value = "101", .says = "Sharpness (%): use 0 to 100." },
        .{ .setting = .texture_budget, .value = "", .says = "Texture memory (MB): enter a whole number." },
        .{ .setting = .texture_budget, .value = "1.5", .says = "Texture memory (MB): enter a whole number." },
        .{ .setting = .texture_budget, .value = "lots", .says = "Texture memory (MB): enter a whole number." },
        .{ .setting = .texture_budget, .value = "0", .says = "Texture memory (MB): use 1 to 1048576." },
        .{ .setting = .texture_budget, .value = "1048577", .says = "Texture memory (MB): use 1 to 1048576." },
        .{ .setting = .texture_budget, .value = "99999999999", .says = "Texture memory (MB): use 1 to 1048576." },
        .{ .setting = .frame_budget, .value = "0.5", .says = "How long a picture may take (ms): use 1 to 1000." },
        // The one budget the file always has.
        .{ .setting = .frame_budget, .value = "", .says = "How long a picture may take (ms): enter a number." },
        .{ .setting = .memory_budget, .value = "lots", .says = "Memory the game may hold (MB): enter a number." },
        .{ .setting = .memory_budget, .value = "5", .says = "Memory the game may hold (MB): use 16 to 262144." },
        .{ .setting = .effects_budget, .value = "-1", .says = "What effects may take (ms): use 0 to 1000." },
        .{ .setting = .download_budget, .value = "0", .says = "What the download may weigh (MB): use 0.1 to 262144." },
        .{ .setting = .player_traffic, .value = "2999", .says = "Most sent to a player (bytes a second): use 3000 to 35000." },
        .{ .setting = .player_traffic, .value = "", .says = "Most sent to a player (bytes a second): enter a whole number." },
        .{ .setting = .told_distance, .value = "-1", .says = "How far a player hears of things (m): use 0 to 100000." },
        .{ .setting = .cover_time, .value = "", .says = "Safe behind cover after (ms): enter a number." },
        .{ .setting = .look_back, .value = "1001", .says = "Farthest look back (ms): use 0 to 1000." },
    }) |refused| {
        errdefer std.debug.print("at {t} \"{s}\"\n", .{ refused.setting, refused.value });
        const page = refused.setting.info().page;
        try bench.openAt(page);
        try bench.use(refused.setting, refused.value);
        try bench.apply();
        try expectEqualStrings(refused.says, problemOf(bench));
        var tag: [40]u8 = undefined;
        try expect(bench.tagged(try bench.part(&tag, "problem")) != null);
        try expectEqualStrings(before, try bench.file(arena));
        try expect(sheet.changedPages().contains(page));
    }
    try expectEqual(@as(usize, 0), bench.editor.scene.preview.direct_edits.count());
}

/// The tags of every control of `page`: a button for each value, a field.
fn controlsOf(arena: Allocator, page: Page) ![]const []const u8 {
    var tags: std.ArrayList([]const u8) = .empty;
    for (std.enums.values(Setting)) |setting| {
        const info = setting.info();
        if (info.page != page) continue;
        const key = info.key orelse continue;
        switch (key.control) {
            .choices => |choices| for (choices) |choice| try tags.append(arena, try std.fmt.allocPrint(arena, "{t}.{t}.{s}", .{ page, setting, choice.value })),
            .number, .toggle => try tags.append(arena, try std.fmt.allocPrint(arena, "{t}.{t}", .{ page, setting })),
        }
    }
    // What stands under them.
    try tags.appendSlice(arena, switch (page) {
        .rendering => &.{ rendering_page.more_tag, "rendering.enabled", "rendering.exposure", "rendering.grain_seed" },
        .performance => &.{performance_page.why_tag},
        else => &.{},
    });
    return tags.items;
}

/// Where each of `tags` is, with the page at its top.
fn placesOf(bench: Bench, arena: Allocator, tags: []const []const u8) ![]const dvui.Rect.Physical {
    try bench.toTop();
    const places = try arena.alloc(dvui.Rect.Physical, tags.len);
    for (tags, places) |tag, *place| {
        const found = bench.tagged(tag) orelse {
            std.debug.print("{s} is not drawn\n", .{tag});
            return error.TagNotFound;
        };
        place.* = found.rect;
    }
    return places;
}

test "settings_keys: every value is on the page in the smallest window, and a choice moves nothing" {
    var wrong: usize = 0;
    for ([_][3]f32{ .{ 1280, 720, 1 }, .{ 642, 360, 1.75 } }) |window| {
        for (pages_of_keys) |page| {
            const bench: Bench = try .openIn(page, window[0], window[1], window[2]);
            defer bench.deinit();
            var arena_state: std.heap.ArenaAllocator = .init(allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            if (page == .rendering) {
                // A value of the file's own is there too.
                try bench.openWith(.rendering, .rendering, "{\"resolution\":{\"scale\":0.72,\"frame_rate\":144}}");
                try bench.press(rendering_page.more_tag);
            }
            const tags = try controlsOf(arena, page);
            const places = try placesOf(bench, arena, tags);
            const room = try bench.room();
            for (tags, places) |tag, place| {
                if (place.w > 0 and place.x >= room.x and place.x + place.w <= room.x + room.w) continue;
                std.debug.print("{d} x {d}: {s} is at {d:.0} to {d:.0}, and its page is {d:.0} to {d:.0}\n", .{ window[0], window[1], tag, place.x, place.x + place.w, room.x, room.x + room.w });
                wrong += 1;
            }
            for (std.enums.values(Setting)) |setting| {
                const info = setting.info();
                if (info.page != page) continue;
                const key = info.key orelse continue;
                const values: []const catalog.Choice = switch (key.control) {
                    .choices => |choices| choices,
                    .number => &.{ .{ .value = "77", .label = "" }, .{ .value = "", .label = "" } },
                    // Every press is the other one.
                    .toggle => &.{ .{ .value = "", .label = "" }, .{ .value = "", .label = "" } },
                };
                for (values) |value| {
                    try bench.use(setting, value.value);
                    for (tags, places, try placesOf(bench, arena, tags)) |tag, was, is| {
                        if (@abs(was.x - is.x) < 0.01 and @abs(was.y - is.y) < 0.01 and @abs(was.w - is.w) < 0.01 and @abs(was.h - is.h) < 0.01) continue;
                        std.debug.print("{d} x {d}: {t} \"{s}\" moves {s} from {d},{d} ({d} x {d}) to {d},{d} ({d} x {d})\n", .{ window[0], window[1], setting, value.value, tag, was.x, was.y, was.w, was.h, is.x, is.y, is.w, is.h });
                        wrong += 1;
                    }
                }
            }
        }
    }
    try expectEqual(@as(usize, 0), wrong);
}

test "settings_keys: what is behind More is out of sight until it is pressed, or the search or a mistake leads there" {
    const bench: Bench = try .open(.rendering);
    defer bench.deinit();
    const sheet = &bench.editor.scene.preview.settings_sheet;
    try expect(bench.tagged("rendering.sharpness") == null);
    for ([_]bool{ true, false }) |is_there| {
        try bench.pressDrawn(rendering_page.more_tag);
        try expectEqual(is_there, bench.tagged("rendering.sharpness") != null);
    }

    // The search's answer opens it, scrolled to and outlined.
    @memcpy(sheet.nav.query[0..9], "sharpness");
    try bench.editor.frames(3);
    try bench.editor.click(settings_nav.result_tags[0]);
    try bench.editor.frames(8);
    try expectEqual(Page.rendering, sheet.page);
    try expectEqual(Setting.sharpness, settings_rows.shown() orelse return error.NothingShown);
    try expect((bench.tagged("rendering.sharpness") orelse return error.TagNotFound).visible);

    // Open again it is shut, and a number behind it that cannot be saved is not
    // left out of sight.
    try bench.openAt(.rendering);
    try expect(bench.tagged("rendering.sharpness") == null);
    sheet.rendering_page.keys.set(.sharpness, "200");
    try bench.apply();
    try expect(bench.tagged("rendering.sharpness") != null);
}

test "settings_keys: Why is it slow? closes Settings and opens the performance panel on what costs the most" {
    const bench: Bench = try .open(.performance);
    defer bench.deinit();
    // The panel measures the picture, so there is one.
    bench.editor.scene.live_preview = true;
    const preview = &bench.editor.scene.preview;
    try expect(!preview.perf_overlay.open);
    try bench.press(performance_page.why_tag);
    try expect(!preview.settings_sheet.open);
    try expect(preview.perf_overlay.open);
    try expectEqual(.why, preview.perf_overlay.page);
    try bench.editor.frames(12);
    try expect(bench.tagged("perf.page.why") != null);
}

// ─── The rows alone, with no editor around them ─────────────────────────────

/// A game and its session.
const Game = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn create(git: bool) !Game {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        if (git) try test_project.createWithGit(root, "empty", "Rows") else {
            var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Rows", .{ .git = false });
            project.deinit();
        }
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Game) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// The caller frees it.
    fn file(self: *Game) ![]u8 {
        return self.session.project.readFile(allocator, "project.json", 1 << 20);
    }
};

test "settings_keys: what was applied is one checkpoint, and Undo gives the file back" {
    if (!test_project.hasGit()) return error.SkipZigTest;
    var game: Game = try .create(true);
    defer game.deinit();
    const before = try game.file();
    defer allocator.free(before);
    var keys: settings_keys.Keys(.rendering, &.{ .scene_size, .air_quality }) = .{};
    keys.show(game.session, allocator);
    keys.set(.scene_size, "50");
    keys.set(.air_quality, "high");
    try expect(keys.apply(game.session, allocator));
    preview_pane.commitDirectEdit(game.session, allocator, "Updated rendering settings");
    try expectEqual(@as(f32, 0.5), game.session.project.manifest().rendering.?.resolution.?.scale);

    const undone = try game.session.undoLastCheckpoint(allocator);
    defer Session.freeUndoResult(allocator, undone);
    const after = try game.file();
    defer allocator.free(after);
    try expectEqualStrings(before, after);
    keys.show(game.session, allocator);
    try expectEqualStrings("100", keys.text(.scene_size));
    try expectEqualStrings("auto", keys.text(.air_quality));
}

/// Every switch a page has is on in a file without its key, so another stands in
/// for one that is off, in the place of the first row.
fn withSwitch(setting: Setting) catalog.Info {
    if (setting != .scene_size) return setting.info();
    return .{ .page = .rendering, .name = "Smooth edges over time", .key = .{ .block = .rendering, .path = "post_process.taa", .control = .toggle } };
}

const Switches = struct {
    keys: settings_keys.KeysIn(.rendering, &.{.scene_size}, withSwitch) = .{},

    pub fn draw(self: *Switches) void {
        var root = ds.windowFrame(@src()).focused(true).draw();
        defer root.deinit();
        settings_rows.beginPage(480, false);
        var card = settings_rows.card(@src(), 0, null);
        defer card.end();
        _ = self.keys.row(@src(), &card, .scene_size);
    }
};

test "settings_keys: a key that is true or false is a switch, off in a file without it" {
    var game: Game = try .create(false);
    defer game.deinit();
    var harness = try harness_mod.openShared(allocator, 520, 200);
    defer harness.deinit();
    harness.fixed_clock = true;
    var body: Switches = .{};
    body.keys.show(game.session, allocator);
    try harness.settle(&body, 4);
    try expectEqualStrings("false", body.keys.text(.scene_size));
    try expect(!body.keys.apply(game.session, allocator));

    const place = harness.window().tags.get("rendering.scene_size") orelse return error.TagNotFound;
    for ([_]bool{ true, false }) |is_on| {
        try harness.clickAt(&body, place.rect.center().x, place.rect.center().y);
        try harness.settle(&body, 2);
        try expectEqualStrings(if (is_on) "true" else "false", body.keys.text(.scene_size));
        try expect(body.keys.apply(game.session, allocator));
        const rendering = game.session.project.manifest().rendering orelse return error.NoBlock;
        try expectEqual(is_on, rendering.post_process != null);
        if (rendering.post_process) |effects| try expect(effects.taa);
        body.keys.show(game.session, allocator);
    }
}

// ─── Both pages, with others at work on the same file ───────────────────────

/// `text` typed over what `setting`'s field has, a letter a frame.
fn typeByHand(bench: Bench, setting: Setting, text: []const u8) !void {
    var buffer: [80]u8 = undefined;
    try bench.press(try std.fmt.bufPrint(&buffer, "{t}.{t}", .{ setting.info().page, setting }));
    try bench.editor.frameWith(EverythingSelected{});
    for (0..text.len) |at| try bench.editor.frameWith(Typed{ .text = text[at .. at + 1] });
    try bench.editor.frames(2);
}

/// Why the page that is up wrote nothing.
fn problemOf(bench: Bench) []const u8 {
    const sheet = &bench.editor.scene.preview.settings_sheet;
    if (sheet.page == .performance) return sheet.performance_page.keys.problem;
    if (sheet.page == .network) return sheet.network_page.keys.problem;
    return if (sheet.rendering_page.problem.len > 0) sheet.rendering_page.problem else sheet.rendering_page.keys.problem;
}

/// What changed on disk is taken up, as the watcher's own thread does while the
/// editor runs.
fn takeUp(bench: Bench) !void {
    const watcher = bench.editor.session.watcher.?;
    watcher.scanOnce();
    watcher.scanOnce();
    _ = bench.editor.session.pump();
    try bench.editor.frames(2);
}

/// `bytes` written over project.json by another program, and taken up.
fn writeOutside(bench: Bench, arena: Allocator, bytes: []const u8) !void {
    const path = try std.fs.path.join(arena, &.{ bench.editor.root, "project.json" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    try takeUp(bench);
}

/// The keyboard into the sheet, as F6 moves it: one that no key opened leaves
/// the keyboard where it was.
fn intoSheet(bench: Bench) !void {
    bench.editor.scene.claim_window_keys = true;
    try bench.editor.press(.f6, .none);
    try bench.editor.frames(2);
    const window = bench.editor.harness.window();
    if (window.subwindows.focused_id == window.data().id) return error.KeyboardNotInTheSheet;
}

/// Which of `tags` has the keyboard: that control, or the field or the switch in
/// that cell.
fn keyboardAt(bench: Bench, tags: []const []const u8) ?usize {
    const window = bench.editor.harness.window();
    const panel = window.subwindows.focused() orelse return null;
    const id = panel.focused_widget_id orelse return null;
    var every = window.tags.map.iterator();
    while (every.next()) |entry| {
        if (!entry.value_ptr.used or entry.value_ptr.inner.id != id) continue;
        for (tags, 0..) |tag, index| {
            if (std.mem.eql(u8, tag, entry.key_ptr.*)) return index;
        }
        return null;
    }
    const stop = keyboard_focus.ringRect(window.tab_index.items, panel.id, id) orelse return null;
    for (tags, 0..) |tag, index| {
        const cell = (window.tags.get(tag) orelse continue).rect;
        if (cell.contains(stop.center())) return index;
    }
    return null;
}

/// Tab until the keyboard is on `tag`.
fn tabTo(bench: Bench, tag: []const u8) !void {
    for (0..200) |_| {
        if (keyboardAt(bench, &.{tag}) != null) return;
        try bench.editor.press(.tab, .none);
        try bench.editor.frames(1);
    }
    return error.KeyboardNeverReached;
}

test "settings_keys: every number typed is saved as it was meant or refused, and one that is refused writes nothing" {
    const bench: Bench = try .open(.performance);
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const new_game = try bench.file(arena);
    // `file` is null for what must be refused.
    const Entry = struct { setting: Setting, text: []const u8, file: ?[]const u8 };
    var wrong: usize = 0;
    for ([_]Entry{
        .{ .setting = .frame_budget, .text = " 33.3 ", .file = "{\"budget_ms\":33.3}" },
        .{ .setting = .frame_budget, .text = "1", .file = "{\"budget_ms\":1}" },
        .{ .setting = .frame_budget, .text = "1000", .file = "{\"budget_ms\":1000}" },
        .{ .setting = .frame_budget, .text = "1e2", .file = "{\"budget_ms\":100}" },
        .{ .setting = .frame_budget, .text = "16.60", .file = "none" },
        .{ .setting = .frame_budget, .text = "16,6", .file = null },
        .{ .setting = .frame_budget, .text = "8.3 ms", .file = null },
        .{ .setting = .frame_budget, .text = "nan", .file = null },
        .{ .setting = .frame_budget, .text = "inf", .file = null },
        .{ .setting = .frame_budget, .text = "1e30", .file = null },
        .{ .setting = .frame_budget, .text = "-5", .file = null },
        .{ .setting = .frame_budget, .text = "0", .file = null },
        .{ .setting = .frame_budget, .text = "1000.1", .file = null },
        .{ .setting = .memory_budget, .text = " 512 ", .file = "{\"memory_budget_mb\":512}" },
        .{ .setting = .memory_budget, .text = "16", .file = "{\"memory_budget_mb\":16}" },
        .{ .setting = .memory_budget, .text = "262144", .file = "{\"memory_budget_mb\":262144}" },
        .{ .setting = .memory_budget, .text = "262145", .file = null },
        .{ .setting = .memory_budget, .text = "0", .file = null },
        .{ .setting = .memory_budget, .text = "-1", .file = null },
        .{ .setting = .memory_budget, .text = "512 MB", .file = null },
        .{ .setting = .memory_budget, .text = "nan", .file = null },
        .{ .setting = .memory_budget, .text = "1e30", .file = null },
        .{ .setting = .effects_budget, .text = "0", .file = "{\"effects_ms\":0}" },
        .{ .setting = .effects_budget, .text = "1000", .file = "{\"effects_ms\":1000}" },
        .{ .setting = .effects_budget, .text = "1000.1", .file = null },
        .{ .setting = .download_budget, .text = "0.1", .file = "{\"download_budget_mb\":0.1}" },
        .{ .setting = .download_budget, .text = "262144", .file = "{\"download_budget_mb\":262144}" },
        .{ .setting = .download_budget, .text = "0.05", .file = null },
        .{ .setting = .least_scene_size, .text = "33", .file = "{\"resolution\":{\"min_scale\":0.33}}" },
        .{ .setting = .least_scene_size, .text = "100", .file = "{\"resolution\":{\"min_scale\":1}}" },
        .{ .setting = .least_scene_size, .text = "32.9", .file = null },
        .{ .setting = .least_scene_size, .text = "101", .file = null },
        .{ .setting = .least_scene_size, .text = "nan", .file = null },
        .{ .setting = .most_scene_size, .text = "200", .file = "{\"resolution\":{\"max_scale\":2}}" },
        .{ .setting = .most_scene_size, .text = "200.1", .file = null },
        .{ .setting = .most_scene_size, .text = "49", .file = null },
        .{ .setting = .most_scene_size, .text = "1e30", .file = null },
        .{ .setting = .sharpness, .text = "0", .file = "{\"resolution\":{\"sharpness\":0}}" },
        .{ .setting = .sharpness, .text = "100", .file = "{\"resolution\":{\"sharpness\":1}}" },
        .{ .setting = .sharpness, .text = "12.5", .file = "{\"resolution\":{\"sharpness\":0.125}}" },
        .{ .setting = .sharpness, .text = "-1", .file = null },
        .{ .setting = .sharpness, .text = "100.5", .file = null },
        .{ .setting = .texture_budget, .text = "1", .file = "{\"textures\":{\"budget_mb\":1}}" },
        .{ .setting = .texture_budget, .text = "1048576", .file = "{\"textures\":{\"budget_mb\":1048576}}" },
        .{ .setting = .texture_budget, .text = "1e3", .file = "{\"textures\":{\"budget_mb\":1000}}" },
        .{ .setting = .texture_budget, .text = "2048", .file = "none" },
        .{ .setting = .texture_budget, .text = "-1", .file = null },
        .{ .setting = .texture_budget, .text = "nan", .file = null },
        .{ .setting = .texture_budget, .text = "inf", .file = null },
        .{ .setting = .player_traffic, .text = "1.2e4", .file = "{\"bytes_per_second\":12000}" },
        .{ .setting = .player_traffic, .text = "35000", .file = "{\"bytes_per_second\":35000}" },
        .{ .setting = .player_traffic, .text = "35001", .file = null },
        .{ .setting = .player_traffic, .text = "9000.5", .file = null },
        .{ .setting = .told_distance, .text = "12.5", .file = "{\"relevance\":12.5}" },
        .{ .setting = .told_distance, .text = "100001", .file = null },
        .{ .setting = .told_distance, .text = "inf", .file = null },
        .{ .setting = .cover_time, .text = "1000", .file = "{\"cover_ms\":1000}" },
        .{ .setting = .cover_time, .text = "-1", .file = null },
        // What the host does by itself is not the same as saying it.
        .{ .setting = .look_back, .text = "500", .file = "{\"rewind_max_ms\":500}" },
        .{ .setting = .look_back, .text = "0", .file = "{\"rewind_max_ms\":0}" },
        .{ .setting = .look_back, .text = "nan", .file = null },
    }) |typed| {
        const info = typed.setting.info();
        try bench.editor.session.project.replaceManifest(new_game);
        try bench.openAt(info.page);
        try typeByHand(bench, typed.setting, typed.text);
        try bench.apply();
        const says = try bench.says(arena, info.key.?.block);
        const problem = problemOf(bench);
        const right = if (typed.file) |wanted| std.mem.eql(u8, wanted, says) and problem.len == 0 else std.mem.eql(u8, new_game, try bench.file(arena)) and problem.len > 0;
        if (right) continue;
        std.debug.print("{t} \"{s}\": the file says {s}, the page \"{s}\"\n", .{ typed.setting, typed.text, says, problem });
        wrong += 1;
    }
    try expectEqual(@as(usize, 0), wrong);
}

test "settings_keys: a save that fails is said, and the same press saves once it can" {
    const Change = struct { page: Page, setting: Setting, value: []const u8, block: Block, says: []const u8 };
    for ([_]Change{
        .{ .page = .rendering, .setting = .scene_size, .value = "50", .block = .rendering, .says = "{\"resolution\":{\"scale\":0.5}}" },
        .{ .page = .performance, .setting = .frame_budget, .value = "8.3", .block = .perf, .says = "{\"budget_ms\":8.3}" },
        .{ .page = .network, .setting = .lockstep_rate, .value = "30", .block = .net, .says = "{\"tick_rate\":30}" },
    }) |change| {
        errdefer std.debug.print("at {t}\n", .{change.page});
        const bench: Bench = try .open(change.page);
        defer bench.deinit();
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const preview = &bench.editor.scene.preview;
        try bench.use(change.setting, change.value);
        const good = try bench.file(arena);
        const path = try std.fs.path.join(arena, &.{ bench.editor.root, "project.json" });
        const edits = preview.direct_edits.count();
        try std.Io.Dir.cwd().deleteFile(std.testing.io, path);
        try bench.apply();
        try expect(problemOf(bench).len > 0);
        try expectEqual(edits, preview.direct_edits.count());
        try expect(preview.settings_sheet.changedPages().contains(change.page));
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = good });
        try bench.apply();
        try expectEqualStrings("", problemOf(bench));
        try expectEqualStrings(change.says, try bench.says(arena, change.block));
        try expectEqual(edits + 1, preview.direct_edits.count());
    }
}

test "settings_keys: while a match is live the page says so and writes nothing, and the same press saves after it" {
    const network = try sim_network.SimNetwork.create(allocator, 2, .{}, 1);
    defer network.destroy();
    const bench: Bench = try .open(.network);
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const session = bench.editor.session;
    const before = try bench.file(arena);
    session.net_live = try live_mod.Live.host(allocator, std.testing.io, session, network.transport(0), null, .{ .model = .state_sync, .expected_players = 2 });
    try bench.use(.lockstep_rate, "30");
    try bench.apply();
    try expectEqualStrings(settings_keys.while_live, problemOf(bench));
    try expectEqualStrings(before, try bench.file(arena));
    net_ops.leave(session);
    try bench.apply();
    try expectEqualStrings("", problemOf(bench));
    try expectEqualStrings("{\"tick_rate\":30}", try bench.says(arena, .net));
}

test "settings_keys: the farthest look back is Auto until somebody says it, whatever else is saved" {
    const bench: Bench = try .open(.network);
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const keys = &bench.editor.scene.preview.settings_sheet.network_page.keys;
    const Before = struct { block: []const u8, host: []const u8, after: []const u8 };
    for ([_]Before{
        .{ .block = "{}", .host = "\"rewind_max_ms\": 500", .after = "{\"cover_ms\":90}" },
        .{ .block = "{\"fair_hits\":true}", .host = "\"rewind_max_ms\": 700", .after = "{\"fair_hits\":true,\"cover_ms\":90}" },
    }) |before| {
        try bench.openWith(.network, .net, before.block);
        try expect(std.mem.indexOf(u8, try bench.editor.session.ops().getNetSettings(arena), before.host) != null);
        try expectEqualStrings("", keys.text(.look_back));
        try bench.use(.cover_time, "90");
        try bench.apply();
        try expectEqualStrings(before.after, try bench.says(arena, .net));
        try expectEqualStrings("", keys.text(.look_back));
    }
}

/// Whether the page that is up shows `words`.
fn showsWords(bench: Bench, words: []const u8) !bool {
    bench.editor.scene.pass = .only;
    var lint = try bench.editor.harness.lintUi(bench.editor.scene, allocator);
    defer lint.dump.deinit();
    defer lint.findings.deinit();
    for (lint.dump.frame.widgets) |*widget| {
        if (widget.visible and std.mem.indexOf(u8, widget.text, words) != null) return true;
    }
    return false;
}

test "settings_keys: the time a picture may take says how many pictures that is, as it is typed" {
    const bench: Bench = try .open(.performance);
    defer bench.deinit();
    try expect(try showsWords(bench, "60 pictures a second."));
    const Said = struct { typed: []const u8, says: []const u8 };
    for ([_]Said{ .{ .typed = "33.3", .says = "30 pictures a second." }, .{ .typed = "5000", .says = "Use 1 to 1000." } }) |said| {
        try typeByHand(bench, .frame_budget, said.typed);
        try expect(try showsWords(bench, said.says));
        try expect(!try showsWords(bench, "60 pictures a second."));
    }
}

test "settings_keys: a look behind More is no change" {
    const bench: Bench = try .open(.rendering);
    defer bench.deinit();
    try bench.press(rendering_page.more_tag);
    try expect(bench.tagged("rendering.sharpness") != null);
    try expect(!bench.editor.scene.preview.settings_sheet.changedPages().contains(.rendering));
}

test "settings_keys: Over time the file names is there again with the first smaller size" {
    const bench: Bench = try .open(.rendering);
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try bench.openWith(.rendering, .rendering, "{\"resolution\":{\"scale\":0.5,\"upscaler\":\"temporal\"}}");
    try bench.use(.scene_size, "100");
    try bench.use(.scene_size, "50");
    try expect(!bench.editor.scene.preview.settings_sheet.changedPages().contains(.rendering));
    try bench.use(.scene_size, "100");
    try bench.use(.scene_size, "80");
    try bench.apply();
    try expectEqualStrings("{\"resolution\":{\"scale\":0.8,\"upscaler\":\"temporal\"}}", try bench.says(arena, .rendering));
}

test "settings_keys: a rate held and let go again leaves Over time as it was chosen" {
    const bench: Bench = try .open(.rendering);
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try bench.use(.upscaler, "temporal");
    try bench.apply();
    const chosen = try bench.says(arena, .rendering);
    try bench.use(.held_frame_rate, "60");
    try bench.apply();
    try bench.use(.held_frame_rate, "0");
    try bench.apply();
    try expectEqualStrings(chosen, try bench.says(arena, .rendering));
}

test "settings_keys: a value pressed or typed that is there already changes nothing" {
    const bench: Bench = try .open(.rendering);
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sheet = &bench.editor.scene.preview.settings_sheet;
    const Same = struct { setting: Setting, value: []const u8 };
    var wrong: usize = 0;
    for ([_][]const u8{ "{\"resolution\":{\"upscaler\":\"temporal\"}}", "{\"resolution\":{\"upscaler\":\"spatial\"}}", "{\"resolution\":{\"upscaler\":\"temporal\",\"frame_rate\":60}}" }) |before| {
        for ([_]Same{
            .{ .setting = .held_frame_rate, .value = "" },
            .{ .setting = .least_scene_size, .value = "50" },
            .{ .setting = .most_scene_size, .value = "100" },
            .{ .setting = .sharpness, .value = "50" },
            .{ .setting = .air_quality, .value = "auto" },
        }) |same| {
            try bench.openWith(.rendering, .rendering, before);
            const value = if (same.value.len > 0) same.value else try arena.dupe(u8, sheet.rendering_page.keys.text(.held_frame_rate));
            if (same.setting.info().key.?.control == .number) try typeByHand(bench, same.setting, value) else try bench.use(same.setting, value);
            const marked = sheet.changedPages().contains(.rendering);
            try bench.apply();
            const after = try bench.says(arena, .rendering);
            const right = !marked and std.mem.eql(u8, before, after);
            if (right) continue;
            std.debug.print("{s}, {t} \"{s}\" again: marked as changed: {}, applied: {s}\n", .{ before, same.setting, value, marked, after });
            wrong += 1;
        }
    }
    try expectEqual(@as(usize, 0), wrong);
}

test "settings_keys: a file somebody formatted keeps every byte until something is applied, and has the tool's after" {
    const bench: Bench = try .open(.rendering);
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const session = bench.editor.session;
    const sheet = &bench.editor.scene.preview.settings_sheet;
    const new_game = try bench.file(arena);
    const rest = new_game[(std.mem.indexOfScalar(u8, new_game, '{') orelse return error.NoObject) + 1 ..];
    const formatted = try std.mem.concat(arena, u8, &.{
        "{\n  \"rendering\" : { \"resolution\":{\"scale\" : 0.50, \"note\":\"mine\"},\n\t\"post_process\":{ \"bloom\": 3.0e-1, \"later\": [1, 2.50] }, \"later\": null },\n",
        "  \"perf\": {\"budget_ms\": 33.30, \"later\": 1e3},\n  \"serial\": 12345678901234567890,",
        rest,
    });
    const by_hand = try std.mem.replaceOwned(u8, arena, formatted, "\n", "\r\n");
    try session.project.replaceManifest(by_hand);
    try expectEqualStrings(by_hand, try bench.file(arena));

    // Every page looked at, Apply pressed where nothing was changed, and shut.
    for (std.enums.values(Page)) |page| {
        try bench.openAt(page);
        try expectEqual(page, sheet.page);
        try expect(!sheet.changedPages().contains(page));
    }
    for (pages_of_keys) |page| {
        try bench.openAt(page);
        try bench.apply();
    }
    try bench.editor.press(.escape, .none);
    try bench.editor.frames(3);
    try expect(!sheet.open);
    try expectEqualStrings(by_hand, try bench.file(arena));
    // Shut with a change that was not applied: it is gone, and nothing is written.
    try bench.openAt(.rendering);
    try bench.use(.scene_size, "67");
    try bench.editor.press(.escape, .none);
    try bench.editor.frames(3);
    try expect(!sheet.open);
    try expectEqualStrings(by_hand, try bench.file(arena));
    try bench.openAt(.rendering);
    try expectEqualStrings("50", sheet.rendering_page.keys.text(.scene_size));

    var wrong: usize = 0;
    const Change = struct { setting: Setting, value: []const u8, patch: []const u8 };
    for ([_]Change{
        .{ .setting = .scene_size, .value = "80", .patch = "{\"resolution\":{\"scale\":0.8}}" },
        .{ .setting = .scene_size, .value = "100", .patch = "{\"resolution\":{\"scale\":null}}" },
        .{ .setting = .air_quality, .value = "high", .patch = "{\"air_quality\":\"high\"}" },
        .{ .setting = .frame_budget, .value = "16.6", .patch = "{\"budget_ms\":null}" },
        .{ .setting = .memory_budget, .value = "512", .patch = "{\"memory_budget_mb\":512}" },
    }) |change| {
        const info = change.setting.info();
        try session.project.replaceManifest(by_hand);
        try tell(session, info.key.?.block, change.patch);
        const told = try bench.file(arena);
        try session.project.replaceManifest(by_hand);
        try bench.openAt(info.page);
        try bench.use(change.setting, change.value);
        try bench.apply();
        const applied = try bench.file(arena);
        const same = std.mem.eql(u8, told, applied);
        if (same) continue;
        std.debug.print("{t} \"{s}\"\nthe tool:\n{s}\nthe page:\n{s}\n", .{ change.setting, change.value, told, applied });
        wrong += 1;
    }
    try expectEqual(@as(usize, 0), wrong);
}

test "settings_keys: what is applied while the game plays does not stop it, and stays after Stop" {
    const bench: Bench = try .open(.rendering);
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const session = bench.editor.session;
    try session.ops().setPlayState(.playing);
    try bench.editor.frames(20);
    const played = session.elapsed;
    try bench.openAt(.rendering);
    try bench.use(.scene_size, "50");
    try bench.apply();
    try expect(session.play_state == .playing);
    try bench.openAt(.performance);
    try bench.use(.frame_budget, "33.3");
    try bench.apply();
    try expect(session.play_state == .playing);
    try expect(played > 0 and session.elapsed > played);
    try expectEqual(@as(f64, 33.3), session.perf.budget_ms);
    try session.ops().setPlayState(.stopped);
    try bench.editor.frames(4);
    try expectEqualStrings("{\"resolution\":{\"scale\":0.5}}", try bench.says(arena, .rendering));
    try expectEqualStrings("{\"budget_ms\":33.3}", try bench.says(arena, .perf));
    try expectEqual(@as(f64, 33.3), session.perf.budget_ms);
    try expect(session.project.manifest().rendering.?.resolution.?.scale == 0.5);
}

test "settings_keys: two windows on one project keep each other's settings" {
    var game: Game = try .create(false);
    defer game.deinit();
    const other = try Session.open(allocator, blocking_io.io(), game.root);
    defer other.deinit();
    const Sizes = settings_keys.Keys(.rendering, &.{ .scene_size, .air_quality });
    var here: Sizes = .{};
    var there: Sizes = .{};
    var budgets: settings_keys.Keys(.perf, &.{.frame_budget}) = .{};
    here.show(game.session, allocator);
    there.show(other, allocator);
    budgets.show(other, allocator);
    here.set(.scene_size, "50");
    try expect(here.apply(game.session, allocator));
    there.set(.air_quality, "high");
    try expect(there.apply(other, allocator));
    budgets.set(.frame_budget, "33.3");
    try expect(budgets.apply(other, allocator));
    const after = try game.file();
    defer allocator.free(after);
    for ([_][]const u8{ "\"scale\": 0.5", "\"air_quality\": \"high\"", "\"budget_ms\": 33.3" }) |line| {
        try expect(std.mem.indexOf(u8, after, line) != null);
    }
}

/// The bench over a project that has a history.
fn benchWithHistory() !Bench {
    const editor = try allocator.create(blur.Editor);
    editor.tmp = std.testing.tmpDir(.{});
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try editor.tmp.dir.realPath(std.testing.io, &buffer);
    editor.root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    try test_project.createWithGit(editor.root, "empty", "Rows");
    editor.session = try Session.open(allocator, blocking_io.io(), editor.root);
    editor.harness = try harness_mod.openShared(allocator, 1280, 720);
    editor.harness.scale = 1;
    editor.harness.fixed_clock = true;
    editor.scene = try ui_dump.Scene.create(allocator, &editor.harness, editor.session);
    editor.scene.title_bar = true;
    editor.store = .{ .allocator = allocator, .path = null, .current = .{}, .saved = .{} };
    editor.scene.preview.settings_store = &editor.store;
    try editor.session.loadDefaultScene();
    editor.harness.drawn = false;
    editor.scene.live_preview = false;
    try editor.frames(4);
    return .{ .editor = editor };
}

/// The search's answer `index` for `word`, scrolled into sight and pressed.
fn pickFound(bench: Bench, word: []const u8, index: usize) !void {
    const nav = &bench.editor.scene.preview.settings_sheet.nav;
    nav.query = @splat(0);
    @memcpy(nav.query[0..word.len], word);
    try bench.editor.frames(3);
    const list = (bench.tagged("settings.results") orelse return error.TagNotFound).rect;
    const answer = (bench.tagged(settings_nav.result_tags[index]) orelse return error.TagNotFound).rect;
    const scale = bench.editor.harness.scale;
    if (answer.y + answer.h > list.y + list.h) {
        nav.found_scroll.viewport.y = std.math.clamp((answer.y - list.y) / scale, 0, nav.found_scroll.scrollMax(.vertical));
        try bench.editor.frames(3);
    }
    // An answer with a long help is taller than the smallest window's list: the
    // middle of what shows of it.
    const there = (bench.tagged(settings_nav.result_tags[index]) orelse return error.TagNotFound).rect;
    try bench.editor.clickAt(list.intersect(there).center());
    try bench.editor.frames(10);
}

test "settings_keys: what the agent wrote of the size while the page was open stays" {
    const bench: Bench = try .open(.rendering);
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Meanwhile = struct { setting: Setting, value: []const u8, agent: []const u8, after: []const u8 };
    for ([_]Meanwhile{
        .{ .setting = .scene_size, .value = "100", .agent = "{\"resolution\":{\"frame_rate\":60}}", .after = "{\"resolution\":{\"frame_rate\":60}}" },
        .{ .setting = .scene_size, .value = "80", .agent = "{\"resolution\":{\"upscaler\":\"spatial\"}}", .after = "{\"resolution\":{\"scale\":0.8,\"upscaler\":\"spatial\"}}" },
        .{ .setting = .held_frame_rate, .value = "60", .agent = "{\"resolution\":null}", .after = "{\"resolution\":{\"frame_rate\":60}}" },
        .{ .setting = .air_quality, .value = "high", .agent = "{\"resolution\":{\"scale\":2},\"air_quality\":\"low\"}", .after = "{\"resolution\":{\"scale\":2},\"air_quality\":\"high\"}" },
    }) |meanwhile| {
        try bench.openWith(.rendering, .rendering, "{\"resolution\":{\"scale\":0.5}}");
        try bench.use(meanwhile.setting, meanwhile.value);
        try tell(bench.editor.session, .rendering, meanwhile.agent);
        try bench.editor.frames(2);
        try bench.apply();
        try expectEqualStrings(meanwhile.after, try bench.says(arena, .rendering));
    }
}

test "settings_keys: Over time stays while its sharpness is tried out" {
    const bench: Bench = try .open(.rendering);
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try bench.use(.upscaler, "temporal");
    try bench.apply();
    for ([_][]const u8{ "80", "50" }) |sharpness| {
        try bench.use(.sharpness, sharpness);
        try bench.apply();
    }
    try expectEqualStrings("{\"resolution\":{\"upscaler\":\"temporal\"}}", try bench.says(arena, .rendering));
}

test "settings_keys: only the effect that was changed is written, as it was typed" {
    const bench: Bench = try .open(.rendering);
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Effect = struct { before: []const u8, tag: []const u8 = "rendering.exposure", typed: []const u8 = "", agent: []const u8 = "", after: []const u8 };
    var wrong: usize = 0;
    for ([_]Effect{
        .{ .before = "{\"post_process\":{\"bloom\":0.1}}", .typed = "1.5", .after = "{\"post_process\":{\"bloom\":0.1,\"exposure\":1.5}}" },
        .{ .before = "{\"post_process\":{\"bloom\":0.1}}", .typed = "1.5", .agent = "{\"post_process\":{\"bloom\":0.3,\"ssao\":0.4}}", .after = "{\"post_process\":{\"bloom\":0.3,\"ssao\":0.4,\"exposure\":1.5}}" },
        .{ .before = "{\"post_process\":{\"bloom\":0.1}}", .tag = "rendering.saturation", .typed = "1.1", .after = "{\"post_process\":{\"bloom\":0.1,\"saturation\":1.1}}" },
        .{ .before = "{\"post_process\":{\"bloom\":0.1}}", .tag = "rendering.enabled", .after = "{\"post_process\":{\"bloom\":0.1,\"enabled\":false}}" },
        .{ .before = "{}", .tag = "rendering.enabled", .after = "{\"post_process\":{}}" },
    }) |effect| {
        try bench.openWith(.rendering, .rendering, effect.before);
        if (effect.typed.len > 0) try bench.enter(effect.tag, effect.typed) else try bench.press(effect.tag);
        if (effect.agent.len > 0) try tell(bench.editor.session, .rendering, effect.agent);
        try bench.editor.frames(2);
        try bench.apply();
        const after = try bench.says(arena, .rendering);
        const right = std.mem.eql(u8, effect.after, after);
        if (right) continue;
        std.debug.print("{s}, {s} \"{s}\", the agent {s}: {s}\n", .{ effect.before, effect.tag, effect.typed, effect.agent, after[0..@min(after.len, 160)] });
        wrong += 1;
    }
    try expectEqual(@as(usize, 0), wrong);
}

test "settings_keys: a broken file under an open page is not written over, but for a budget that is no budget" {
    const Used = struct { page: Page, setting: Setting, value: []const u8 };
    for ([_]Used{
        .{ .page = .rendering, .setting = .air_quality, .value = "high" },
        .{ .page = .performance, .setting = .frame_budget, .value = "8.3" },
        .{ .page = .network, .setting = .lockstep_rate, .value = "30" },
    }) |used| {
        const page = used.page;
        const bench: Bench = try .open(page);
        defer bench.deinit();
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const good = try bench.file(arena);
        const rest = good[(std.mem.indexOfScalar(u8, good, '{') orelse return error.NoObject) + 1 ..];
        const Broken = struct { what: []const u8, bytes: []const u8 };
        for ([_]Broken{
            .{ .what = "perf is 3", .bytes = try std.mem.concat(arena, u8, &.{ "{\n  \"perf\": 3,", rest }) },
            .{ .what = "resolution is \"high\"", .bytes = try std.mem.concat(arena, u8, &.{ "{\n  \"rendering\": {\"resolution\": \"high\"},", rest }) },
            .{ .what = "scale is 9", .bytes = try std.mem.concat(arena, u8, &.{ "{\n  \"rendering\": {\"resolution\": {\"scale\": 9}},", rest }) },
            .{ .what = "cut in half", .bytes = good[0 .. good.len / 2] },
            .{ .what = "empty", .bytes = "" },
        }, 0..) |broken, index| {
            errdefer std.debug.print("at {t}, {s}\n", .{ page, broken.what });
            try writeOutside(bench, arena, good);
            try bench.openAt(page);
            try bench.use(used.setting, used.value);
            try writeOutside(bench, arena, broken.bytes);
            try bench.apply();
            if (page == .performance and index == 0) {
                try expectEqualStrings("{\"budget_ms\":8.3}", try bench.says(arena, .perf));
                continue;
            }
            try expectEqualStrings(broken.bytes, try bench.file(arena));
            try expect(problemOf(bench).len > 0);
        }
    }
}

test "settings_keys: an open page follows Undo, and so does what the game is held to" {
    if (!test_project.hasGit()) return error.SkipZigTest;
    const bench = try benchWithHistory();
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const session = bench.editor.session;
    const sheet = &bench.editor.scene.preview.settings_sheet;
    const new_game = try bench.file(arena);
    try bench.openAt(.rendering);
    try bench.use(.scene_size, "50");
    try bench.apply();
    preview_pane.commitDirectEdit(session, allocator, "Updated rendering settings");
    try bench.openAt(.performance);
    try bench.use(.frame_budget, "33.3");
    try bench.apply();
    preview_pane.commitDirectEdit(session, allocator, "Updated performance settings");
    try expectEqual(@as(f64, 33.3), session.perf.budget_ms);

    // The budget first, then the size.
    for (0..2) |_| {
        const undone = try session.undoLastCheckpoint(allocator);
        defer Session.freeUndoResult(allocator, undone);
        try takeUp(bench);
    }
    try expectEqualStrings(new_game, try bench.file(arena));
    try expectEqualStrings("100", sheet.rendering_page.keys.text(.scene_size));
    try expectEqualStrings("16.6", sheet.performance_page.keys.text(.frame_budget));
    try expectEqual(@as(f64, 16.6), session.perf.budget_ms);
    try expectEqual(@as(usize, 0), sheet.changedPages().count());
}

/// Whether `shown` is `name`, on one line or on several: a narrow column's lines
/// are ended by the page itself (`theme_dvui.words`).
fn sameWords(shown: []const u8, name: []const u8) bool {
    if (shown.len != name.len) return false;
    for (shown, name) |one, other| {
        if (one != other and !(one == '\n' and other == ' ')) return false;
    }
    return true;
}

/// Whether the name of `setting`'s row is in sight on the page that is up. Says
/// where it is when it is not.
fn nameInSight(bench: Bench, setting: Setting) !bool {
    const room = try bench.room();
    bench.editor.scene.pass = .only;
    var lint = try bench.editor.harness.lintUi(bench.editor.scene, allocator);
    defer lint.dump.deinit();
    defer lint.findings.deinit();
    for (lint.dump.frame.widgets) |*widget| {
        if (!sameWords(widget.text, setting.info().name)) continue;
        const at = widget.physical;
        if (at.x >= room.x and at.y >= room.y - 1 and at.y + at.h <= room.y + room.h + 1) return true;
        std.debug.print("\"{s}\" is at {d:.0} to {d:.0}, and the page shows {d:.0} to {d:.0}\n", .{ widget.text, at.y, at.y + at.h, room.y, room.y + room.h });
    }
    return false;
}

test "settings_keys: what somebody types into the search leads to a row whose name is in sight" {
    var wrong: usize = 0;
    var looked: usize = 0;
    for ([_][3]f32{ .{ 1280, 720, 1 }, .{ 642, 360, 1.75 } }) |window| {
        const bench: Bench = try .openIn(.window, window[0], window[1], window[2]);
        defer bench.deinit();
        const sheet = &bench.editor.scene.preview.settings_sheet;
        for ([_][]const u8{ "resolution", "frame rate", "fps", "budget", "size", "sharp", "smooth", "fog", "slow", "download", "snow", "online" }) |word| {
            const found = catalog.find(word, .project);
            for (found.slice(), 0..) |setting, index| {
                const page = setting.info().page;
                if (std.mem.indexOfScalar(Page, &pages_of_keys, page) == null) continue;
                errdefer std.debug.print("at \"{s}\", {t}\n", .{ word, setting });
                try bench.openAt(.window);
                try pickFound(bench, word, index);
                looked += 1;
                const outlined = settings_rows.shown();
                if (sheet.page == page and outlined != null and outlined.? == setting and try nameInSight(bench, setting)) continue;
                std.debug.print("{d} x {d}: \"{s}\" leads to {t}, with {?t} outlined, and not to {t}\n", .{ window[0], window[1], word, sheet.page, outlined, setting });
                wrong += 1;
            }
        }
    }
    try expect(looked > 20);
    try expectEqual(@as(usize, 0), wrong);
}

test "settings_keys: Tab reaches every control of these pages, and what has the keyboard is in sight" {
    var wrong: usize = 0;
    for ([_][3]f32{ .{ 1280, 720, 1 }, .{ 642, 360, 1.75 } }) |window| {
        for (pages_of_keys) |page| {
            const bench: Bench = try .openIn(page, window[0], window[1], window[2]);
            defer bench.deinit();
            var arena_state: std.heap.ArenaAllocator = .init(allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var tags: std.ArrayList([]const u8) = .empty;
            if (page == .rendering) {
                try bench.openWith(.rendering, .rendering, "{\"resolution\":{\"scale\":0.72,\"frame_rate\":144}}");
                try bench.press(rendering_page.more_tag);
                try bench.toTop();
                try tags.appendSlice(arena, &.{ "rendering.scene_size.own", "rendering.held_frame_rate.own", "rendering.fxaa", "rendering.tonemap.aces" });
            }
            try tags.appendSlice(arena, try controlsOf(arena, page));
            const on_page = tags.items.len;
            for ([_][]const u8{ "reset", "apply" }) |name| try tags.append(arena, try std.fmt.allocPrint(arena, "{t}.{s}", .{ page, name }));
            const reached = try arena.alloc(bool, tags.items.len);
            @memset(reached, false);
            // The press on More has given the sheet the keyboard already.
            if (page != .rendering) try intoSheet(bench);
            var first: ?dvui.Id = null;
            var hidden: usize = 0;
            for (0..200) |_| {
                try bench.editor.press(.tab, .none);
                try bench.editor.frames(3);
                const panel = bench.editor.harness.window().subwindows.focused() orelse return error.NoPanel;
                const id = panel.focused_widget_id orelse continue;
                if (first) |start| {
                    if (id == start) break;
                } else first = id;
                const at = keyboardAt(bench, tags.items) orelse continue;
                reached[at] = true;
                if (at >= on_page) continue;
                const there = (bench.tagged(tags.items[at]) orelse return error.TagNotFound).rect;
                const room = try bench.room();
                if (there.y >= room.y - 1 and there.y + there.h <= room.y + room.h + 1) continue;
                std.debug.print("{d} x {d}: {s} has the keyboard at {d:.0} to {d:.0}, and the page shows {d:.0} to {d:.0}\n", .{ window[0], window[1], tags.items[at], there.y, there.y + there.h, room.y, room.y + room.h });
                hidden += 1;
            }
            for (tags.items, reached) |tag, was| {
                if (was) continue;
                std.debug.print("{d} x {d}: Tab never stops on {s}\n", .{ window[0], window[1], tag });
                wrong += 1;
            }
            wrong += hidden;
        }
    }
    try expectEqual(@as(usize, 0), wrong);
}

test "settings_keys: a size, a number behind More, Apply and the way out, with keys alone" {
    for ([_][3]f32{ .{ 1280, 720, 1 }, .{ 642, 360, 1.75 } }) |window| {
        const bench: Bench = try .openIn(.rendering, window[0], window[1], window[2]);
        defer bench.deinit();
        errdefer std.debug.print("at {d} x {d}\n", .{ window[0], window[1] });
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const sheet = &bench.editor.scene.preview.settings_sheet;
        try intoSheet(bench);
        try tabTo(bench, "rendering.scene_size.50");
        try bench.editor.press(.space, .none);
        try bench.editor.frames(2);
        try expectEqualStrings("50", sheet.rendering_page.keys.text(.scene_size));
        try tabTo(bench, "rendering.held_frame_rate.60");
        try bench.editor.press(.enter, .none);
        try bench.editor.frames(2);
        try expectEqualStrings("60", sheet.rendering_page.keys.text(.held_frame_rate));
        try tabTo(bench, rendering_page.more_tag);
        try bench.editor.press(.enter, .none);
        try bench.editor.frames(2);
        try expect(bench.tagged("rendering.sharpness") != null);
        try tabTo(bench, "rendering.sharpness");
        try bench.editor.frameWith(EverythingSelected{});
        for ([_][]const u8{ "3", "0" }) |letter| try bench.editor.frameWith(Typed{ .text = letter });
        try bench.editor.frames(2);
        try tabTo(bench, "rendering.apply");
        try bench.editor.press(.enter, .none);
        try bench.editor.frames(3);
        const says = try bench.says(arena, .rendering);
        try expectEqualStrings("{\"resolution\":{\"scale\":0.5,\"frame_rate\":60,\"sharpness\":0.3}}", says);
        try bench.editor.press(.escape, .none);
        try bench.editor.frames(3);
        try expect(!sheet.open);
    }
}

test "settings_keys: how the agent has a smaller scene filled stays, whoever gives up Over time meanwhile" {
    const bench: Bench = try .open(.rendering);
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const spatial = "{\"resolution\":{\"upscaler\":\"spatial\"}}";
    const Meanwhile = struct { before: []const u8, setting: Setting = .scene_size, value: []const u8 = "100", agent: []const u8 = spatial, after: []const u8 = spatial };
    for ([_]Meanwhile{
        // The page itself, with a smaller size that was given up.
        .{ .before = "{\"resolution\":{\"scale\":0.5}}" },
        .{ .before = "{\"resolution\":{\"scale\":0.5,\"upscaler\":\"temporal\"}}" },
        // A person, with a second press on it.
        .{ .before = "{\"resolution\":{\"upscaler\":\"temporal\"}}", .setting = .upscaler, .value = "temporal" },
        // What the row showed still goes, whatever else was written.
        .{ .before = "{\"resolution\":{\"scale\":0.5,\"upscaler\":\"temporal\"}}", .agent = "{\"air_quality\":\"high\"}", .after = "{\"air_quality\":\"high\"}" },
    }) |meanwhile| {
        errdefer std.debug.print("at {s}, the agent {s}\n", .{ meanwhile.before, meanwhile.agent });
        try bench.openWith(.rendering, .rendering, meanwhile.before);
        try bench.use(meanwhile.setting, meanwhile.value);
        try tell(bench.editor.session, .rendering, meanwhile.agent);
        try bench.editor.frames(2);
        try bench.apply();
        try expectEqualStrings(meanwhile.after, try bench.says(arena, .rendering));
    }
}

test "settings_keys: the button of the file's own size writes it again as the file had it" {
    const bench: Bench = try .open(.rendering);
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Own = struct { file: []const u8, label: []const u8 };
    for ([_]Own{ .{ .file = "0.6666667", .label = "66.67\u{a0}%" }, .{ .file = "0.725", .label = "72.5\u{a0}%" } }) |own| {
        errdefer std.debug.print("at {s}\n", .{own.file});
        const before = try std.fmt.allocPrint(arena, "{{\"resolution\":{{\"scale\":{s}}}}}", .{own.file});
        try bench.openWith(.rendering, .rendering, before);
        try expect(try showsWords(bench, own.label));
        try bench.use(.scene_size, "50");
        try bench.apply();
        try expectEqualStrings("{\"resolution\":{\"scale\":0.5}}", try bench.says(arena, .rendering));
        try bench.use(.scene_size, "own");
        try bench.apply();
        try expectEqualStrings(before, try bench.says(arena, .rendering));
    }
}
