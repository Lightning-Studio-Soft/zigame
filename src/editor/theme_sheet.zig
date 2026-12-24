//! The game's theme, edited through the same set_theme op as CLI and MCP.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const theme_mod = @import("../ui/theme.zig");
const Session = @import("../ops/ops.zig").Session;
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");

const Field = struct { name: []const u8, label: []const u8, kind: enum { font, color, number } };
pub const fields = [_]Field{
    .{ .name = "font", .label = "Font", .kind = .font },
    .{ .name = "background", .label = "Background", .kind = .color },
    .{ .name = "surface", .label = "Surface", .kind = .color },
    .{ .name = "text", .label = "Text", .kind = .color },
    .{ .name = "accent", .label = "Accent", .kind = .color },
    .{ .name = "danger", .label = "Danger", .kind = .color },
    .{ .name = "muted", .label = "Muted", .kind = .color },
    .{ .name = "focus", .label = "Focus", .kind = .color },
    .{ .name = "radius", .label = "Corner radius", .kind = .number },
    .{ .name = "text_sm", .label = "Small text", .kind = .number },
    .{ .name = "text_md", .label = "Body text", .kind = .number },
    .{ .name = "text_lg", .label = "Large text", .kind = .number },
    .{ .name = "button_height", .label = "Button height", .kind = .number },
    .{ .name = "bar_height", .label = "Bar height", .kind = .number },
    .{ .name = "padding", .label = "Panel padding", .kind = .number },
    .{ .name = "focus_ring", .label = "Focus ring", .kind = .number },
    .{ .name = "safe_area_x", .label = "Safe area, sides", .kind = .number },
    .{ .name = "safe_area_y", .label = "Safe area, top/bottom", .kind = .number },
};

