//! **Timer** — "after this long, do that", with no script.
//!
//! One duration, once or repeating, and a `reactions` table that runs on the
//! `timer` event it emits. A script can listen for the same event with
//! `zigame.on("timer", …)`, and `zigame check` validates the rows, so the
//! simple case needs no Lua and the hard case needs no new concept.
//!
//! `elapsed` is **runtime state, not scene data**: it is not a descriptor, so
//! it never reaches the scene file, the schema or the state digest — a timer
//! starts from zero when the scene loads, exactly like a particle system's live
//! particles (docs/RENDERING.md → "Particles").
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const world_mod = @import("../ecs/world.zig");
const reactions = @import("reactions.zig");
const event_bus = @import("event_bus.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const World = world_mod.World;

/// Once, or over and over.
pub const Mode = enum(u8) {
    once = 0,
    repeat = 1,
};

pub const Timer = struct {
    /// Seconds between one `timer` event and the next.
    duration: f32 = 1,
    /// `once` stops after the first event; `repeat` keeps going.
    mode: Mode = .once,
    /// Off pauses it where it is; back on resumes.
    running: bool = true,
    /// What happens when it fires.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    /// Runtime only (never serialised): seconds into the current interval.
    elapsed: f32 = 0,
    /// Runtime only: how many times it has fired since the scene loaded.
    fires: u32 = 0,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "duration", .display_name = "Duration", .field_type = .float, .min = 0.01, .max = 3600, .speed = 0.1, .tooltip = "Seconds between one timer event and the next." },
    .{ .name = "mode", .display_name = "Mode", .field_type = .enum_field, .tooltip = "once fires a single time; repeat fires every duration." },
    .{ .name = "running", .display_name = "Running", .field_type = .bool, .tooltip = "Off pauses the timer where it is; on resumes it." },
};

pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(Timer, .{
    .name = "Timer",
    .category = "Behaviour",
    .description = "Fires a timer event after a while, once or over and over, and runs its reactions.",
    .also = "clock countdown delay wait",
}, &fields, &rows);

/// Advance every running timer. Firing emits a `timer` event about the entity;
/// the reactions run when the bus is drained, later in the same frame.
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    if (dt <= 0) return;
    for (ctx.world.entitiesWith(Timer)) |entity| {
        const timer = ctx.world.getComponentMut(entity, Timer) orelse continue;
        if (!timer.running or timer.duration <= 0) continue;
        timer.elapsed += dt;
        // A long frame may cover several intervals; a repeating timer fires
        // once per interval it covered, so a slow machine loses no beats.
        var guard: u32 = 0;
        while (timer.elapsed >= timer.duration and guard < max_fires_per_frame) : (guard += 1) {
            timer.elapsed -= timer.duration;
            timer.fires += 1;
            ctx.bus.emitAbout(.timer, entity, event_bus.null_entity, @floatFromInt(timer.fires));
            if (timer.mode == .once) {
                timer.running = false;
                timer.elapsed = 0;
                break;
            }
        }
        if (guard >= max_fires_per_frame) timer.elapsed = 0;
    }
}

/// A frame that covered more intervals than this drops the rest: a 1 ms timer
/// and a one-second hitch must not queue a thousand events.
pub const max_fires_per_frame: u32 = 16;

test {
    std.testing.refAllDecls(@This());
    _ = @import("timer_tests.zig");
}
