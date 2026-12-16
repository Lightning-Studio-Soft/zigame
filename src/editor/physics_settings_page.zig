//! Simulation settings and the symmetric collision matrix inside /settings.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const model = @import("../project/physics_settings.zig");
const Session = @import("../ops/ops.zig").Session;
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const drawer = @import("inspect_drawer.zig");

pub const gravity_tags = [_][]const u8{ "physics.gravity.x", "physics.gravity.y", "physics.gravity.z" };
pub const layer_tags: [model.max_layers][]const u8 = blk: {
    var tags: [model.max_layers][]const u8 = undefined;
    for (&tags, 0..) |*tag, i| tag.* = std.fmt.comptimePrint("physics.layer.{d}", .{i});
    break :blk tags;
};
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
    collision_open: bool = false,
    problem: []const u8 = "",

    pub fn show(self: *Page, session: *Session, allocator: std.mem.Allocator) void {
        self.problem = "";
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
    }

    fn name(self: *const Page, index: usize) []const u8 {
        return std.mem.sliceTo(&self.names[index], 0);
    }

    fn find(self: *const Page, wanted: []const u8) ?usize {
        for (0..self.count) |i| if (std.mem.eql(u8, self.name(i), wanted)) return i;
        return null;
    }

    fn add(self: *Page) void {
        if (self.count == model.max_layers) return;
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
    }

    pub fn apply(self: *Page, session: *Session, allocator: std.mem.Allocator) bool {
        var names: [model.max_layers][]const u8 = undefined;
        for (0..self.count) |i| names[i] = self.name(i);
        var pairs: [model.max_layers * (model.max_layers + 1) / 2][2][]const u8 = undefined;
        var pair_count: usize = 0;
        for (0..self.count) |i| for (i..self.count) |j| {
            if (self.collides[i][j]) continue;
            pairs[pair_count] = .{ names[i], names[j] };
            pair_count += 1;
        };
        var value: model.Settings = .{ .mode = self.mode, .collision = .{ .layers = names[0..self.count], .ignore = pairs[0..pair_count] } };
        for (&value.gravity, self.gravity) |*number, buffer| {
            number.* = std.fmt.parseFloat(f32, std.mem.sliceTo(&buffer, 0)) catch {
                self.problem = "Gravity must contain finite numbers.";
                return false;
            };
            if (!std.math.isFinite(number.*)) {
                self.problem = "Gravity must contain finite numbers.";
                return false;
            }
        }
        value.validate() catch {
            self.problem = "Use unique layer names, 1 to 23 bytes.";
            return false;
        };
        var writer: std.Io.Writer.Allocating = .init(allocator);
        defer writer.deinit();
        std.json.Stringify.value(value, .{}, &writer.writer) catch {
            self.problem = "Not enough memory to save settings.";
            return false;
        };
        session.ops().setPhysicsSettings(writer.written()) catch |err| {
            self.problem = if (err == error.PlayInProgress) "Stop the preview before applying." else "Physics settings could not be saved.";
            return false;
        };
        self.problem = "";
        return true;
    }

    /// True only after Apply successfully saves and replaces the simulation.
    pub fn draw(self: *Page, session: *Session, allocator: std.mem.Allocator, rect: dvui.Rect) bool {
        const theme = ds.tokens.current;
        {
            const height = layout.snapDown(@max(40, rect.h - 2 * layout.snap(theme.space_lg) - 2 * layout.snap(layout.control_height) - layout.snap(68)));
            var viewport = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .min_size_content = .{ .h = height }, .max_size_content = .{ .w = dvui.max_float_safe, .h = height }, .tag = "physics.viewport" });
            defer viewport.deinit();
            if (self.collision_open) {
                self.drawCollision();
            } else {
                var scroll = ds.scrollArea(@src()).expand(.both).draw();
                defer scroll.deinit();
                {
                    var group = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
                    defer group.deinit();
                    var row = rowBox(@src(), 0, layout.control_height);
                    defer row.deinit();
                    rowLabel(@src(), "Mode", layout.snap(64));
                    if (ds.button(@src(), "3D").tag("physics.mode.3d").variant(if (self.mode == .@"3d") .outlined else .ghost).size(.sm).draw()) self.mode = .@"3d";
                    if (ds.button(@src(), "2D").tag("physics.mode.2d").variant(if (self.mode == .@"2d") .outlined else .ghost).size(.sm).draw()) self.mode = .@"2d";
                }
                {
                    var heading = rowBox(@src(), 0, layout.control_height);
                    defer heading.deinit();
                    rowLabel(@src(), "Gravity (m/s²)", 0);
                }
                {
                    const gap = layout.snap(theme.space_sm);
                    var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = gap }, .{ .expand = .horizontal, .min_size_content = .{ .h = layout.snap(40) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(40) } });
                    defer row.deinit();
                    const width = layout.snapDown(@max(48, (row.data().contentRect().w - 2 * gap) / 3));
                    inline for (.{ "X", "Y", "Z" }, 0..) |axis, i| {
                        var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = i, .min_size_content = .{ .w = width, .h = layout.snap(40) }, .max_size_content = .{ .w = width, .h = layout.snap(40) }, .tag = gravity_tags[i] });
                        rowLabel(@src(), axis, layout.snap(16));
                        var field = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .min_size_content = .{ .h = layout.snap(40) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(40) } });
                        _ = drawer.textFieldEx(@src(), 0x500 + i, &self.gravity[i], .{ .fill_cell = true, .placeholder = axis });
                        field.deinit();
                        cell.deinit();
                    }
                }
                if (ds.button(@src(), "Collision layers…").tag("physics.layers").size(.sm).draw()) self.collision_open = true;
            }
        }
        {
            var status = rowBox(@src(), 0, 28);
            defer status.deinit();
            dvui.labelNoFmt(@src(), if (self.problem.len > 0) self.problem else if (self.mode == .@"2d") "2D uses X and Y gravity." else "Applies to the stopped preview.", .{}, .{ .gravity_y = 0.5, .tag = if (self.problem.len > 0) "physics.problem" else null, .font = ds.font(theme.font_size_md), .color_text = .{ .color = if (self.problem.len > 0) theme.destructive else chrome.onGlass(.weak) } });
        }
        return ds.button(@src(), "Apply physics settings").tag("physics.apply").variant(.filled).size(.sm).draw() and self.apply(session, allocator);
    }

    fn drawCollision(self: *Page) void {
        const theme = ds.tokens.current;
        {
            var navigation = rowBox(@src(), 0, layout.control_height);
            defer navigation.deinit();
            if (ds.button(@src(), "Back").tag("physics.back").size(.sm).draw()) self.collision_open = false;
            ds.spacer(@src());
            if (ds.button(@src(), "Add layer").tag("physics.layer.add").disabled(self.count == model.max_layers).size(.sm).draw()) self.add();
        }
        var scroll = dvui.scrollArea(@src(), .{ .horizontal = .auto, .horizontal_bar = .auto_overlay, .vertical_bar = .auto_overlay }, .{ .expand = .both, .background = false, .color_text = .{ .color = chrome.onGlass(.weak) } });
        defer scroll.deinit();
        const cell_width = layout.snap(layout.control_height);
        const name_width = layout.snap(160);
        const grid_width = name_width + cell_width * @as(f32, @floatFromInt(self.count)) + layout.snap(40);
        var grid = dvui.box(@src(), .{ .dir = .vertical }, .{ .min_size_content = .{ .w = grid_width }, .max_size_content = .{ .w = grid_width, .h = dvui.max_float_safe } });
        defer grid.deinit();
        {
            var row = rowBox(@src(), 0, 40);
            defer row.deinit();
            label(@src(), "Checked = collide", name_width);
            for (0..self.count) |i| {
                var buffer: [4]u8 = undefined;
                var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = i, .min_size_content = .{ .w = cell_width, .h = layout.snap(40) }, .max_size_content = .{ .w = cell_width, .h = layout.snap(40) } });
                dvui.labelNoFmt(@src(), std.fmt.bufPrint(&buffer, "{d}", .{i + 1}) catch "", .{}, .{ .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.weak) }, .gravity_x = 0.5, .gravity_y = 0.5 });
                cell.deinit();
            }
        }
        var removed: ?usize = null;
        for (0..self.count) |i| {
            var row = rowBox(@src(), i, 40);
            defer row.deinit();
            {
                var name_cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .min_size_content = .{ .w = name_width, .h = layout.snap(40) }, .max_size_content = .{ .w = name_width, .h = layout.snap(40) } });
                defer name_cell.deinit();
                var buffer: [4]u8 = undefined;
                label(@src(), std.fmt.bufPrint(&buffer, "{d}", .{i + 1}) catch "", cell_width);
                if (i == 0) {
                    label(@src(), "default", name_width - cell_width);
                } else {
                    var field = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .min_size_content = .{ .h = layout.snap(40) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(40) }, .tag = layer_tags[i] });
                    _ = drawer.textFieldEx(@src(), 0x600 + i, &self.names[i], .{ .fill_cell = true });
                    field.deinit();
                }
            }
            for (0..self.count) |j| {
                var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = j, .min_size_content = .{ .w = cell_width, .h = layout.snap(40) }, .max_size_content = .{ .w = cell_width, .h = layout.snap(40) }, .tag = pair_tags[i][j] });
                const checkbox_size = 16 + 2 * theme.space_3xs;
                var inset = dvui.box(@src(), .{ .dir = .horizontal }, .{ .padding = .{ .x = layout.snapDown((layout.control_height - checkbox_size) / 2), .y = layout.snapDown((40 - checkbox_size) / 2) } });
                if (ds.checkbox(@src(), &self.collides[i][j]).size(.sm).draw()) self.collides[j][i] = self.collides[i][j];
                inset.deinit();
                cell.deinit();
            }
            if (i > 0 and ds.iconButton(@src(), "remove_layer", ds.icons.x).idExtra(i).tag(remove_tags[i]).size(.lg).variant(.ghost).draw()) removed = i;
        }
        if (removed) |index| self.remove(index);
    }
};

