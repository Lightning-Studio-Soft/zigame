//! Label — a line of HUD text drawn over the game view.
//!
//! The component is data only: both hosts (the editor preview and `zigame run`)
//! collect every visible `Label` into screen-space items (`gpu/hud.zig`) and
//! draw them with one dedicated dvui window (`gpu/hud_dvui.zig`). Nothing here
//! knows about fonts or the GPU, so a `Label` round-trips through scene JSON,
//! the inspector, the JSON Schema and `self:set("Label", …)` like any other
//! component. See `docs/HUD.md`.
//!
//! Units: `size` and `offset` are pixels **at 1080p** and are scaled by
//! `target_height / 1080`, so a HUD authored once reads the same in a 640×360
//! preview, a 1280×720 window and a 4K screenshot.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const letters = @import("../util/letters.zig");
const variables = @import("variables.zig");
const ui_common = @import("ui_common.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;
pub const World = world_mod.World;

/// Where on the screen the text is pinned. The anchor is both the point the
/// `offset` starts from **and** the corner of the text placed on it, so
/// `top_right` keeps the text inside the frame as it grows, and `center`
/// centres it.
pub const Anchor = enum(u8) {
    top_left = 0,
    top = 1,
    top_right = 2,
    left = 3,
    center = 4,
    right = 5,
    bottom_left = 6,
    bottom = 7,
    bottom_right = 8,

    /// Horizontal fraction of the screen (and of the text box): 0 left, 1 right.
    pub fn fractionX(self: Anchor) f32 {
        return switch (self) {
            .top_left, .left, .bottom_left => 0.0,
            .top, .center, .bottom => 0.5,
            .top_right, .right, .bottom_right => 1.0,
        };
    }

    /// Vertical fraction of the screen (and of the text box): 0 top, 1 bottom.
    pub fn fractionY(self: Anchor) f32 {
        return switch (self) {
            .top_left, .top, .top_right => 0.0,
            .left, .center, .right => 0.5,
            .bottom_left, .bottom, .bottom_right => 1.0,
        };
    }
};

/// The two faces the engine always has, whatever the project ships. Anything
/// else in `Label.font` is a **project font**: a name in `project.json`'s
/// `fonts` map, pointing at a TTF/OTF under `assets/fonts/` (docs/ASSETS.md ->
/// "Fonts"). An empty name is `sans`.
pub const builtin_sans = "sans";
/// The monospace face: right for counters and timers, whose digits then stop
/// jittering as they change.
pub const builtin_mono = "mono";

/// Which face weight a label asks for: the same two words a `Text` widget
/// takes, so a HUD line and a screen line are styled with one vocabulary.
pub const Weight = ui_common.Weight;

/// Longest font name a `Label` can hold. dvui caps a family name at 50 bytes,
/// and `Project.max_font_name_len` is the matching limit on what may be
/// registered.
pub const max_font_len: usize = 48;

/// Longest text a label can hold, in bytes (the buffer keeps a NUL).
pub const max_text_len: usize = 255;

pub const Label = struct {
    /// The line to draw, UTF-8, up to 255 bytes. No wrapping and no newlines:
    /// one label is one line (use several labels for several lines).
    ///
    /// It may also be a **binding**: `"Coins: {coins} / {total}"` shows the
    /// game's variables and follows them as they change (`variables.zig`). The
    /// braces are what is authored and what is saved; the substituted line
    /// lives in `display` below and is what `getText` answers.
    text: [256]u8 = @splat(0),
    text_len: u8 = 0,
    /// Height of the text in pixels at 1080p; drawn at `size * height / 1080`,
    /// rounded to a whole pixel.
    size: f32 = 28,
    /// Text colour, RGBA 0..1.
    color: math.Vec = .{ 1, 1, 1, 1 },
    /// Which corner, edge or centre of the screen the text is pinned to.
    anchor: Anchor = .top_left,
    /// Nudge from the anchor in pixels at 1080p: +x right, +y down.
    offset: math.Vec = .{ 0, 0, 0, 0 },
    /// Off hides the label without removing it (and costs nothing to draw).
    visible: bool = true,
    /// **A name tag, not a HUD line.** On, the label is placed over the
    /// entity's own position in the world instead of being pinned to a corner
    /// of the screen: it follows what it names, the point it sits on is held
    /// to the frame (`keep_inside` holds the whole line), and it is skipped
    /// when it is behind the camera (`src/ui/world_label.zig`). `anchor` is then ignored and `offset` still
    /// nudges it in pixels.
    world: bool = false,
    /// Where the tag sits relative to the entity, in metres: the default is a
    /// metre above it, which is head height for a person-sized thing.
    world_offset: math.Vec = .{ 0, 1, 0, 0 },
    /// Maximum distance from the camera (metres) before a world label is hidden. 0 = unlimited.
    max_distance: f32 = 0,
    /// When true, a world label outside the viewport is hidden instead of clamped to the edge.
    hide_offscreen: bool = false,
    /// On, the whole line stays inside the picture: near an edge it slides in,
    /// with its outline and shadow, instead of being cut (`hud.corner`).
    keep_inside: bool = false,
    /// `sans` (the default, and what an empty name means), `mono`, or the name
    /// of a project font from `project.json`'s `fonts` map. A name the project
    /// does not have falls back to the sans face and says so once.
    font: [max_font_len + 1]u8 = @splat(0),
    font_len: u8 = 0,
    /// `regular` or `bold`. A project font with no bold face falls back to
    /// its regular one (dvui's font lookup).
    weight: Weight = .regular,
    /// Outline thickness in pixels at 1080p; 0 is none. What makes white text
    /// readable over a bright scene. Scaled like `size`, and never thinner than
    /// one pixel once it is on.
    outline: f32 = 0,
    /// The outline's colour, RGBA 0..1.
    outline_color: math.Vec = .{ 0, 0, 0, 1 },
    /// Shadow offset in pixels at 1080p, down and to the right; 0 is none.
    shadow: f32 = 0,
    /// The shadow's colour, RGBA 0..1 (translucent black by default).
    shadow_color: math.Vec = .{ 0, 0, 0, 0.6 },

    /// Runtime only — **not a descriptor**, so it never reaches the scene file,
    /// the schema or the state digest: the line after `{name}` substitution.
    display: [256]u8 = @splat(0),
    display_len: u8 = 0,
    /// Runtime only: whether `display` holds a substituted line.
    resolved: bool = false,

    /// Set the text (the whole letters of its first 255 bytes,
    /// NUL-terminated). A pending substitution is dropped: the new text is the
    /// truth until the next tick resolves it again.
    pub fn setText(self: *Label, text: []const u8) void {
        ui_common.setString(&self.text, &self.text_len, text);
        self.clearResolved();
    }

    /// **What is drawn**: the substituted line when the text is a binding, the
    /// text itself otherwise. Every host draws this, so a bound label needs no
    /// change anywhere in the HUD (docs/HUD.md).
    pub fn getText(self: *const Label) []const u8 {
        if (self.resolved) return self.display[0..self.display_len];
        return self.text[0..self.text_len];
    }

    /// **What was authored**: the line with its `{name}` bindings still in it,
    /// which is what the scene file holds and the drawer edits.
    pub fn getTemplate(self: *const Label) []const u8 {
        return self.text[0..self.text_len];
    }

    /// Record the substituted line (`labels.resolve`).
    pub fn setResolved(self: *Label, text: []const u8) void {
        ui_common.setString(&self.display, &self.display_len, text);
        self.resolved = true;
    }

    /// Whether `setResolved(text)` would change nothing: the label already
    /// shows exactly that substituted line.
    pub fn showsResolved(self: *const Label, text: []const u8) bool {
        if (!self.resolved) return false;
        return std.mem.eql(u8, self.display[0..self.display_len], letters.whole(text, max_text_len));
    }

    /// Forget it: `getText` answers the authored text again.
    pub fn clearResolved(self: *Label) void {
        self.resolved = false;
        self.display_len = 0;
    }

    /// Set the font name (truncated at `max_font_len`, NUL-terminated).
    pub fn setFont(self: *Label, name: []const u8) void {
        const copy_len = @min(name.len, max_font_len);
        @memcpy(self.font[0..copy_len], name[0..copy_len]);
        self.font[copy_len] = 0;
        self.font_len = @intCast(copy_len);
    }

    /// The font name as authored; empty means `sans`.
    pub fn getFont(self: *const Label) []const u8 {
        return self.font[0..self.font_len];
    }

    /// The name the HUD resolves: `sans` for an empty one.
    pub fn fontName(self: *const Label) []const u8 {
        const authored = self.getFont();
        return if (authored.len == 0) builtin_sans else authored;
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "text", .display_name = "Text", .field_type = .string, .len_field = "text_len", .tooltip = "The line to draw, up to 255 bytes. One label is one line: no wrapping. {name} shows a game variable and follows it." },
    .{ .name = "size", .display_name = "Size", .field_type = .float, .min = 1.0, .max = 512.0, .speed = 0.5, .tooltip = "Text height in pixels at 1080p; scaled by the target's height." },
    .{ .name = "color", .display_name = "Color", .field_type = .color, .tooltip = "Text colour, RGBA 0..1." },
    .{ .name = "anchor", .display_name = "Anchor", .field_type = .enum_field, .tooltip = "Which corner, edge or centre of the screen the text is pinned to." },
    .{ .name = "offset", .display_name = "Offset", .field_type = .vec2, .speed = 1.0, .tooltip = "Nudge from the anchor in pixels at 1080p: +x right, +y down." },
    .{ .name = "visible", .display_name = "Visible", .field_type = .bool, .tooltip = "Off hides the label without removing it." },
    .{ .name = "world", .display_name = "World space", .field_type = .bool, .tooltip = "On places the label over the entity in the world (a name tag) instead of pinning it to the screen; it is clamped to the frame and hidden behind the camera." },
    .{ .name = "world_offset", .display_name = "World offset", .field_type = .vec3, .speed = 0.1, .tooltip = "Where a world-space label sits relative to the entity, in metres." },
    .{ .name = "max_distance", .display_name = "Max distance", .field_type = .float, .min = 0, .max = 10000, .speed = 0.5, .tooltip = "Hide a world label beyond this distance in metres (0 = always shown)." },
    .{ .name = "hide_offscreen", .display_name = "Hide offscreen", .field_type = .bool, .tooltip = "Hide a world label when offscreen instead of clamping it to the screen edge." },
    .{ .name = "keep_inside", .display_name = "Keep inside", .field_type = .bool, .omit_default = true, .since = "1.1.0", .tooltip = "Keep the whole line inside the picture: near an edge the label slides in, its outline and shadow too, instead of being cut." },
    .{ .name = "font", .display_name = "Font", .field_type = .string, .len_field = "font_len", .tooltip = "sans (the UI face), mono (steady digits for counters and timers), or a project font's name from project.json." },
    .{ .name = "weight", .display_name = "Weight", .field_type = .enum_field, .tooltip = "regular or bold." },
    .{ .name = "outline", .display_name = "Outline", .field_type = .float, .min = 0, .max = 16, .speed = 0.25, .tooltip = "Outline thickness in pixels at 1080p: what makes text readable over a bright scene. 0 is none." },
    .{ .name = "outline_color", .display_name = "Outline colour", .field_type = .color, .tooltip = "The outline's colour, RGBA 0..1." },
    .{ .name = "shadow", .display_name = "Shadow", .field_type = .float, .min = 0, .max = 16, .speed = 0.25, .tooltip = "Shadow offset in pixels at 1080p, down and to the right; 0 is none." },
    .{ .name = "shadow_color", .display_name = "Shadow colour", .field_type = .color, .tooltip = "The shadow's colour, RGBA 0..1." },
};

pub const meta = component_meta.describe(Label, .{
    .name = "Label",
    .category = "UI",
    .description = "A line of HUD text drawn over the game view, optionally bold, outlined or shadowed; {name} shows a game variable. Pixels are at 1080p.",
    .also = "text words score caption title",
}, &fields);

/// **Bind every label to the game's variables.** Runs once a frame (playing or
/// not, so the editor preview shows real numbers): a text holding `{name}` is
/// substituted into `display`, anything else drops its substitution. Cheap by
/// construction — a label with no brace costs one scan of its bytes.
pub fn resolveBindings(world: *World, table: ?Strings) void {
    resolveWith(world, table, null);
}

/// `resolveBindings` with the buttons `{action:jump}` shows.
pub fn resolveWith(world: *World, table: ?Strings, prompts: ?Prompts) void {
    for (world.entitiesWith(Label)) |entity| {
        const template = blk: {
            const label = world.getComponent(entity, Label) orelse continue;
            break :blk label.getTemplate();
        };
        // `@key` first: the table's line may itself hold `{name}` bindings, so
        // a translated "Coins: {coins}" works in every language.
        var keyed: []const u8 = template;
        var found_key = false;
        if (keyOf(template)) |key| {
            if (table) |lookup| {
                if (lookup.call(lookup.ctx, key)) |line| {
                    keyed = line;
                    found_key = true;
                }
            }
        }
        // A mutable pointer is a write (`World.write_revision`), and a stopped
        // editor runs this every frame: take one only when the line changes.
        if (!variables.hasBinding(keyed)) {
            const current = world.getComponent(entity, Label) orelse continue;
            if (found_key) {
                if (current.showsResolved(keyed)) continue;
                world.getComponentMut(entity, Label).?.setResolved(keyed);
            } else if (current.resolved) {
                world.getComponentMut(entity, Label).?.clearResolved();
            }
            continue;
        }
        var buffer: [max_text_len + 1]u8 = undefined;
        var copy: [max_text_len + 1]u8 = undefined;
        const kept = letters.whole(keyed, max_text_len);
        @memcpy(copy[0..kept.len], kept);
        // A button's picture first: what is left is the game's variables.
        var pictured: [max_text_len + 1]u8 = undefined;
        const line = if (prompts) |hook| variables.substitute(copy[0..kept.len], hook.ctx, hook.call, &pictured) else copy[0..kept.len];
        const shown = variables.resolve(world, line, &buffer);
        const current = world.getComponent(entity, Label) orelse continue;
        if (current.showsResolved(shown)) continue;
        world.getComponentMut(entity, Label).?.setResolved(shown);
    }
}

/// The one lookup a `Label` needs of the project's strings table. Declared here
/// rather than imported so the components tier keeps its independence; the
/// session fills it in (`reactions.Context.strings`).
pub const Strings = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, key: []const u8) ?[]const u8,
};

/// What `{action:jump}` shows: the button a player presses for it
/// (docs/CONTROLS.md → "Button prompts"), written into `buffer`; null for any
/// other name. The session fills it in (`reactions.Context.prompts`).
pub const Prompts = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, name: []const u8, buffer: []u8) ?[]const u8,
};

/// The key a line names (`@play` -> `play`), or null. Spelled here as well as
/// in `ui/strings.zig` because this tier may not import that one; the two are
/// one line each and `label_tests.zig` pins them together.
pub fn keyOf(line: []const u8) ?[]const u8 {
    if (line.len < 2 or line[0] != '@') return null;
    return line[1..];
}
