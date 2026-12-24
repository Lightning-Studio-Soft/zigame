//! **SpriteAnimator** — named clips over a `Sprite`'s sheet.
//!
//! A `Sprite` already knows how to draw cell *n* of a grid; this decides which
//! cell, and when. A clip is four numbers and a name — first frame, how many,
//! frames per second, whether it loops — and `state` is the clip playing right
//! now. Writing `state` is how everything drives it: a reaction row
//! (`do: set_field`, `target: SpriteAnimator.state`, `value: hurt`), a Lua
//! controller, or the drawer.
//!
//! A clip that does not loop stops on its last frame and emits `clip_end`, which
//! is what "die, then disappear" is made of: one row on `clip_end` that
//! destroys the entity. A looping clip emits `clip_end` each time round, so a
//! footstep sound can ride on it.
//!
//! The frame it computes is written into `Sprite.frame`, so nothing in the
//! renderer knows this component exists.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const reactions = @import("reactions.zig");
const event_bus = @import("event_bus.zig");
const sprite_mod = @import("sprite.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;

/// How many clips one animator holds. More than this is a state machine, and a
/// state machine is a script.
pub const max_clips: usize = 8;
/// Longest clip (and state) name.
pub const max_name_len: usize = 15;

/// One named run of frames.
pub const Clip = struct {
    /// What `state` is set to to play it.
    name: [max_name_len + 1]u8 = @splat(0),
    name_len: u8 = 0,
    /// The first cell of the sheet, counting row-major from the top left.
    first: u16 = 0,
    /// How many cells the clip is.
    count: u16 = 1,
    /// Cells per second.
    fps: f32 = 8,
    /// Start again at the end instead of stopping on the last cell.
    loop: bool = true,

    pub fn getName(self: *const Clip) []const u8 {
        return self.name[0..self.name_len];
    }
};

const clip_fields = [_]FieldDescriptor{
    .{ .name = "name", .display_name = "Name", .field_type = .string, .len_field = "name_len", .tooltip = "What State is set to to play this clip: idle, walk, hurt." },
    .{ .name = "first", .display_name = "First", .field_type = .int, .min = 0.0, .max = 65535.0, .tooltip = "The first cell of the sheet, counting row-major from the top left." },
    .{ .name = "count", .display_name = "Count", .field_type = .int, .min = 1.0, .max = 65535.0, .tooltip = "How many cells the clip is." },
    .{ .name = "fps", .display_name = "FPS", .field_type = .float, .min = 0.0, .max = 240.0, .speed = 0.5, .tooltip = "Cells per second." },
    .{ .name = "loop", .display_name = "Loop", .field_type = .bool, .tooltip = "Start again at the end instead of stopping on the last cell." },
};

pub const SpriteAnimator = struct {
    /// Which clip is playing. Empty plays the first one.
    state: [max_name_len + 1]u8 = @splat(0),
    state_len: u8 = 0,
    /// Off freezes the sprite on the cell it is showing.
    playing: bool = true,
    /// Multiplies every clip's `fps`: 0.5 is half speed.
    speed: f32 = 1,
    /// The clips.
    clips: [max_clips]Clip = @splat(.{}),
    clip_count: u8 = 0,
    /// What happens on `clip_end`.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    /// Runtime only (never serialised): seconds into the current clip.
    elapsed: f32 = 0,
    /// Runtime only: which cell of the clip is showing.
    cursor: u16 = 0,
    /// Runtime only: the state the cursor belongs to, so a change restarts it.
    playing_state: [max_name_len + 1]u8 = @splat(0),
    playing_state_len: u8 = 0,
    /// Runtime only: a non-looping clip has finished.
    finished: bool = false,

    /// The clip name asked for ("" = the first clip).
    pub fn getState(self: *const SpriteAnimator) []const u8 {
        return self.state[0..self.state_len];
    }

    /// The clips, as authored.
    pub fn list(self: *const SpriteAnimator) []const Clip {
        return self.clips[0..@min(self.clip_count, max_clips)];
    }

    /// The clip `state` names, or null when there is none.
    pub fn current(self: *const SpriteAnimator) ?*const Clip {
        const wanted = self.getState();
        const clips = self.list();
        if (clips.len == 0) return null;
        if (wanted.len == 0) return &self.clips[0];
        for (clips, 0..) |*clip, index| {
            if (std.mem.eql(u8, clip.getName(), wanted)) return &self.clips[index];
        }
        return null;
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "state", .display_name = "State", .field_type = .string, .len_field = "state_len", .tooltip = "Which clip is playing. Empty plays the first one." },
    .{ .name = "playing", .display_name = "Playing", .field_type = .bool, .tooltip = "Off freezes the sprite on the cell it is showing." },
    .{ .name = "speed", .display_name = "Speed", .field_type = .float, .min = 0.0, .max = 20.0, .speed = 0.05, .tooltip = "Multiplies every clip's FPS: 0.5 is half speed." },
};

pub const rows = [_]RowsDescriptor{
    .{
        .name = "clips",
        .display_name = "Clips",
        .row_name = "Clip",
        .count_field = "clip_count",
        .fields = &clip_fields,
        .tooltip = "Named runs of frames over the Sprite's sheet: up to 8.",
    },
    reactions.rows_descriptor,
};

pub const meta = component_meta.describeWithRows(SpriteAnimator, .{
    .name = "SpriteAnimator",
    .category = "Behaviour",
    .description = "Plays named clips of a Sprite's sheet and emits clip_end.",
}, &fields, &rows);

/// Advance every animator and write the cell into its `Sprite`.
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    for (ctx.world.entitiesWith(SpriteAnimator)) |entity| {
        const ended = step(ctx.world, entity, dt);
        if (ended) ctx.bus.emitAbout(.clip_end, entity, event_bus.null_entity, 0);
    }
}

