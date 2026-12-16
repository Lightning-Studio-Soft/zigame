//! Game identity drafts within Settings > Game > Project details.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const drawer = @import("inspect_drawer.zig");
const model = @import("../project/metadata_settings.zig");
const Session = @import("../ops/ops.zig").Session;

pub const Outcome = enum { none, back, saved };
pub const Page = struct {
    version: [model.max_version_bytes + 1]u8 = @splat(0),
    author: [model.max_author_bytes + 1]u8 = @splat(0),
    icon: [model.max_icon_bytes + 1]u8 = @splat(0),
    problem: []const u8 = "",
    read_ok: bool = false,
    scroll: dvui.ScrollInfo = .{},

    pub fn show(self: *Page, session: *Session, allocator: std.mem.Allocator) void {
        self.read_ok = false;
        const json = session.ops().getMetadataSettings(allocator) catch {
            self.problem = "Project details could not be read.";
            return;
        };
        defer allocator.free(json);
        const parsed = std.json.parseFromSlice(model.Settings, allocator, json, .{}) catch {
            self.problem = "Project details could not be read.";
            return;
        };
        defer parsed.deinit();
        self.read(parsed.value);
        self.read_ok = true;
    }

    fn read(self: *Page, value: model.Settings) void {
        copy(&self.version, value.version);
        copy(&self.author, value.author);
        copy(&self.icon, value.icon);
        self.problem = "";
        self.scroll = .{};
    }

    fn apply(self: *Page, session: *Session, allocator: std.mem.Allocator) bool {
        self.problem = "";
        const value: model.Settings = .{
            .version = std.mem.sliceTo(&self.version, 0),
            .author = std.mem.sliceTo(&self.author, 0),
            .icon = std.mem.sliceTo(&self.icon, 0),
        };
        if (!model.validVersion(value.version)) {
            self.problem = "Version: use dotted numbers, for example 1.2.0.";
            return false;
        }
        if (!model.validIconPath(value.icon)) {
            self.problem = "Icon: use a PNG path under assets/, or leave blank.";
            return false;
        }
        value.validate() catch {
            self.problem = "Author: use up to 255 bytes of plain text.";
            return false;
        };
        const json = value.json(allocator) catch {
            self.problem = "Project details could not be prepared.";
            return false;
        };
        defer allocator.free(json);
        session.ops().setMetadataSettings(json) catch |err| {
            self.problem = if (err == error.InvalidField) "Icon: use a readable square PNG (16 to 4096 px)." else "Project details could not be saved.";
            return false;
        };
        return true;
    }

    pub fn draw(self: *Page, session: *Session, allocator: std.mem.Allocator, rect: dvui.Rect) Outcome {
        const theme = ds.tokens.current;
        {
            const height = layout.snapDown(@max(40, rect.h - 2 * layout.snap(theme.space_lg) - 2 * layout.snap(layout.control_height) - layout.snap(68)));
            var viewport = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .min_size_content = .{ .h = height }, .max_size_content = .{ .w = dvui.max_float_safe, .h = height }, .tag = "metadata.viewport" });
            defer viewport.deinit();
            var scroll = dvui.scrollArea(@src(), .{ .scroll_info = &self.scroll, .frame_viewport = .{ .x = 0, .y = layout.snapDown(self.scroll.viewport.y) }, .vertical_bar = .auto_overlay }, .{ .expand = .both, .background = false, .color_text = .{ .color = chrome.onGlass(.weak) } });
            defer scroll.deinit();
            var fields = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .padding = .{ .w = layout.snap(theme.space_lg) } });
            defer fields.deinit();
            field(@src(), "Version", "metadata.version", &self.version, "0.0.0");
            field(@src(), "Author", "metadata.author", &self.author, "Your name or studio");
            field(@src(), "Icon", "metadata.icon", &self.icon, "assets/icon.png");
        }
        {
            var status = row(@src(), 28);
            defer status.deinit();
            dvui.labelNoFmt(@src(), if (self.problem.len > 0) self.problem else "Used by the next game launch and package.", .{}, .{ .gravity_y = 0.5, .font = ds.font(theme.font_size_md), .color_text = .{ .color = if (self.problem.len > 0) theme.destructive else chrome.onGlass(.weak) }, .tag = if (self.problem.len > 0) "metadata.problem" else null });
        }
        var footer = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
        defer footer.deinit();
        var buttons = row(@src(), layout.control_height);
        defer buttons.deinit();
        if (ds.button(@src(), "Apply project details").tag("metadata.apply").disabled(!self.read_ok).variant(.filled).size(.sm).draw() and self.apply(session, allocator)) return .saved;
        ds.spacer(@src());
        if (ds.button(@src(), "Reset").tag("metadata.reset").size(.sm).draw()) self.read(.{});
        if (ds.button(@src(), "Back").tag("metadata.back").size(.sm).draw()) return .back;
        return .none;
    }
};

fn copy(buffer: []u8, text: []const u8) void {
    @memset(buffer, 0);
    const length = @min(buffer.len - 1, text.len);
    @memcpy(buffer[0..length], text[0..length]);
}

fn row(src: std.builtin.SourceLocation, height: f32) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .horizontal, .gap = layout.snap(ds.tokens.current.space_sm) }, .{ .expand = .horizontal, .min_size_content = .{ .h = layout.snap(height) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(height) } });
}

fn field(src: std.builtin.SourceLocation, title: []const u8, tag: []const u8, buffer: []u8, placeholder: []const u8) void {
    const theme = ds.tokens.current;
    var line = row(src, 40);
    defer line.deinit();
    dvui.labelNoFmt(@src(), title, .{}, .{ .gravity_y = 0.5, .min_size_content = .{ .w = layout.snap(64) }, .max_size_content = .{ .w = layout.snap(64), .h = dvui.max_float_safe }, .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.primary) } });
    var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .both, .tag = tag });
    defer cell.deinit();
    _ = drawer.textFieldEx(@src(), 0, buffer, .{ .fill_cell = true, .placeholder = placeholder });
}
