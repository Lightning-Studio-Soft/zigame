//! **Door** — something that is in the way until it is not.
//!
//! `link` is a name, not a reference: every `Switch` with the same `link` opens
//! every `Door` with it, so wiring three levers to one gate is typing the same
//! word three times rather than dragging three references. A door with an empty
//! link answers to nothing but a reaction row setting `open`.
//!
//! **How it opens.** `move` is how far it slides when open, in metres; it
//! travels there at `speed` and back when it closes, which is what a portcullis
//! or a sliding panel does. A `move` of all zeroes means the door **vanishes**
//! instead: its `MeshRenderer` is hidden and its `Collider` switched off, which
//! is what a force field does. Either way the thing that stops you walking
//! through moves out of the way for real, rather than a flag being flipped
//! somewhere.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const reactions = @import("reactions.zig");
const collider_mod = @import("collider.zig");
const mesh_renderer_mod = @import("mesh_renderer.zig");
const Transform = @import("../math/transform.zig").Transform;

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;

/// Longest link name a door answers to.
pub const max_link_len: usize = 31;

/// The event a door emits when it finishes opening or closing.
pub const opened_event = "opened";
pub const closed_event = "closed";

pub const Door = struct {
    /// The name `Switch`es address it by. Empty answers to reaction rows only.
    link: [max_link_len + 1]u8 = @splat(0),
    link_len: u8 = 0,
    /// Whether it is open. A `Switch` writes this; so can a reaction row.
    open: bool = false,
    /// How far it slides when open, in metres. All zero makes it vanish
    /// instead (hidden and not solid).
    move: math.Vec = .{ 0, 3, 0, 0 },
    /// Metres per second it travels.
    speed: f32 = 2,
    /// Off freezes it wherever it is.
    enabled: bool = true,
    /// What happens on `opened` and `closed`.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    /// Runtime only (never serialised): 0 shut, 1 fully open.
    progress: f32 = 0,
    /// Runtime only: where the scene put it.
    origin: math.Vec = .{ 0, 0, 0, 0 },
    /// Runtime only: whether `origin` has been captured.
    origin_set: bool = false,
    /// Runtime only: the last `open` it finished a move for, so the events fire
    /// once each.
    settled: bool = false,

    /// The name this door answers to ("" = reaction rows only).
    pub fn getLink(self: *const Door) []const u8 {
        return self.link[0..self.link_len];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "link", .display_name = "Link", .field_type = .string, .len_field = "link_len", .tooltip = "The name Switches address it by. Every Switch with the same link opens it." },
    .{ .name = "open", .display_name = "Open", .field_type = .bool, .tooltip = "Whether it is open. A Switch or a reaction row writes this." },
    .{ .name = "move", .display_name = "Move", .field_type = .vec3, .speed = 0.05, .tooltip = "How far it slides when open, in metres. All zero makes it vanish instead." },
    .{ .name = "speed", .display_name = "Speed", .field_type = .float, .min = 0.01, .max = 1000.0, .speed = 0.1, .tooltip = "Metres per second it travels." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off freezes it wherever it is." },
};

pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(Door, .{
    .name = "Door",
    .category = "Behaviour",
    .description = "Slides out of the way (or vanishes) when open. Switches address it by link name.",
    .also = "gate open lock",
}, &fields, &rows);

/// Below this the `move` counts as "no move at all" and the door vanishes.
const still_epsilon: f32 = 1e-4;

/// Open or shut every door with this link. Returns how many answered.
pub fn setByLink(world: *World, link: []const u8, open: bool) usize {
    if (link.len == 0) return 0;
    var count: usize = 0;
    for (world.entitiesWith(Door)) |entity| {
        const door = world.getComponentMut(entity, Door) orelse continue;
        if (!std.mem.eql(u8, door.getLink(), link)) continue;
        door.open = open;
        count += 1;
    }
    return count;
}

/// **How far open a door is, read off where it stands**: on a client, which is
/// sent a door's place (or whether it shows) and not its state. `heading` is
/// the way it last moved. A door whose shut place is not known is left alone.
pub fn readFrom(world: *const World, entity: Entity, door: *Door, heading: math.Vec) void {
    if (!door.origin_set) return;
    const travel: f32 = math.dot3(door.move, door.move)[0];
    if (travel < still_epsilon * still_epsilon) {
        const renderer = world.getComponent(entity, mesh_renderer_mod.MeshRenderer) orelse return;
        door.open = !renderer.visible;
        door.settled = true;
        return;
    }
    const transform = world.getComponent(entity, Transform) orelse return;
    door.progress = std.math.clamp(math.dot3(transform.position - door.origin, door.move)[0] / travel, 0, 1);
    const along: f32 = math.dot3(heading, door.move)[0];
    door.open = if (along > still_epsilon) true else if (along < -still_epsilon) false else door.progress >= 0.5;
    door.settled = door.progress == 0 or door.progress == 1;
}

/// Move every door towards where it should be.
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    if (dt <= 0) return;
    for (ctx.world.entitiesWith(Door)) |entity| {
        capture(ctx.world, entity);
        const settings = (ctx.world.getComponent(entity, Door) orelse continue).*;
        if (!settings.enabled) continue;
        const travel = math.length3(settings.move)[0];

        if (travel < still_epsilon) {
            // A door with nowhere to go vanishes instead.
            const shown = !settings.open;
            if (ctx.world.getComponentMut(entity, mesh_renderer_mod.MeshRenderer)) |renderer| {
                renderer.visible = shown;
            }
            if (ctx.world.getComponentMut(entity, collider_mod.Collider)) |collider| {
                collider.enabled = shown;
            }
            announce(ctx, entity, settings.open, settings.open);
            continue;
        }

        const wanted: f32 = if (settings.open) 1 else 0;
        const step = (settings.speed / travel) * dt;
        var progress = settings.progress;
        if (progress < wanted) progress = @min(wanted, progress + step);
        if (progress > wanted) progress = @max(wanted, progress - step);

        const moved = settings.origin + settings.move * math.splat(progress);
        if (ctx.world.getComponentMut(entity, Transform)) |transform| {
            transform.position = .{ moved[0], moved[1], moved[2], transform.position[3] };
        }
        const door = ctx.world.getComponentMut(entity, Door) orelse continue;
        door.progress = progress;
        announce(ctx, entity, progress == wanted, settings.open);
    }
}

/// Say "opened" or "closed" once per finished move.
fn announce(ctx: *reactions.Context, entity: Entity, arrived: bool, open: bool) void {
    const door = ctx.world.getComponentMut(entity, Door) orelse return;
    if (!arrived) {
        door.settled = false;
        return;
    }
    if (door.settled) return;
    door.settled = true;
    ctx.bus.emitNamed(.custom, if (open) opened_event else closed_event, entity, 0);
}

/// Remember where the scene put it, once: that is where it is shut.
pub fn capture(world: *World, entity: Entity) void {
    const door = world.getComponentMut(entity, Door) orelse return;
    if (door.origin_set) return;
    const transform = world.getComponent(entity, Transform) orelse return;
    door.origin = transform.position;
    door.origin_set = true;
    door.progress = if (door.open) 1 else 0;
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("door_tests.zig");
}