pub const Outcome = enum { none, close, changed };
pub const ThemeSheet = struct {
    open: bool = false,
    values: [fields.len][64]u8 = @splat(@splat(0)),
    problem: []const u8 = "",
    /// The fields as they were last read from the theme: values still equal
    /// to these hold no unsaved edit.
    baseline: [fields.len][64]u8 = @splat(@splat(0)),
    /// The project's settings revision the fields were read at
    /// (`Session.settingsRevision`).
    seen_revision: u32 = 0,

    pub fn show(self: *ThemeSheet, session: *Session) void {
        self.open = true;
        self.problem = "";
        self.refresh(session);
    }

    /// Read the session's theme into the fields (and their baseline).
    fn refresh(self: *ThemeSheet, session: *Session) void {
        self.fill(&session.theme);
        self.baseline = self.values;
        self.seen_revision = session.settingsRevision();
    }

    /// **Never a stale theme**: when the project's settings moved — a hand
    /// edit of `project.json`'s `theme`, the agent's `set_theme`, an undo —
    /// fields the person has not edited are read again; edited ones stay
    /// theirs until Apply.
    fn follow(self: *ThemeSheet, session: *Session) void {
        if (session.settingsRevision() == self.seen_revision) return;
        const drafted = self.values;
        const read_before = self.baseline;
        self.refresh(session);
        for (&self.values, drafted, read_before) |*value, mine, before| {
            if (!std.mem.eql(u8, &mine, &before)) value.* = mine;
        }
    }

    fn fill(self: *ThemeSheet, theme: *const theme_mod.Theme) void {
        inline for (fields, 0..) |field, index| {
            @memset(&self.values[index], 0);
            switch (field.kind) {
                .font => {
                    const font = theme.getFont();
                    @memcpy(self.values[index][0..font.len], font);
                },
                .color => {
                    const color = @field(theme, field.name);
                    var rgba: [4]u8 = undefined;
                    for (color, 0..) |value, lane| rgba[lane] = @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
                    _ = std.fmt.bufPrint(&self.values[index], "#{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{ rgba[0], rgba[1], rgba[2], rgba[3] }) catch unreachable;
                },
                .number => {
                    _ = std.fmt.bufPrint(&self.values[index], "{d}", .{@field(theme, field.name)}) catch unreachable;
                },
            }
        }
    }

    pub fn apply(self: *ThemeSheet, session: *Session) bool {
        var buffer: [4096]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        var json: std.json.Stringify = .{ .writer = &writer };
        json.beginObject() catch unreachable;
        for (fields, 0..) |field, index| {
            const value = std.mem.sliceTo(&self.values[index], 0);
            json.objectField(field.name) catch unreachable;
            switch (field.kind) {
                .font => {
                    if (value.len > theme_mod.max_font_len) {
                        self.problem = "Font name is too long.";
                        return false;
                    }
                    json.write(value) catch unreachable;
                },
                .color => {
                    if (theme_mod.parseHex(value) == null) {
                        self.problem = "Use a colour such as #4488ff or #4488ffff.";
                        return false;
                    }
                    json.write(value) catch unreachable;
                },
                .number => {
                    const number = std.fmt.parseFloat(f32, value) catch {
                        self.problem = "Sizes must be numbers.";
                        return false;
                    };
                    if (!std.math.isFinite(number) or number < 0 or number > 4096) {
                        self.problem = "Sizes must be between 0 and 4096.";
                        return false;
                    }
                    json.write(number) catch unreachable;
                },
            }
        }
        json.endObject() catch unreachable;
        session.ops().setTheme(.{ .json = writer.buffered() }) catch {
            self.problem = "The theme could not be saved.";
            return false;
        };
        self.problem = "";
        self.refresh(session);
        return true;
    }

    pub fn draw(self: *ThemeSheet, session: *Session, scene: ds.GlassSceneHandle, rect: dvui.Rect) Outcome {
        self.follow(session);
        const theme = ds.tokens.current;
        var sheet = ds.glass(@src()).rect(rect).scene(scene).tag("theme-sheet").padding(layout.snap(theme.space_lg)).gap(0).radius(theme.radius_lg).draw();
        defer sheet.deinit();
        chrome.focusGlassOnPress(sheet);
        var outcome: Outcome = .none;
        {
            var title_group = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
            defer title_group.deinit();
            var header = rowBox(@src(), 0);
            defer header.deinit();
            dvui.labelNoFmt(@src(), "Game theme", .{}, .{ .font = ds.fontMedium(theme.font_size_lg), .color_text = .{ .color = chrome.onGlass(.primary) }, .gravity_y = 0.5 });
            ds.spacer(@src());
            if (ds.iconButton(@src(), "close_theme", ds.icons.x).variant(.ghost).draw()) return .close;
        }
        {
            var row = rowBox(@src(), 0);
            defer row.deinit();
            inline for (.{ "clean", "pixel", "rounded" }, 0..) |preset, index| {
                var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = index, .min_size_content = .{ .w = layout.snap(96), .h = layout.snap(layout.control_height) }, .max_size_content = .{ .w = layout.snap(96), .h = layout.snap(layout.control_height) } });
                defer cell.deinit();
                if (ds.button(@src(), preset).idExtra(index).tag("theme." ++ preset).variant(.outlined).size(.sm).expand(.horizontal).draw()) {
                    session.ops().setTheme(.{ .preset = preset }) catch {
                        self.problem = "The theme could not be saved.";
                        return .none;
                    };
                    self.refresh(session);
                    self.problem = "";
                    outcome = .changed;
                }
            }
        }
        {
            const height = layout.snapDown(@max(28, rect.h - 2 * layout.snap(theme.space_lg) - 3 * layout.snap(layout.control_height) - (if (self.problem.len > 0) @as(f32, 28) else 0)));
            var viewport = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .min_size_content = .{ .w = 0, .h = height }, .max_size_content = .{ .w = dvui.max_float_safe, .h = height } });
            defer viewport.deinit();
            var scroll = ds.scrollArea(@src()).expand(.both).draw();
            defer scroll.deinit();
            inline for (fields, 0..) |field, index| {
                var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .id_extra = index, .expand = .horizontal, .min_size_content = .{ .w = 0, .h = layout.snap(40) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(40) } });
                dvui.labelNoFmt(@src(), field.label, .{}, .{ .min_size_content = .{ .w = 144 }, .max_size_content = .{ .w = 144, .h = dvui.max_float_safe }, .gravity_y = 0.5, .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.primary) } });
                var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .gravity_y = 0.5, .min_size_content = .{ .w = 0, .h = layout.snap(40) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(40) }, .tag = "theme.field." ++ field.name });
                _ = @import("inspect_drawer.zig").textFieldEx(@src(), index, &self.values[index], .{ .fill_cell = true });
                cell.deinit();
                row.deinit();
            }
        }
        if (self.problem.len > 0) dvui.labelNoFmt(@src(), self.problem, .{}, .{ .font = ds.font(theme.font_size_md), .color_text = .{ .color = theme.destructive } });
        if (ds.button(@src(), "Apply theme").tag("theme.apply").size(.sm).draw() and self.apply(session)) outcome = .changed;
        for (dvui.events()) |*event| {
            if (event.handled or event.evt != .key) continue;
            if (event.evt.key.action == .down and event.evt.key.code == .escape) {
                event.handled = true;
                return .close;
            }
        }
        return outcome;
    }
};

fn rowBox(src: std.builtin.SourceLocation, index: usize) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .horizontal, .gap = layout.snap(ds.tokens.current.space_sm) }, .{ .id_extra = index, .expand = .horizontal, .min_size_content = .{ .w = 0, .h = layout.snap(layout.control_height) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(layout.control_height) } });
}
