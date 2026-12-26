//! Simulation settings and the symmetric collision matrix inside /settings.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const model = @import("../project/physics_settings.zig");
const Session = @import("../ops/ops.zig").Session;
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const drawer = @import("inspect_drawer.zig");
const rows = @import("settings_rows.zig");
const settings_patch = @import("settings_patch.zig");
const list_find = @import("list_find.zig");
const search_field = @import("search_field.zig");

pub const gravity_tags = [_][]const u8{ "physics.gravity.x", "physics.gravity.y", "physics.gravity.z" };
pub const layer_tags: [model.max_layers][]const u8 = blk: {
    var tags: [model.max_layers][]const u8 = undefined;
    for (&tags, 0..) |*tag, i| tag.* = std.fmt.comptimePrint("physics.layer.{d}", .{i});
    break :blk tags;
};
/// The search over the layers, and its clear button.
pub const search_tag = "physics.search";
pub const search_clear_tag = "physics.search.clear";
pub const remove_tags: [model.max_layers][]const u8 = blk: {
    var tags: [model.max_layers][]const u8 = undefined;
    for (&tags, 0..) |*tag, i| tag.* = std.fmt.comptimePrint("physics.remove.{d}", .{i});
    break :blk tags;
};
pub const pair_tags: [model.max_layers][model.max_layers][]const u8 = blk: {
    @setEvalBranchQuota(100_000);
    var tags: [model.max_layers][model.max_layers][]const u8 = undefined;
    for (&tags, 0..) |*row, i| for (row, 0..) |*tag, j| {
        tag.* = std.fmt.comptimePrint("physics.pair.{d}.{d}", .{ i, j });
    };
    break :blk tags;
};

