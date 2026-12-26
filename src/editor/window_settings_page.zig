//! Settings → Game window: the next run's window, drafted and saved through
//! the same `set_window_settings` the CLI and the agent use.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const chrome = @import("theme_dvui.zig");
const rows = @import("settings_rows.zig");
const settings_patch = @import("settings_patch.zig");
const Session = @import("../ops/ops.zig").Session;
const Window = @import("../project/manifest.zig").Window;

const Allocator = std.mem.Allocator;

pub const title_tag = "settings.window.title";
pub const width_tag = "settings.window.width";
pub const height_tag = "settings.window.height";
pub const fullscreen_tag = "settings.window.fullscreen";
pub const vsync_tag = "settings.window.vsync";
pub const apply_tag = "settings.window.apply";
pub const problem_tag = "settings.window.problem";

pub const Page = struct {
    title: [Window.max_title_bytes + 1]u8 = @splat(0),
    width: [16]u8 = @splat(0),
    height: [16]u8 = @splat(0),
    fullscreen: bool = false,
    vsync: bool = true,
    /// The same as they were read: Apply writes what is not so any more.
    was: Was = .{},
    problem: []const u8 = "",
    scroll: dvui.ScrollInfo = .{},

    const Was = struct {
        title: [Window.max_title_bytes + 1]u8 = @splat(0),
        width: [16]u8 = @splat(0),
        height: [16]u8 = @splat(0),
        fullscreen: bool = false,
        vsync: bool = true,
    };

    pub fn show(self: *Page, session: *Session, allocator: Allocator) void {
        self.problem = "";
        const bytes = session.ops().getWindowSettings(allocator) catch {
            self.problem = "Window settings could not be read.";
            return;
        };
        defer allocator.free(bytes);
        const parsed = std.json.parseFromSlice(Window, allocator, bytes, .{}) catch {
            self.problem = "Window settings could not be read.";
            return;
        };
        defer parsed.deinit();
        const value = parsed.value;
        self.title = @splat(0);
        @memcpy(self.title[0..value.title.len], value.title);
        self.width = @splat(0);
        self.height = @splat(0);
        _ = std.fmt.bufPrint(&self.width, "{d}", .{value.width}) catch unreachable;
        _ = std.fmt.bufPrint(&self.height, "{d}", .{value.height}) catch unreachable;
        self.fullscreen = value.fullscreen;
        self.vsync = value.vsync;
        settings_patch.keep(&self.was, self);
    }

    /// The window a draft (the page, or the page as it was read) asks for.
    fn valueOf(draft: anytype) error{ Size, Title }!Window {
        const width = std.fmt.parseInt(u32, std.mem.sliceTo(&draft.width, 0), 10) catch 0;
        const height = std.fmt.parseInt(u32, std.mem.sliceTo(&draft.height, 0), 10) catch 0;
        if (width == 0 or height == 0 or width > Window.max_dimension or height > Window.max_dimension) return error.Size;
        const value: Window = .{
            .title = std.mem.sliceTo(&draft.title, 0),
            .width = width,
            .height = height,
            .fullscreen = draft.fullscreen,
            .vsync = draft.vsync,
        };
        value.validate() catch return error.Title;
        return value;
    }

    /// Save what was changed. True when there was something and the file has it.
    fn apply(self: *Page, session: *Session, allocator: Allocator) bool {
        const value = valueOf(self) catch |err| {
            self.problem = switch (err) {
                error.Size => "Size must be 1 to 65535 whole pixels.",
                error.Title => "Enter a valid window title.",
            };
            return false;
        };
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const patch = settings_patch.changed(arena_state.allocator(), value, valueOf(&self.was) catch null) catch {
            self.problem = "Not enough memory to save settings.";
            return false;
        };
        if (patch) |json| session.ops().setWindowSettings(json) catch {
            self.problem = "Window settings could not be saved.";
            return false;
        };
        // The file may have moved on since the page was read.
        self.show(session, allocator);
        return patch != null;
    }

    /// True only after Apply saved the draft.
    pub fn draw(self: *Page, session: *Session, allocator: Allocator, height: f32) bool {
        {
            const body = rows.body(@src(), &self.scroll, height - rows.footerHeight(), "window.viewport");
            defer body.end();
            var card = rows.card(@src(), 0, null);
            defer card.end();
            card.field(@src(), .window_title, title_tag, &self.title, session.project.manifest().name, rows.text_width);
            {
                var line = card.row(@src(), .window_size, .{ .control = .wide });
                defer line.end();
                _ = rows.fieldCell(@src(), 0x200, width_tag, &self.width, .{ .placeholder = "Width", .width = rows.number_width, .fill = line.stacked });
                dvui.labelNoFmt(@src(), "×", .{}, .{
                    .padding = .{},
                    .gravity_y = 0.5,
                    .font = ds.font(ds.tokens.current.font_size_md),
                    .color_text = .{ .color = chrome.onGlass(.weak) },
                });
                _ = rows.fieldCell(@src(), 0x201, height_tag, &self.height, .{ .placeholder = "Height", .width = rows.number_width, .fill = line.stacked });
            }
            _ = card.toggle(@src(), .fullscreen, fullscreen_tag, &self.fullscreen);
            _ = card.toggle(@src(), .vsync, vsync_tag, &self.vsync);
        }
        const footer = rows.footer(@src(), self.problem, problem_tag);
        defer footer.end();
        return rows.applyButton(@src(), "Apply", apply_tag, true) and self.apply(session, allocator);
    }
};