/// One animator. Returns whether its clip reached the end this frame.
fn step(world: *World, entity: Entity, dt: f32) bool {
    const animator = world.getComponentMut(entity, SpriteAnimator) orelse return false;
    const clip = (animator.current() orelse return false).*;
    const count: u16 = @max(1, clip.count);

    // A change of state restarts the clip from its first cell, immediately.
    const wanted = animator.getState();
    const showing = animator.playing_state[0..animator.playing_state_len];
    if (!std.mem.eql(u8, wanted, showing)) {
        const copy_len = @min(wanted.len, max_name_len);
        @memcpy(animator.playing_state[0..copy_len], wanted[0..copy_len]);
        @memset(animator.playing_state[copy_len..], 0);
        animator.playing_state_len = @intCast(copy_len);
        animator.elapsed = 0;
        animator.cursor = 0;
        animator.finished = false;
        write(world, entity, clip.first);
        return false;
    }
    if (!animator.playing or animator.finished or dt <= 0) return false;

    const fps = clip.fps * animator.speed;
    if (fps <= 0) {
        write(world, entity, @as(u32, clip.first) + animator.cursor);
        return false;
    }
    animator.elapsed += dt;
    var ended = false;
    const per_cell = 1.0 / fps;
    while (animator.elapsed >= per_cell) {
        animator.elapsed -= per_cell;
        if (animator.cursor + 1 < count) {
            animator.cursor += 1;
            continue;
        }
        ended = true;
        if (clip.loop) {
            animator.cursor = 0;
        } else {
            animator.finished = true;
            animator.elapsed = 0;
            break;
        }
    }
    write(world, entity, @as(u32, clip.first) + animator.cursor);
    return ended;
}

/// Show the cell the clip `name` is on `seconds` after it began, as if it had
/// played until then (`story/clip_track.zig`): the animator goes on from there.
pub fn showAt(world: *World, entity: Entity, name: []const u8, seconds: f64) void {
    const animator = world.getComponentMut(entity, SpriteAnimator) orelse return;
    const copy_len = @min(name.len, max_name_len);
    animator.state = @splat(0);
    @memcpy(animator.state[0..copy_len], name[0..copy_len]);
    animator.state_len = @intCast(copy_len);
    const clip = (animator.current() orelse return).*;
    const count: u32 = @max(1, clip.count);
    const fps: f64 = clip.fps * animator.speed;
    const cells = if (fps > 0) @min(@max(seconds, 0) * fps, 1.0e9) else 0;
    const cell: u32 = @intFromFloat(@floor(cells));
    animator.playing = true;
    animator.playing_state = animator.state;
    animator.playing_state_len = animator.state_len;
    animator.finished = !clip.loop and cell >= count;
    animator.cursor = @intCast(if (clip.loop) cell % count else @min(cell, count - 1));
    animator.elapsed = if (animator.finished or !(fps > 0)) 0 else @floatCast((cells - @floor(cells)) / fps);
    write(world, entity, @as(u32, clip.first) + animator.cursor);
}

fn write(world: *World, entity: Entity, frame: u32) void {
    const sprite = world.getComponentMut(entity, sprite_mod.Sprite) orelse return;
    sprite.frame = frame;
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("sprite_animator_tests.zig");
}