fn rowBox(src: std.builtin.SourceLocation, index: usize, height: f32) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .horizontal }, .{ .id_extra = index, .expand = .horizontal, .min_size_content = .{ .h = layout.snap(height) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(height) } });
}

// A table cell: no inset, so the grid's columns start at its own edge. A row label or a
// heading of the page is `rowLabel`.
fn label(src: std.builtin.SourceLocation, text: []const u8, width: f32) void {
    const theme = ds.tokens.current;
    dvui.labelNoFmt(src, text, .{}, .{ .padding = .{}, .margin = .{}, .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.primary) }, .min_size_content = .{ .w = width }, .max_size_content = .{ .w = if (width == 0) dvui.max_float_safe else width, .h = dvui.max_float_safe }, .gravity_y = 0.5 });
}

// A row label or heading of the page: dvui's own label inset, so its text starts on the sheet
// title's column like every other page's ("every settings page's labels start on the sheet's
// text column").
fn rowLabel(src: std.builtin.SourceLocation, text: []const u8, width: f32) void {
    const theme = ds.tokens.current;
    dvui.labelNoFmt(src, text, .{}, .{ .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.primary) }, .min_size_content = .{ .w = width }, .max_size_content = .{ .w = if (width == 0) dvui.max_float_safe else width, .h = dvui.max_float_safe }, .gravity_y = 0.5 });
}
