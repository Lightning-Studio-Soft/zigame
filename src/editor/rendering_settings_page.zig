//! Drafted rendering defaults; Apply saves through the shared operation.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const chrome = @import("theme_dvui.zig");
const drawer = @import("inspect_drawer.zig");
const model = @import("../project/rendering_settings.zig");
const Session = @import("../ops/ops.zig").Session;

const Number = struct { field: []const u8, label: []const u8, minimum: f32, maximum: f32, channel: ?usize = null };
const numbers = [_]Number{
    .{ .field = "exposure", .label = "Exposure (EV)", .minimum = -32, .maximum = 32 },
    .{ .field = "bloom", .label = "Bloom", .minimum = 0, .maximum = 1 },
    .{ .field = "bloom_threshold", .label = "Bloom threshold", .minimum = 0, .maximum = 1e6 },
    .{ .field = "vignette", .label = "Vignette", .minimum = 0, .maximum = 1 },
    .{ .field = "saturation", .label = "Saturation", .minimum = 0, .maximum = 1024 },
    .{ .field = "contrast", .label = "Contrast", .minimum = 0, .maximum = 1024 },
    .{ .field = "tint_red", .label = "Tint red", .minimum = 0, .maximum = 1024, .channel = 0 },
    .{ .field = "tint_green", .label = "Tint green", .minimum = 0, .maximum = 1024, .channel = 1 },
    .{ .field = "tint_blue", .label = "Tint blue", .minimum = 0, .maximum = 1024, .channel = 2 },
    .{ .field = "chromatic_aberration", .label = "Color fringe", .minimum = 0, .maximum = 1 },
    .{ .field = "film_grain", .label = "Film grain", .minimum = 0, .maximum = 1 },
    .{ .field = "grain_seed", .label = "Grain seed", .minimum = -1e6, .maximum = 1e6 },
};