pub const Page = struct {
    mode: model.Mode = .@"3d",
    gravity: [3][32]u8 = @splat(@splat(0)),
    names: [model.max_layers][model.max_name_bytes + 1]u8 = @splat(@splat(0)),
    count: usize = 1,
    collides: [model.max_layers][model.max_layers]bool = @splat(@splat(true)),
    /// The same as they were read: Apply writes what is not so any more.
    was: Was = .{},
    collision_open: bool = false,
    /// It does not ask for the keyboard: the arrow keys go through Settings' pages.
    search: search_field.Search = .{ .opening = false },
    left: search_field.Left(model.max_layers) = .{},
    scroll: dvui.ScrollInfo = .{},
    problem: []const u8 = "",

    const Was = struct {
        mode: model.Mode = .@"3d",
        gravity: [3][32]u8 = @splat(@splat(0)),
        names: [model.max_layers][model.max_name_bytes + 1]u8 = @splat(@splat(0)),
        count: usize = 1,
        collides: [model.max_layers][model.max_layers]bool = @splat(@splat(true)),
    };

    pub fn show(self: *Page, session: *Session, allocator: std.mem.Allocator) void {
        self.problem = "";
        self.search = .{ .opening = false };
        const bytes = session.ops().getPhysicsSettings(allocator) catch {
            self.problem = "Physics settings could not be read.";
            return;
        };
        defer allocator.free(bytes);
        const parsed = std.json.parseFromSlice(model.Settings, allocator, bytes, .{}) catch {
            self.problem = "Physics settings could not be read.";
            return;
        };
        defer parsed.deinit();
        const value = parsed.value;
        self.mode = value.mode;
        for (&self.gravity, value.gravity) |*buffer, number| {
            @memset(buffer, 0);
            _ = std.fmt.bufPrint(buffer, "{d}", .{number}) catch unreachable;
        }
        self.names = @splat(@splat(0));
        @memcpy(self.names[0][0..7], "default");
        self.count = 1;
        for (value.collision.layers) |layer_name| {
            if (std.mem.eql(u8, layer_name, "default")) continue;
            @memcpy(self.names[self.count][0..layer_name.len], layer_name);
            self.count += 1;
        }
        self.collides = @splat(@splat(true));
        for (value.collision.ignore) |pair| {
            const a = self.find(pair[0]).?;
            const b = self.find(pair[1]).?;
            self.collides[a][b] = false;
            self.collides[b][a] = false;
        }
        settings_patch.keep(&self.was, self);
    }

    pub fn name(self: *const Page, index: usize) []const u8 {
        return std.mem.sliceTo(&self.names[index], 0);
    }

    fn find(self: *const Page, wanted: []const u8) ?usize {
        for (0..self.count) |i| if (std.mem.eql(u8, self.name(i), wanted)) return i;
        return null;
    }

    fn add(self: *Page) void {
        if (self.count == model.max_layers) return;
        // The new layer is seen, whatever was searched for.
        _ = self.search.clear();
        var number: usize = 1;
        var buffer: [model.max_name_bytes + 1]u8 = @splat(0);
        while (true) : (number += 1) {
            @memset(&buffer, 0);
            const proposed = std.fmt.bufPrint(&buffer, "layer{d}", .{number}) catch unreachable;
            if (self.find(proposed) == null) break;
        }
        self.names[self.count] = buffer;
        for (0..model.max_layers) |i| {
            self.collides[self.count][i] = true;
            self.collides[i][self.count] = true;
        }
        self.count += 1;
    }

    fn remove(self: *Page, index: usize) void {
        if (index == 0 or index >= self.count) return;
        for (index..self.count - 1) |i| {
            self.names[i] = self.names[i + 1];
            self.collides[i] = self.collides[i + 1];
        }
        for (&self.collides) |*row| for (index..self.count - 1) |j| {
            row[j] = row[j + 1];
        };
        self.count -= 1;
        // Nothing left behind, or a layer added and removed reads as a change.
        self.names[self.count] = @splat(0);
        self.collides[self.count] = @splat(true);
        for (&self.collides) |*row| row[self.count] = true;
    }

    /// The settings a draft (the page, or the page as it was read) has, their
    /// lists in `arena`.
    fn valueOf(arena: std.mem.Allocator, draft: anytype) error{ Gravity, Layers, OutOfMemory }!model.Settings {
        const names = try arena.alloc([]const u8, draft.count);
        for (names, 0..) |*text, index| text.* = std.mem.sliceTo(&draft.names[index], 0);
        var pairs: std.ArrayList([2][]const u8) = .empty;
        for (0..draft.count) |i| for (i..draft.count) |j| {
            if (!draft.collides[i][j]) try pairs.append(arena, .{ names[i], names[j] });
        };
        var value: model.Settings = .{ .mode = draft.mode, .collision = .{ .layers = names, .ignore = pairs.items } };
        for (&value.gravity, &draft.gravity) |*number, *buffer| {
            number.* = std.fmt.parseFloat(f32, std.mem.sliceTo(buffer, 0)) catch return error.Gravity;
            if (!std.math.isFinite(number.*)) return error.Gravity;
        }
        value.validate() catch return error.Layers;
        return value;
    }

    /// Save what was changed. True when there was something and the file has it.
    pub fn apply(self: *Page, session: *Session, allocator: std.mem.Allocator) bool {
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const patch = self.changes(arena_state.allocator(), session) catch |err| {
            self.problem = switch (err) {
                error.Gravity => "Gravity must contain finite numbers.",
                error.Layers => "Use up to 16 unique layer names, 1 to 23 bytes.",
                error.OutOfMemory => "Not enough memory to save settings.",
            };
            return false;
        };
        if (patch) |json| session.ops().setPhysicsSettings(json) catch |err| {
            self.problem = if (err == error.PlayInProgress) "Stop the preview before applying." else "Physics settings could not be saved.";
            return false;
        };
        // The file may have moved on since the page was read; what is searched
        // for in the layers stays.
        const search = self.search;
        self.show(session, allocator);
        self.search = search;
        return patch != null;
    }

    fn changes(self: *const Page, arena: std.mem.Allocator, session: *Session) error{ Gravity, Layers, OutOfMemory }!?[]const u8 {
        const was: ?model.Settings = valueOf(arena, &self.was) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // It could not be read.
            else => null,
        };
        var now = try valueOf(arena, self);
        // The layers and their pairs are one key: what somebody else did to them since the
        // page was read is put together with what was done here.
        if (was) |before| if (try settings_patch.changed(arena, now.collision, before.collision) != null) {
            if (try inFile(arena, session)) |file| now.collision = try model.Collision.merged(arena, before.collision, now.collision, file.collision);
            now.validate() catch return error.Layers;
        };
        return settings_patch.changed(arena, now, was);
    }

    /// The settings as the file has them now, in `arena`; null when it can't be read.
    fn inFile(arena: std.mem.Allocator, session: *Session) error{OutOfMemory}!?model.Settings {
        const bytes = session.ops().getPhysicsSettings(arena) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
        return std.json.parseFromSliceLeaky(model.Settings, arena, bytes, .{}) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else null;
    }

    /// True only after Apply successfully saves and replaces the simulation.
    pub fn draw(self: *Page, session: *Session, allocator: std.mem.Allocator, height: f32) bool {
        const theme = ds.tokens.current;
        const body_height = height - rows.footerHeight();
        if (self.collision_open) {
            const tall = layout.snapDown(@max(40, body_height));
            var viewport = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal, .min_size_content = .{ .h = tall }, .max_size_content = .{ .w = dvui.max_float_safe, .h = tall }, .tag = "physics.viewport" });
            defer viewport.deinit();
            self.drawCollision(tall < low_viewport and list_find.needed(self.count));
        } else {
            const body = rows.body(@src(), &self.scroll, body_height, "physics.viewport");
            defer body.end();
            var card = rows.card(@src(), 0, null);
            defer card.end();
            {
                var line = card.row(@src(), .physics_mode, .{});
                defer line.end();
                if (ds.button(@src(), "3D").tag("physics.mode.3d").variant(if (self.mode == .@"3d") .filled else .outlined).size(.sm).draw()) self.mode = .@"3d";
                if (ds.button(@src(), "2D").tag("physics.mode.2d").variant(if (self.mode == .@"2d") .filled else .outlined).size(.sm).draw()) self.mode = .@"2d";
            }
            {
                var line = card.row(@src(), .gravity, .{ .control = .wide });
                defer line.end();
                inline for (.{ "X", "Y", "Z" }, 0..) |axis, index| {
                    dvui.labelNoFmt(@src(), axis, .{}, .{ .id_extra = index, .padding = .{}, .gravity_y = 0.5, .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.weak) } });
                    _ = rows.fieldCell(@src(), 0x500 + index, gravity_tags[index], &self.gravity[index], .{ .placeholder = axis, .width = 72, .fill = line.stacked });
                }
            }
            {
                var ignored: usize = 0;
                for (0..self.count) |i| for (i..self.count) |j| {
                    if (!self.collides[i][j]) ignored += 1;
                };
                var buffer: [96]u8 = undefined;
                const help = std.fmt.bufPrint(&buffer, "Which layers hit each other. {d} layer{s}, {d} pair{s} that pass{s} through.", .{ self.count, plural(self.count), ignored, plural(ignored), if (ignored == 1) "es" else "" }) catch "Which layers hit each other.";
                var line = card.row(@src(), .collision_layers, .{ .help = help });
                defer line.end();
                if (ds.button(@src(), "Collision layers…").tag("physics.layers").variant(.outlined).size(.sm).draw()) self.collision_open = true;
            }
        }
        const footer = rows.footer(@src(), self.problem, "physics.problem");
        defer footer.end();
        return rows.applyButton(@src(), "Apply", "physics.apply", true) and self.apply(session, allocator);
    }

    fn drawSearch(self: *Page, in_row: bool) void {
        self.search.draw(@src(), self.count, .{ .tag = search_tag, .clear_tag = search_clear_tag, .placeholder = "Search layers", .in_row = in_row });
    }

    /// `low`: room for little, so the search stands between the two buttons, and a
    /// row of the grid is still seen.
    fn drawCollision(self: *Page, low: bool) void {
        const theme = ds.tokens.current;
        if (low) {
            var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_2xs) }, .{ .expand = .horizontal, .min_size_content = .{ .h = layout.snap(layout.control_height) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(layout.control_height) } });
            defer line.deinit();
            if (smallButton(@src(), "back_to_physics", ds.icons.arrow_left, "Back to physics", "physics.back", false)) self.collision_open = false;
            {
                var middle = dvui.box(@src(), .{}, .{ .expand = .horizontal });
                defer middle.deinit();
                self.drawSearch(true);
            }
            if (smallButton(@src(), "add_layer", ds.icons.plus, "Add layer", "physics.layer.add", self.count == model.max_layers)) self.add();
        } else {
            {
                var navigation = rowBox(@src(), 0, layout.control_height);
                defer navigation.deinit();
                if (ds.button(@src(), "Back to physics").tag("physics.back").size(.sm).draw()) self.collision_open = false;
                ds.spacer(@src());
                if (ds.button(@src(), "Add layer").tag("physics.layer.add").disabled(self.count == model.max_layers).size(.sm).draw()) self.add();
            }
            self.drawSearch(false);
        }
        const found = self.left.update(&self.search, self.count, self);
        _ = self.search.settle(found);
        // No row, and so no table either.
        if (found == 0) return search_field.nothing(@src(), "layer", self.search.text());
        const surface = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .both,
            .background = true,
            .color_fill = .{ .color = rows.cardFill() },
            .corners = dvui.CornerRect.round(layout.snap(theme.radius_md)),
            .padding = .{ .x = rows.textColumn(), .y = layout.snap(theme.space_sm), .w = layout.snap(theme.space_sm), .h = layout.snap(theme.space_sm) },
        });
        defer surface.deinit();
        var scroll = dvui.scrollArea(@src(), .{ .horizontal = .auto, .horizontal_bar = .auto_overlay, .vertical_bar = .auto_overlay }, .{ .expand = .both, .background = false, .color_text = .{ .color = chrome.onGlass(.weak) } });
        defer scroll.deinit();
        const cell_width = layout.snap(layout.control_height);
        const name_width = layout.snap(160);
        const grid_width = name_width + cell_width * @as(f32, @floatFromInt(self.count)) + layout.snap(40);
        var grid = dvui.box(@src(), .{ .dir = .vertical }, .{ .min_size_content = .{ .w = grid_width }, .max_size_content = .{ .w = grid_width, .h = dvui.max_float_safe } });
        defer grid.deinit();
        {
            var row = rowBox(@src(), 0, layer_height);
            defer row.deinit();
            label(@src(), "Checked = collide", name_width);
            for (0..self.count) |i| {
                var buffer: [4]u8 = undefined;
                var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = i, .min_size_content = .{ .w = cell_width, .h = layout.snap(layer_height) }, .max_size_content = .{ .w = cell_width, .h = layout.snap(layer_height) } });
                dvui.labelNoFmt(@src(), std.fmt.bufPrint(&buffer, "{d}", .{i + 1}) catch "", .{}, .{ .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.weak) }, .gravity_x = 0.5, .gravity_y = 0.5 });
                cell.deinit();
            }
        }
        var removed: ?usize = null;
        var position: usize = 0;
        for (0..self.count) |i| {
            if (!self.left.rows[i]) continue;
            var row = rowBox(@src(), i, layer_height);
            defer row.deinit();
            self.search.mark(position, row.data());
            position += 1;
            {
                var name_cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .min_size_content = .{ .w = name_width, .h = layout.snap(layer_height) }, .max_size_content = .{ .w = name_width, .h = layout.snap(layer_height) } });
                defer name_cell.deinit();
                var buffer: [4]u8 = undefined;
                label(@src(), std.fmt.bufPrint(&buffer, "{d}", .{i + 1}) catch "", cell_width);
                if (i == 0) {
                    label(@src(), "default", name_width - cell_width);
                } else {
                    var field = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .min_size_content = .{ .h = layout.snap(layer_height) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(layer_height) }, .tag = layer_tags[i] });
                    _ = drawer.textFieldEx(@src(), 0x600 + i, &self.names[i], .{ .fill_cell = true, .flush_cell = true });
                    field.deinit();
                }
            }
            for (0..self.count) |j| {
                var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = j, .min_size_content = .{ .w = cell_width, .h = layout.snap(layer_height) }, .max_size_content = .{ .w = cell_width, .h = layout.snap(layer_height) }, .tag = pair_tags[i][j] });
                const checkbox_size = 16 + 2 * theme.space_3xs;
                var inset = dvui.box(@src(), .{ .dir = .horizontal }, .{ .padding = .{ .x = layout.snapDown((layout.control_height - checkbox_size) / 2), .y = layout.snapDown((layer_height - checkbox_size) / 2) } });
                if (ds.checkbox(@src(), &self.collides[i][j]).size(.sm).draw()) self.collides[j][i] = self.collides[i][j];
                inset.deinit();
                cell.deinit();
            }
            if (i > 0 and ds.iconButton(@src(), "remove_layer", ds.icons.x).idExtra(i).tag(remove_tags[i]).size(.sm).variant(.ghost).gravityY(0.5).draw()) removed = i;
        }
        if (removed) |index| self.remove(index);
    }
};

