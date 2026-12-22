//! Drafted rendering defaults; Apply saves through the shared operation.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const rows = @import("settings_rows.zig");
const Setting = @import("settings_catalog.zig").Setting;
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
    pub fn draw(self: *Page, session: *Session, allocator: std.mem.Allocator, height: f32) bool {
        {
            const body = rows.body(@src(), &self.scroll, height - rows.footerHeight(), "rendering.viewport");
            defer body.end();
            {
                var card = rows.card(@src(), 0, null);
                defer card.end();
                if (card.toggle(@src(), .effects, "rendering.enabled", &self.enabled)) self.has_defaults = true;
                if (card.toggle(@src(), .fxaa, "rendering.fxaa", &self.fxaa)) self.has_defaults = true;
            }
            {
                var card = rows.card(@src(), 1, "Light");
                defer card.end();
                {
                    var line = card.row(@src(), .tone_mapping, .{ .control = .wide });
                    defer line.end();
                    inline for (.{ model.Tonemap.aces, model.Tonemap.reinhard, model.Tonemap.none }, .{ "ACES", "Reinhard", "None" }) |mode, title| {
                        if (ds.button(@src(), title).idExtra(@backingInt(mode)).tag("rendering.tonemap." ++ @tagName(mode)).size(.sm).variant(if (self.tonemap == mode) .filled else .outlined).draw()) {
                            self.tonemap = mode;
                            self.has_defaults = true;
                        }
                    }
                }
                self.number(&card, .exposure, 0);
                self.number(&card, .bloom, 1);
                self.number(&card, .bloom_threshold, 2);
            }
            {
                var card = rows.card(@src(), 2, "Color");
                defer card.end();
                self.number(&card, .saturation, 4);
                self.number(&card, .contrast, 5);
                var line = card.row(@src(), .tint, .{ .control = .wide });
                defer line.end();
                inline for (6..9) |index| self.valueField(index, 72, line.stacked);
            }
            {
                var card = rows.card(@src(), 3, "Lens and film");
                defer card.end();
                self.number(&card, .vignette, 3);
                self.number(&card, .color_fringe, 9);
                self.number(&card, .film_grain, 10);
                self.number(&card, .grain_seed, 11);
            }
        }
        const footer = rows.footer(@src(), self.problem, "rendering.problem");
        defer footer.end();
        if (ds.button(@src(), "Reset").tag("rendering.reset").variant(.ghost).size(.sm).draw()) self.read(.{});
        return rows.applyButton(@src(), "Apply", "rendering.apply", self.read_ok) and self.apply(session, allocator);
    }

    /// One number's row: `index` is its place in `numbers`.
    fn number(self: *Page, card: *rows.Card, setting: Setting, comptime index: usize) void {
        var line = card.row(@src(), setting, .{});
        defer line.end();
        self.valueField(index, rows.number_width, false);
    }

    fn valueField(self: *Page, comptime index: usize, width: f32, fill: bool) void {
        const before = self.values[index];
        _ = rows.fieldCell(@src(), 0xe00 + index, "rendering." ++ numbers[index].field, &self.values[index], .{ .width = width, .fill = fill });
        if (!std.mem.eql(u8, &before, &self.values[index])) self.has_defaults = true;
    }
};