pub const Page = struct {
    has_defaults: bool = false,
    /// The saved values the draft starts from, so the effects this page has
    /// no row for (SSAO, depth of field, …, set through the CLI or the agent)
    /// survive an Apply instead of falling back to their defaults.
    base: model.PostProcess = .{},
    enabled: bool = false,
    tonemap: model.Tonemap = .aces,
    fxaa: bool = false,
    values: [numbers.len][64]u8 = @splat(@splat(0)),
    problem: []const u8 = "",
    problem_buffer: [120]u8 = @splat(0),
    read_ok: bool = false,
    scroll: dvui.ScrollInfo = .{},

    /// Read saved settings into an independent draft.
    pub fn show(self: *Page, session: *Session, allocator: std.mem.Allocator) void {
        self.read_ok = false;
        const json = session.ops().getRenderingSettings(allocator) catch {
            self.problem = "Rendering settings could not be read.";
            return;
        };
        defer allocator.free(json);
        const parsed = std.json.parseFromSlice(model.Settings, allocator, json, .{}) catch {
            self.problem = "Rendering settings could not be read.";
            return;
        };
        defer parsed.deinit();
        self.read(parsed.value);
        self.read_ok = true;
    }

    fn read(self: *Page, settings: model.Settings) void {
        self.problem = "";
        self.has_defaults = settings.post_process != null;
        const post = settings.post_process orelse model.PostProcess{};
        self.base = post;
        self.enabled = self.has_defaults and post.enabled;
        self.tonemap = post.tonemap;
        self.fxaa = post.fxaa;
        self.scroll = .{};
        inline for (numbers, 0..) |spec, index| {
            const value = if (spec.channel) |channel| post.color_tint[channel] else @field(post, spec.field);
            self.values[index] = @splat(0);
            _ = std.fmt.bufPrint(&self.values[index], "{d}", .{value}) catch "";
        }
    }

    fn draft(self: *Page) error{InvalidDraft}!model.Settings {
        if (!self.has_defaults) return .{};
        var post = self.base;
        post.enabled = self.enabled;
        post.tonemap = self.tonemap;
        post.fxaa = self.fxaa;
        inline for (numbers, 0..) |spec, index| {
            const value = std.fmt.parseFloat(f32, std.mem.trim(u8, std.mem.sliceTo(&self.values[index], 0), " \t")) catch {
                self.problem = std.fmt.bufPrint(&self.problem_buffer, "{s}: enter a number.", .{spec.label}) catch "Enter a valid number.";
                return error.InvalidDraft;
            };
            if (!std.math.isFinite(value) or value < spec.minimum or value > spec.maximum) {
                self.problem = std.fmt.bufPrint(&self.problem_buffer, "{s}: use {d} to {d}.", .{ spec.label, spec.minimum, spec.maximum }) catch "Value is outside the supported range.";
                return error.InvalidDraft;
            }
            if (spec.channel) |channel| post.color_tint[channel] = value else @field(post, spec.field) = value;
        }
        post.validate() catch {
            self.problem = "Check effect values before applying.";
            return error.InvalidDraft;
        };
        return .{ .post_process = post };
    }

    fn apply(self: *Page, session: *Session, allocator: std.mem.Allocator) bool {
        self.problem = "";
        const settings = self.draft() catch return false;
        const json = settings.json(allocator) catch {
            self.problem = "Rendering settings could not be prepared.";
            return false;
        };
        defer allocator.free(json);
        session.ops().setRenderingSettings(json) catch {
            self.problem = "Rendering settings could not be saved.";
            return false;
        };
        return true;
    }

    /// True only when Apply successfully persists the draft.
    pub fn draw(self: *Page, session: *Session, allocator: std.mem.Allocator, rect: dvui.Rect) bool {
        const theme = ds.tokens.current;
        {
            const height = layout.snapDown(@max(40, rect.h - 2 * layout.snap(theme.space_lg) - 2 * layout.snap(layout.control_height) - layout.snap(68)));
            var viewport = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .min_size_content = .{ .h = height }, .max_size_content = .{ .w = dvui.max_float_safe, .h = height }, .tag = "rendering.viewport" });
            defer viewport.deinit();
            {
                var heading = row(@src(), 0, layout.control_height);
                defer heading.deinit();
                if (checkbox(@src(), "Enable effects", "rendering.enabled", &self.enabled)) self.has_defaults = true;
                ds.spacer(@src());
                if (ds.button(@src(), "Reset").tag("rendering.reset").size(.sm).draw()) self.read(.{});
            }
            var scroll = dvui.scrollArea(@src(), .{
                .scroll_info = &self.scroll,
                .frame_viewport = .{ .x = 0, .y = layout.snapDown(self.scroll.viewport.y) },
                .vertical_bar = .auto_overlay,
            }, .{ .expand = .both, .background = false, .color_text = .{ .color = chrome.onGlass(.weak) } });
            defer scroll.deinit();
            // Leave the overlay scrollbar its own gutter so it never covers a
            // value field or steals the field's right-edge pointer target.
            var controls = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .padding = .{ .w = layout.snap(theme.space_lg) } });
            defer controls.deinit();
            {
                var line = row(@src(), 0, layout.control_height);
                defer line.deinit();
                label(@src(), "Tone mapping");
                var choices = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_2xs) }, .{ .expand = .horizontal, .gravity_y = 0.5 });
                defer choices.deinit();
                inline for (.{ model.Tonemap.aces, model.Tonemap.reinhard, model.Tonemap.none }, .{ "ACES", "Reinhard", "None" }) |mode, title| {
                    if (ds.button(@src(), title).idExtra(@backingInt(mode)).tag("rendering.tonemap." ++ @tagName(mode)).size(.sm).variant(if (self.tonemap == mode) .outlined else .ghost).draw()) {
                        self.tonemap = mode;
                        self.has_defaults = true;
                    }
                }
            }
            inline for (numbers, 0..) |spec, index| {
                var line = row(@src(), index, 40);
                defer line.deinit();
                label(@src(), spec.label);
                var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .both, .tag = "rendering." ++ spec.field });
                defer cell.deinit();
                const before = self.values[index];
                _ = drawer.textFieldEx(@src(), 0xe00 + index, &self.values[index], .{ .fill_cell = true });
                if (!std.mem.eql(u8, &before, &self.values[index])) self.has_defaults = true;
            }
            {
                var line = row(@src(), 0, 40);
                defer line.deinit();
                label(@src(), "Anti-aliasing");
                if (checkbox(@src(), "FXAA", "rendering.fxaa", &self.fxaa)) self.has_defaults = true;
            }
        }
        {
            var status = row(@src(), 0, 28);
            defer status.deinit();
            dvui.labelNoFmt(@src(), if (self.problem.len > 0) self.problem else "Per-camera effects take priority.", .{}, .{ .gravity_y = 0.5, .tag = if (self.problem.len > 0) "rendering.problem" else null, .font = ds.font(theme.font_size_md), .color_text = .{ .color = if (self.problem.len > 0) theme.destructive else chrome.onGlass(.weak) } });
        }
        return ds.button(@src(), "Apply rendering settings").tag("rendering.apply").disabled(!self.read_ok).variant(.filled).size(.sm).draw() and self.apply(session, allocator);
    }
};

fn row(src: std.builtin.SourceLocation, index: usize, height: f32) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .horizontal }, .{ .id_extra = index, .expand = .horizontal, .min_size_content = .{ .h = layout.snap(height) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(height) } });
}

// With dvui's label inset, so the text starts on the sheet title's column like every
// other page's ("every settings page's labels start on the sheet's text column").
fn label(src: std.builtin.SourceLocation, text: []const u8) void {
    const theme = ds.tokens.current;
    dvui.labelNoFmt(src, text, .{}, .{ .font = ds.font(theme.font_size_md), .color_text = .{ .color = chrome.onGlass(.primary) }, .min_size_content = .{ .w = layout.snap(140) }, .max_size_content = .{ .w = layout.snap(140), .h = dvui.max_float_safe }, .gravity_y = 0.5 });
}

fn checkbox(src: std.builtin.SourceLocation, text: []const u8, tag: []const u8, value: *bool) bool {
    var cell = dvui.box(src, .{ .dir = .horizontal }, .{ .gravity_y = 0.5, .min_size_content = .{ .h = layout.snap(layout.control_height) }, .tag = tag });
    defer cell.deinit();
    return ds.checkbox(@src(), value).size(.sm).label(text).draw();
}
