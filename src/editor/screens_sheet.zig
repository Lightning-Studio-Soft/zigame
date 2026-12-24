//! Pick a declared screen through get_screens; opening still uses load_scene.
//! From the eleventh screen on they can be searched by typing.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const Session = @import("../ops/ops.zig").Session;
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const list_find = @import("list_find.zig");
const search_field = @import("search_field.zig");
const screen_layout = @import("../ui/layout.zig");

pub const Row = struct {
    name: [64]u8 = @splat(0),
    path: [256]u8 = @splat(0),
};
/// The sheet's tag.
pub const sheet_tag = "screens-sheet";
/// What went wrong, when something did.
pub const problem_tag = "screens.problem";
/// The search and its clear button, in a game with many screens.
pub const search_tag = "screens.search";
pub const search_clear_tag = "screens.search.clear";
/// The most screens listed.
pub const max_rows: usize = 32;

pub const Outcome = union(enum) { none, close, open: []const u8 };

pub const ScreensSheet = struct {
    open: bool = false,
    rows: [max_rows]Row = @splat(.{}),
    count: usize = 0,
    search: search_field.Search = .{},
    game_path: [256]u8 = @splat(0),
    problem: []const u8 = "",

    pub fn show(self: *ScreensSheet, session: *Session) void {
        self.open = true;
        self.problem = "";
        self.search.reset();
        self.count = 0;
        if (screen_layout.rootOf(&session.world) != null) {
            // A UI file can be opened directly, before this sheet has ever
            // seen the game. Resolve its list from the remembered game (or
            // the project's start scene) without replacing unsaved UI work.
            if (self.game_path[0] == 0) copy(&self.game_path, session.project.defaultScenePath());
            self.readGameScreens(session) catch {
                self.problem = "The game scene's screen list could not be read.";
            };
            return;
        }
        copy(&self.game_path, session.scene_path orelse session.project.defaultScenePath());
        const screens = session.ops().getScreens(session.allocator) catch {
            self.problem = "The screen list could not be read.";
            return;
        };
        defer Session.freeScreens(session.allocator, screens);
        for (screens[0..@min(screens.len, self.rows.len)]) |screen| {
            copy(&self.rows[self.count].name, screen.name);
            copy(&self.rows[self.count].path, screen.path);
            self.count += 1;
        }
    }

    fn readGameScreens(self: *ScreensSheet, session: *Session) !void {
        const serialization = @import("../scene/serialization.zig");
        const bytes = try session.project.readFile(session.allocator, std.mem.sliceTo(&self.game_path, 0), serialization.max_scene_bytes);
        defer session.allocator.free(bytes);
        var world = @import("../ecs/world.zig").World.init(session.allocator);
        defer world.deinit();
        try serialization.worldFromJson(session.allocator, &world, &session.registry, bytes);
        const list = @import("../components/mod.zig").screens_mod.find(&world) orelse return;
        for (list.rows()) |row| {
            if (self.count == self.rows.len) break;
            var path_buffer: [256]u8 = undefined;
            copy(&self.rows[self.count].name, row.getName());
            copy(&self.rows[self.count].path, row.resolvePath(&path_buffer));
            self.count += 1;
        }
    }

    pub fn draw(self: *ScreensSheet, scene: ds.GlassSceneHandle, rect: dvui.Rect) Outcome {
        const theme = ds.tokens.current;
        var sheet = ds.glass(@src()).rect(rect).scene(scene).tag(sheet_tag).padding(layout.snap(theme.space_lg)).gap(layout.snap(theme.space_sm)).radius(theme.radius_lg).draw();
        defer sheet.deinit();
        chrome.focusGlassOnPress(sheet);
        if (self.search.escaped()) return .close;
        {
            var header = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .min_size_content = .{ .w = 0, .h = layout.control_height }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height } });
            defer header.deinit();
            dvui.labelNoFmt(@src(), "Screens", .{}, .{ .font = ds.fontMedium(theme.font_size_lg), .gravity_y = 0.5, .color_text = .{ .color = chrome.onGlass(.primary) } });
            ds.spacer(@src());
            if (ds.iconButton(@src(), "close_screens", ds.icons.x).variant(.ghost).draw()) return .close;
        }
        // Over the list, where it is in sight however long the list is.
        if (self.problem.len > 0) chrome.words(@src(), self.problem, .{ .tag = problem_tag, .font = ds.font(theme.font_size_md), .color_text = .{ .color = theme.destructive } });
        self.search.draw(@src(), self.count, .{ .tag = search_tag, .clear_tag = search_clear_tag, .placeholder = "Search screens", .under_title = true });
        var scroll = ds.scrollArea(@src()).expand(.both).draw();
        defer scroll.deinit();
        var list = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_sm) }, .{
            .expand = .horizontal,
            .padding = .{ .x = layout.snap(layout.text_inset), .w = layout.snap(theme.space_md) },
        });
        defer list.deinit();
        // Not one of the screens: it is there while nothing is searched for.
        if (self.game_path[0] != 0 and self.search.text().len == 0) {
            if (ds.button(@src(), "Back to game scene").tag("screens.game").variant(.outlined).size(.sm).expand(.horizontal).draw()) return .{ .open = std.mem.sliceTo(&self.game_path, 0) };
        }
        var left = list_find.order(self.search.text(), Row, self.rows[0..self.count], entryOf);
        const taken = self.search.settle(left.count());
        var position: usize = 0;
        while (left.next()) |index| : (position += 1) {
            const row = &self.rows[index];
            var slot = layout.snappedRow(@src(), index);
            defer slot.deinit();
            self.search.mark(position, slot.data());
            var button = ds.button(@src(), std.mem.sliceTo(&row.name, 0)).idExtra(index).variant(.outlined).size(.sm).expand(.horizontal);
            if (index == 0) button = button.tag("screens.first");
            if (button.draw() or taken == position) return .{ .open = std.mem.sliceTo(&row.path, 0) };
        }
        if (position == 0 and self.count > 0) search_field.nothingInset(@src(), "screen", self.search.text());
        if (self.count == 0) chrome.words(@src(), "No screens declared in this game scene.", .{ .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.muted) } });
        return .none;
    }
};

/// What the search reads of a screen.
fn entryOf(row: *const Row) list_find.Entry {
    return .{ .name = std.mem.sliceTo(&row.name, 0), .place = std.mem.sliceTo(&row.path, 0) };
}

fn copy(buffer: []u8, value: []const u8) void {
    @memset(buffer, 0);
    const length = @min(value.len, buffer.len - 1);
    @memcpy(buffer[0..length], value[0..length]);
}
