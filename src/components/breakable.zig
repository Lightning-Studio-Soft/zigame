//! **Breakable** — a thing that shatters on impact (docs/PHYSICS.md →
//! "Destruction").
//!
//! Put it on an entity with a `RigidBody` and a `Collider` and name `pieces`:
//! a glTF whose nodes are the fragments (the art pipeline's Voronoi fracture,
//! or `zig build fixtures`' `wall.glb`). A contact whose impulse reaches
//! `threshold` swaps the intact body and mesh for one dynamic convex body per
//! piece, each drawing its node of the file, carrying the intact body's
//! velocity and a share of the hit; the pieces sleep where they land and, with
//! `despawn_after`, are gone that many seconds later. The `broke` event fires
//! once about the entity, so a reaction row can play the crash.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const reactions = @import("reactions.zig");
const event_bus = @import("event_bus.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;
pub const RowsDescriptor = component_meta.RowsDescriptor;

/// Longest `pieces` path.
pub const max_pieces_len: usize = 127;

pub const Breakable = struct {
    /// The glTF whose nodes are the pieces (`assets/wall.glb`).
    pieces: [128]u8 = @splat(0),
    pieces_len: u8 = 0,
    /// The impulse, in newton-seconds, that breaks it.
    threshold: f32 = 10,
    /// Each piece's mass, kilograms.
    piece_mass: f32 = 1,
    /// Seconds after which the pieces are removed; 0 keeps them.
    despawn_after: f32 = 8,
    /// The share of the hit's impulse handed on to the pieces (0 to 1).
    scatter: f32 = 0.5,
    /// What happens as it breaks.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    /// Runtime only (never serialised): it has broken.
    broken: bool = false,
    /// Runtime only: the impulse of the hit that broke it.
    impulse: f32 = 0,
    /// Runtime only: `broke` has been announced.
    reported: bool = false,

    pub fn setPieces(self: *Breakable, path: []const u8) void {
        const length = @min(path.len, max_pieces_len);
        @memcpy(self.pieces[0..length], path[0..length]);
        self.pieces[length] = 0;
        self.pieces_len = @intCast(length);
    }

    pub fn getPieces(self: *const Breakable) []const u8 {
        return self.pieces[0..self.pieces_len];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "pieces", .display_name = "Pieces", .field_type = .string, .len_field = "pieces_len", .tooltip = "The glTF whose nodes are the fragments (assets/wall.glb): each becomes a dynamic convex body drawing that node." },
    .{ .name = "threshold", .display_name = "Threshold", .field_type = .float, .min = 0.0, .max = 1.0e9, .speed = 0.5, .tooltip = "The impulse in newton-seconds that breaks it (a 4 kg ball at 5 m/s is 20)." },
    .{ .name = "piece_mass", .display_name = "Piece Mass", .field_type = .float, .min = 0.001, .max = 100000.0, .speed = 0.1, .tooltip = "Each piece's mass, in kilograms." },
    .{ .name = "despawn_after", .display_name = "Despawn After", .field_type = .float, .min = 0.0, .max = 3600.0, .speed = 0.5, .tooltip = "Seconds after which the pieces are removed; 0 keeps them." },
    .{ .name = "scatter", .display_name = "Scatter", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "The share of the hit's impulse handed on to the pieces: 0 drops them, 1 throws them." },
};

pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(Breakable, .{
    .name = "Breakable",
    .category = "Physics",
    .description = "Past a threshold impulse, its body and mesh become one dynamic piece per node of a pre-fractured glTF; broke fires.",
    .also = "destroy smash shatter fracture",
}, &fields, &rows);

/// The event a breakable emits the frame it shatters, about its own entity.
pub const broke_event = "broke";

/// **A shattering, as an event.** The physics kit marks `broken`; the change
/// becomes `broke` here, once, so a reaction row can play the crash with no
/// script (the same shape as `Joint`'s).
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    _ = dt;
    for (ctx.world.entitiesWith(Breakable)) |entity| {
        const breakable = ctx.world.getComponentMut(entity, Breakable) orelse continue;
        // Whole again, a break the host refused: the next one is news.
        if (!breakable.broken) breakable.reported = false;
        if (!breakable.broken or breakable.reported) continue;
        breakable.reported = true;
        var event = event_bus.Event{ .kind = .custom, .source = entity, .other = event_bus.null_entity, .number = breakable.impulse };
        event.setName(broke_event);
        ctx.bus.emit(event);
    }
}

test {
    std.testing.refAllDecls(@This());
}
