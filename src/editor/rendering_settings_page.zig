//! **Settings → Rendering** (`project.json` → `rendering`): how large the scene is
//! drawn, how fine its air is, the effects a camera starts from, and how much memory
//! its textures may take.
//!
//! One draft of all of it. Apply saves what was changed and nothing else, as one
//! patch through the shared operation: an effect written with the rest of the block
//! once took `resolution` and `air_quality` out of the file.
//!
//! The rows are the project's own values. What a player chose for themselves (a
//! `Setting` on the game's options screen, `gameflow_ops.renderingSettings`) is
//! neither shown here nor saved.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const rows = @import("settings_rows.zig");
const settings_keys = @import("settings_keys.zig");
const Setting = @import("settings_catalog.zig").Setting;
const model = @import("../project/rendering_settings.zig");
const Session = @import("../ops/ops.zig").Session;
const Upscaler = model.Resolution.Upscaler;

/// Opens the rows that only a few people look for.
pub const more_tag = "rendering.more";

const Keys = settings_keys.Keys(.rendering, &.{ .scene_size, .upscaler, .held_frame_rate, .picture_quality, .quality_when, .least_scene_size, .most_scene_size, .sharpness, .air_quality, .cloud_quality, .weather_quality, .texture_budget, .texture_streaming });
/// The rows behind "More".
const behind_more = [_]Setting{ .least_scene_size, .most_scene_size, .sharpness, .picture_quality, .quality_when };
/// What `resolution` can say besides how a smaller scene fills the window.
const sizing = [_]Setting{ .scene_size, .held_frame_rate } ++ behind_more;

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
    /// How large the scene is drawn, its air and its textures.
    keys: Keys = .{},
    more_open: bool = false,
    /// The effects as the file has them: Apply leaves alone what nobody changed.
    saved_effects: ?model.PostProcess = null,
    has_defaults: bool = false,
    /// The saved values the draft starts from, so the effects this page has
    /// no row for (SSAO, depth of field, …, set through the CLI or the agent)
    /// survive an Apply instead of falling back to their defaults. What has a
    /// row is at its default here.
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
        self.more_open = false;
        self.keys.take(parsed.value);
        self.saved_effects = parsed.value.post_process;
        self.read(parsed.value.post_process);
        self.read_ok = true;
    }

    fn read(self: *Page, effects: ?model.PostProcess) void {
        self.problem = "";
        self.has_defaults = effects != null;
        const post = effects orelse model.PostProcess{};
        const plain = model.PostProcess{};
        self.base = post;
        self.base.enabled = plain.enabled;
        self.base.tonemap = plain.tonemap;
        self.base.fxaa = plain.fxaa;
        inline for (numbers) |spec| {
            const field_name = if (spec.channel == null) spec.field else "color_tint";
            @field(self.base, field_name) = @field(plain, field_name);
        }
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

    /// The effects as the rows say them; null for none in the file.
    fn draft(self: *Page) error{InvalidDraft}!?model.PostProcess {
        if (!self.has_defaults) return null;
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
        return post;
    }

    /// Save what was changed, as one patch. True when there was something and the
    /// file has it.
    fn apply(self: *Page, session: *Session, allocator: std.mem.Allocator) bool {
        self.problem = "";
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var patch = self.sizes(arena, session) catch {
            const at = self.keys.problem_at orelse return false;
            if (std.mem.indexOfScalar(Setting, &behind_more, at) != null) self.more_open = true;
            return false;
        };
        const effects = self.draft() catch return false;
        if (!std.meta.eql(effects, self.saved_effects)) self.putEffects(arena, &patch, effects) catch {
            self.problem = "Rendering settings could not be prepared.";
            return false;
        };
        if (patch.count() == 0) {
            // The file may have moved on since the page was read; how the page is
            // looked at stays.
            const before = self.*;
            self.show(session, allocator);
            self.scroll = before.scroll;
            self.more_open = before.more_open;
            self.keys.own_values = before.keys.own_values;
            return false;
        }
        return self.keys.send(arena, session, patch);
    }

    /// What was changed on the rows that are keys.
    fn sizes(self: *Page, arena: std.mem.Allocator, session: *Session) error{Refused}!std.json.ObjectMap {
        const patch = try self.keys.changes(arena, session);
        const least = self.keys.number(.least_scene_size) orelse return patch;
        const most = self.keys.number(.most_scene_size) orelse return patch;
        // The one thing no row can see for itself.
        if (least > most) return self.keys.refuse(.least_scene_size, "the largest is {d}.", .{most});
        return patch;
    }

    /// The effects that were changed, or none of them any more. What was written
    /// of the others while the page was open stays.
    fn putEffects(self: *const Page, arena: std.mem.Allocator, patch: *std.json.ObjectMap, effects: ?model.PostProcess) !void {
        const wanted = effects orelse return patch.put(arena, "post_process", .null);
        const before = self.saved_effects orelse model.PostProcess{};
        var changed: std.json.ObjectMap = .empty;
        inline for (@typeInfo(model.PostProcess).@"struct".field_names) |field_name| {
            const value = @field(wanted, field_name);
            if (!std.meta.eql(value, @field(before, field_name))) try changed.put(arena, field_name, try jsonOf(arena, value));
        }
        try patch.put(arena, "post_process", .{ .object = changed });
    }

    /// An effect as the file has it: 0.1 stays 0.1, not what an f32 makes of it.
    fn jsonOf(arena: std.mem.Allocator, value: anytype) !std.json.Value {
        switch (@typeInfo(@TypeOf(value))) {
            .bool => return .{ .bool = value },
            .@"enum" => return .{ .string = @tagName(value) },
            .array => {
                var list: std.json.Array = .init(arena);
                for (value) |channel| try list.append(try jsonOf(arena, channel));
                return .{ .array = list };
            },
            else => return .{ .number_string = try std.fmt.allocPrint(arena, "{d}", .{value}) },
        }
    }

    // ─── How large the scene is drawn ───────────────────────────────────────

    /// Whether `resolution` has something to say besides how a smaller scene
    /// fills the window.
    fn sized(self: *const Page) bool {
        inline for (sizing) |setting| {
            if (!self.keys.atRest(setting)) return true;
        }
        return false;
    }

    /// After a row of the group was used. **A `resolution` that is there draws the
    /// scene over time, at 100 % too**, which costs more than having none. So a
    /// press on 100 % takes "Over time" along when nothing else needs it, and as
    /// large as the window is no block again; with the first that needs it, it is
    /// back. No other row takes away what somebody chose there.
    fn settle(self: *Page, used: Setting) void {
        if (self.sized()) {
            if (self.upscaler() == null) self.keys.set(.upscaler, self.keys.savedText(.upscaler));
        } else if (used == .scene_size and self.upscaler() == .temporal) self.keys.set(.upscaler, "");
    }

    /// The one that was chosen, or that the file has.
    fn upscaler(self: *const Page) ?Upscaler {
        return std.meta.stringToEnum(Upscaler, self.keys.text(.upscaler));
    }

    fn upscalerRow(self: *Page, card: *rows.Card) void {
        var line = card.row(@src(), .upscaler, comptime Keys.rowOptions(.upscaler));
        defer line.end();
        const chosen = self.upscaler();
        // A smaller scene is drawn over time unless the file says otherwise.
        const shown: ?Upscaler = chosen orelse if (self.sized()) .temporal else null;
        if (!self.keys.control(&line, .upscaler, nameOf(shown))) return;
        if (self.upscaler() != shown) return;
        // The same one again. At 100 % nothing needs it, so that takes it back.
        self.keys.set(.upscaler, if (self.sized()) nameOf(chosen) else "");
    }

    fn nameOf(one: ?Upscaler) []const u8 {
        return if (one) |known| @tagName(known) else "";
    }

    // ─── The page ───────────────────────────────────────────────────────────

    /// True only when Apply successfully persists the draft.
    pub fn draw(self: *Page, session: *Session, allocator: std.mem.Allocator, height: f32) bool {
        {
            const body = rows.body(@src(), &self.scroll, height - rows.footerHeight(), "rendering.viewport");
            defer body.end();
            {
                var card = rows.card(@src(), 4, "The scene's size");
                defer card.end();
                if (self.keys.row(@src(), &card, .scene_size)) self.settle(.scene_size);
                self.upscalerRow(&card);
                if (self.keys.row(@src(), &card, .held_frame_rate)) self.settle(.held_frame_rate);
                inline for (behind_more) |setting| {
                    if (rows.asked(setting)) self.more_open = true;
                }
                card.more(@src(), 0, more_tag, &self.more_open);
                if (self.more_open) {
                    inline for (behind_more) |setting| {
                        if (self.keys.row(@src(), &card, setting)) self.settle(setting);
                    }
                }
            }
            {
                var card = rows.card(@src(), 5, "Air and weather");
                defer card.end();
                _ = self.keys.row(@src(), &card, .air_quality);
                _ = self.keys.row(@src(), &card, .cloud_quality);
                _ = self.keys.row(@src(), &card, .weather_quality);
            }
            {
                var card = rows.card(@src(), 0, "Effects");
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
                    const modes = [_]model.Tonemap{ .aces, .reinhard, .none };
                    const tags = [_][]const u8{ "rendering.tonemap.aces", "rendering.tonemap.reinhard", "rendering.tonemap.none" };
                    if (line.choose(&.{ "ACES", "Reinhard", "None" }, &tags, std.mem.findScalar(model.Tonemap, &modes, self.tonemap))) |index| {
                        self.tonemap = modes[index];
                        self.has_defaults = true;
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
            {
                var card = rows.card(@src(), 6, "Textures");
                defer card.end();
                _ = self.keys.row(@src(), &card, .texture_budget);
                _ = self.keys.row(@src(), &card, .texture_streaming);
            }
        }
        const footer = rows.footer(@src(), if (self.problem.len > 0) self.problem else self.keys.problem, "rendering.problem");
        defer footer.end();
        if (ds.button(@src(), "Reset").tag("rendering.reset").variant(.ghost).size(.sm).draw()) {
            self.keys.reset();
            self.read(null);
        }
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
