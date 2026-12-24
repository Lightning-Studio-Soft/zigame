//! **ReverbZone** — a room the listener hears (docs/AUDIO.md → "Reverb
//! zones").
//!
//! Put it on an entity with a `Transform`: the zone is the axis-aligned box
//! `size` half-extents around the entity's position plus `offset`. While the
//! active `AudioListener` stands inside it, every world sound — every bus but
//! `music` and `ui` — is heard with the zone's reverb: `wet` is how much of the
//! room is heard, `room_size` how long it rings, `damping` how quickly its
//! highs die. The room fades in over `fade` metres inside the box's faces, so
//! walking through a doorway is a glide, not a click; where two zones overlap
//! the one the listener is deeper inside wins.
//!
//! Audio is one-way: a zone never changes the world, only what is heard.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

pub const ReverbZone = struct {
    /// Half-extents of the room, metres (a 10 × 6 × 10 m hall by default).
    size: math.Vec = .{ 5, 3, 5, 0 },
    /// The room's centre relative to the entity, metres.
    offset: math.Vec = .{ 0, 0, 0, 0 },
    /// Metres inside the faces over which the room fades in (0: a hard edge).
    fade: f32 = 1,
    /// How much of the reverb is heard, 0 … 1.
    wet: f32 = 0.35,
    /// How long the room rings, 0 (a cupboard) … 1 (a cathedral).
    room_size: f32 = 0.6,
    /// How quickly the ringing loses its highs, 0 (bright stone) … 1 (a
    /// furnished room).
    damping: f32 = 0.5,
    /// Off leaves the room dry without deleting the zone.
    enabled: bool = true,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "size", .display_name = "Size", .field_type = .vec3, .speed = 0.05, .tooltip = "Half-extents of the room in metres." },
    .{ .name = "offset", .display_name = "Offset", .field_type = .vec3, .speed = 0.05, .tooltip = "The room's centre relative to this entity, in metres." },
    .{ .name = "fade", .display_name = "Fade", .field_type = .float, .min = 0.0, .max = 100.0, .speed = 0.05, .tooltip = "Metres inside the room's faces over which it fades in. 0 is a hard edge." },
    .{ .name = "wet", .display_name = "Wet", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "How much of the reverb is heard, 0 to 1." },
    .{ .name = "room_size", .display_name = "Room Size", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "How long the room rings: 0 is a cupboard, 1 a cathedral." },
    .{ .name = "damping", .display_name = "Damping", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "How quickly the ringing loses its highs: 0 is bright stone, 1 a furnished room." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off leaves the room dry without deleting the zone." },
};

pub const meta = component_meta.describe(ReverbZone, .{
    .name = "ReverbZone",
    .category = "Audio",
    .description = "A room: while the listener stands in this box, world sounds (every bus but music and ui) ring with its reverb, fading in over Fade metres.",
    .also = "echo cave hall",
}, &fields);

/// **How far inside the zone a point is**, 0 … 1: 0 outside (or on a face),
/// rising to 1 once the point is `fade` metres in from every face. With no
/// fade, anything strictly inside is 1.
pub fn weightAt(zone: ReverbZone, centre: math.Vec, point: math.Vec) f32 {
    const half: [4]f32 = zone.size;
    const middle: [4]f32 = centre;
    const at: [4]f32 = point;
    var depth: f32 = std.math.floatMax(f32);
    for (0..3) |lane| {
        const inside = @abs(half[lane]) - @abs(at[lane] - middle[lane]);
        depth = @min(depth, inside);
    }
    if (!(depth > 0)) return 0;
    if (!(zone.fade > 0)) return 1;
    return @min(depth / zone.fade, 1);
}

test "a point deep inside weighs 1, one on the face or outside 0, and the fade is linear" {
    const zone = ReverbZone{ .size = .{ 5, 3, 5, 0 }, .fade = 2 };
    const centre = math.Vec{ 10, 0, 0, 0 };
    try std.testing.expectEqual(@as(f32, 1), weightAt(zone, centre, .{ 10, 0, 0, 0 }));
    try std.testing.expectEqual(@as(f32, 0), weightAt(zone, centre, .{ 15, 0, 0, 0 }));
    try std.testing.expectEqual(@as(f32, 0), weightAt(zone, centre, .{ 30, 0, 0, 0 }));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), weightAt(zone, centre, .{ 14, 0, 0, 0 }), 1e-6);
    // The nearest face decides: 1 m below the ceiling is half in.
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), weightAt(zone, centre, .{ 10, 2, 0, 0 }), 1e-6);
    try std.testing.expectEqual(@as(f32, 1), weightAt(.{ .fade = 0 }, .{ 0, 0, 0, 0 }, .{ 4.9, 0, 0, 0 }));
}
