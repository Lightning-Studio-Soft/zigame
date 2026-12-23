//! **SceneLoader** — the door to the next level.
//!
//! It is a box that opens a scene file, with a fade so the swap is a
//! transition rather than a cut. Two ways to set it off: something matching
//! `filter_tag` walks into the box (`on_enter`, a level exit), or a reaction row
//! writes `load_now` (`do: set_field`, `target: SceneLoader.load_now`,
//! `value: true` — a "you win" screen after the last coin).
//!
//! **The load happens after the frame, never inside it.** The component leaves
//! the path in `reactions.Context.scene_request`; `ops.Session` performs it once
//! the tick is over, because a world cannot be replaced while it is being
//! walked. That is the same deferral the `load_scene` reaction has always used —
//! this component gives it a volume, a delay and something for the screen to
//! fade with.
//!
//! **A transition is three steps**: the picture fades OUT to
//! `fade_color` over `fade` seconds (`progress` 0 → 1 on this component,
//! stepped by the frame's `dt`, never the wall clock, so a replay fades the
//! same way); the scene change is made after the frame that reaches 1; then
//! the picture fades back IN over `fade_in` seconds — on the SESSION, because
//! the loader itself may be gone by then (a `replace`, or a `swap` that
//! unloads the level the door was in). `ops.Session.sceneFade()` is the one
//! number both halves meet in, and the screen overlay draws it in front of
//! everything in all three hosts (`gpu/screen_overlay.zig`).
//!
//! `mode` says what happens to the scenes already loaded: `replace` (all of
//! them go, as a load always did), `additive` (the new scene joins them) or
//! `swap` (it joins, and the scene this loader is in goes — a door from one
//! level to the next under a persistent scene with the player and the UI).
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const reactions = @import("reactions.zig");
const volume = @import("volume.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;

/// Longest scene path a loader can name — the same ceiling the `load_scene`
/// reaction has.
pub const max_scene_len: usize = reactions.max_scene_path;
/// Longest tag it filters on.
pub const max_tag_len: usize = 31;

/// The event it emits when the fade starts, so a sound or a chat card can go
/// with it.
pub const loading_event = "scene_loading";

/// What the loader does with the scenes already loaded.
pub const Mode = enum(u8) {
    /// Everything goes; the new scene (and the `SubScenes` it lists) comes in.
    replace = 0,
    /// The new scene joins the loaded ones.
    additive = 1,
    /// The new scene joins, and the scene this loader is in goes.
    swap = 2,
};

pub const SceneLoader = struct {
    /// The scene file to open, project-relative (`scenes/win.json`).
    scene: [max_scene_len + 1]u8 = @splat(0),
    scene_len: u8 = 0,
    /// Seconds to fade out before the change. 0 cuts straight to it.
    fade: f32 = 0.5,
    /// Seconds to fade back in after it. 0 shows the new scene at once.
    fade_in: f32 = 0.5,
    /// The colour faded through, RGBA 0..1.
    fade_color: math.Vec = .{ 0, 0, 0, 1 },
    /// What happens to the scenes already loaded.
    mode: Mode = .replace,
    /// Open it when something matching walks into the box.
    on_enter: bool = true,
    /// Half-extents of that box, in metres.
    size: math.Vec = .{ 0.5, 0.5, 0.5, 0 },
    /// Where the box sits relative to the entity, in metres.
    offset: math.Vec = .{ 0, 0, 0, 0 },
    /// Only entities carrying this `Tag` set it off; empty lets anything.
    filter_tag: [max_tag_len + 1]u8 = component_meta.fixedString(max_tag_len + 1, "player"),
    filter_tag_len: u8 = 6,
    /// Set this true (from a reaction row) to open the scene with no volume at
    /// all. It clears itself once the fade has started.
    load_now: bool = false,
    /// Off makes it inert; a reaction row can `enable` it to arm the exit.
    enabled: bool = true,
    /// What happens when the fade starts.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    /// Runtime only (never serialised): 0 before the fade, 1 at the swap.
    progress: f32 = 0,
    /// Runtime only: the fade is under way.
    fading: bool = false,

    /// The scene this opens.
    pub fn getScene(self: *const SceneLoader) []const u8 {
        return self.scene[0..self.scene_len];
    }

    /// The tag this filters on ("" = anything).
    pub fn getFilterTag(self: *const SceneLoader) []const u8 {
        return self.filter_tag[0..self.filter_tag_len];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "scene", .display_name = "Scene", .field_type = .string, .len_field = "scene_len", .tooltip = "The scene file to open, project-relative: scenes/level2.json." },
    .{ .name = "fade", .display_name = "Fade out", .field_type = .float, .min = 0.0, .max = 60.0, .speed = 0.05, .tooltip = "Seconds to fade out before the change. 0 cuts straight to it." },
    .{ .name = "fade_in", .display_name = "Fade in", .field_type = .float, .min = 0.0, .max = 60.0, .speed = 0.05, .tooltip = "Seconds to fade back in after the change. 0 shows the new scene at once." },
    .{ .name = "fade_color", .display_name = "Fade colour", .field_type = .color, .tooltip = "The colour the picture fades through, RGBA 0..1." },
    .{ .name = "mode", .display_name = "Mode", .field_type = .enum_field, .tooltip = "replace swaps everything for the scene; additive loads it under the ones loaded; swap loads it and unloads the scene this loader is in (a level door)." },
    .{ .name = "on_enter", .display_name = "On Enter", .field_type = .bool, .tooltip = "Open it when something matching walks into the box." },
    .{ .name = "size", .display_name = "Size", .field_type = .vec3, .speed = 0.05, .tooltip = "Half-extents of that box in metres." },
    .{ .name = "offset", .display_name = "Offset", .field_type = .vec3, .speed = 0.05, .tooltip = "Where the box sits relative to the entity, in metres." },
    .{ .name = "filter_tag", .display_name = "Only tag", .field_type = .string, .len_field = "filter_tag_len", .tooltip = "Only entities carrying this Tag set it off; empty lets anything." },
    .{ .name = "load_now", .display_name = "Load Now", .field_type = .bool, .tooltip = "Set true from a reaction row to open the scene with no volume at all." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off makes it inert; a reaction row can enable it to arm the exit." },
};

pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(SceneLoader, .{
    .name = "SceneLoader",
    .category = "Behaviour",
    .description = "Opens another scene when something walks in or a reaction asks, with a fade.",
}, &fields, &rows);

/// Start fades, run them down, and leave the path for the Session to perform.
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    for (ctx.world.entitiesWith(SceneLoader)) |entity| {
        const settings = (ctx.world.getComponent(entity, SceneLoader) orelse continue).*;
        if (!settings.enabled or settings.scene_len == 0) continue;
        if (ctx.showsOnly(entity, meta.name)) continue;

        if (!settings.fading) {
            var asked = settings.load_now;
            if (!asked and settings.on_enter) {
                if (volume.boxOf(ctx.world, entity, settings.offset, settings.size)) |box| {
                    var found: [1]Entity = undefined;
                    asked = volume.gather(ctx.world, box, settings.getFilterTag(), entity, &found) > 0;
                }
            }
            if (!asked) continue;
            const loader = ctx.world.getComponentMut(entity, SceneLoader) orelse continue;
            loader.fading = true;
            loader.load_now = false;
            loader.progress = 0;
            ctx.bus.emitNamed(.custom, loading_event, entity, settings.fade);
            if (settings.fade > 0) continue;
        }

        const done = blk: {
            const loader = ctx.world.getComponentMut(entity, SceneLoader) orelse continue;
            if (settings.fade <= 0) {
                loader.progress = 1;
                break :blk true;
            }
            loader.progress = @min(1, loader.progress + dt / settings.fade);
            break :blk loader.progress >= 1;
        };
        if (!done) continue;
        var request = reactions.SceneRequest.init(settings.getScene(), switch (settings.mode) {
            .replace => .replace,
            .additive => .additive,
            .swap => .swap,
        }) orelse continue;
        request.source = entity;
        request.fade_in = settings.fade_in;
        request.fade_color = settings.fade_color;
        ctx.requestSceneWith(request);
        // The fade is the session's from here (it fades back in). A loader
        // that outlives the change — an `additive` door stays in its level,
        // a replace whose file is missing stays in the world — is spent: it
        // would otherwise fire again while the player still stands in the
        // box, and hold the picture dark for good. A reaction row's `enable`
        // arms it again.
        if (ctx.world.getComponentMut(entity, SceneLoader)) |loader| {
            loader.fading = false;
            loader.progress = 0;
            loader.enabled = false;
        }
    }
}

/// A loader's fade-out as it stands: how far along it is, 0…1, and the
/// colour it fades through.
pub const Fade = struct {
    alpha: f32 = 0,
    color: [4]f32 = .{ 0, 0, 0, 1 },
};

/// The furthest-along fade-out of any loader in `world` (0 when none is
/// fading), with that loader's colour. What `ops.Session.sceneFade` reads.
pub fn fadeOf(world: *const World) Fade {
    var most = Fade{};
    for (world.entitiesWith(SceneLoader)) |entity| {
        const loader = world.getComponent(entity, SceneLoader) orelse continue;
        if (!loader.fading) continue;
        if (loader.progress <= most.alpha) continue;
        most = .{ .alpha = loader.progress, .color = loader.fade_color };
    }
    return most;
}

/// How dark the screen should be right now: the furthest-along fade of any
/// loader, 0 when nothing is loading. The overlay reads this.
pub fn fadeProgress(world: *const World) f32 {
    return fadeOf(world).alpha;
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("scene_loader_tests.zig");
}