/// A row of the table is a field's height, so the field, its number and its boxes
/// share one centre line.
const layer_height: f32 = layout.control_height + 8;

/// Lower than this, and the search has no line of its own.
const low_viewport: f32 = 200;

/// A button of the low page: its glyph, and its words as a tooltip.
fn smallButton(src: std.builtin.SourceLocation, comptime name: [:0]const u8, glyph: []const u8, words: []const u8, tag: []const u8, disabled: bool) bool {
    var holder = dvui.box(src, .{}, .{ .gravity_y = 0.5 });
    const area = holder.data().borderRectScale().r;
    const pressed = ds.iconButton(@src(), name, glyph).tag(tag).variant(.ghost).size(.sm).disabled(disabled).draw();
    ds.tooltip(@src(), area).text(words).draw();
    holder.deinit();
    return pressed;
}

fn rowBox(src: std.builtin.SourceLocation, index: usize, height: f32) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .horizontal }, .{ .id_extra = index, .expand = .horizontal, .min_size_content = .{ .h = layout.snap(height) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(height) } });
}

// A table cell: no inset, so the grid's columns start at its own edge.
fn label(src: std.builtin.SourceLocation, text: []const u8, width: f32) void {
    const theme = ds.tokens.current;
    dvui.labelNoFmt(src, text, .{}, .{ .padding = .{}, .margin = .{}, .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.primary) }, .min_size_content = .{ .w = width }, .max_size_content = .{ .w = if (width == 0) dvui.max_float_safe else width, .h = dvui.max_float_safe }, .gravity_y = 0.5 });
}

fn plural(count: usize) []const u8 {
    return if (count == 1) "" else "s";
}
