//! **Room** — a box of the level whose things are told only to who is in it
//! (docs/NETWORKING.md → "Who is told").
//!
//! The same plain box as a `Trigger`'s: around the entity's
//! `Transform.position`, never turned. A `Replicated` thing that stands in it
//! is told to the clients whose player is in the room, within `margin` of it,
//! or in a room it opens to; what stands in no room is told everywhere.
//!
//! `opens_to` names the rooms that are seen from this one, by their entities'
//! names. Either of the two may say it, and `outside` is wherever no room is. A
//! door that opens is a `set_field` row that writes it. Where two boxes hold a
//! thing, the smaller one counts. Data only: `net/rooms.zig` reads it.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;

/// The longest `opens_to` list, in bytes.
pub const max_opens_len: usize = 127;
/// What `opens_to` calls the place where no room is.
pub const outside = "outside";

pub const Room = struct {
    /// Half-extents of the box, in metres.
    size: math.Vec = .{ 5, 3, 5, 0 },
    /// Where the box sits relative to the entity, in metres.
    offset: math.Vec = .{ 0, 0, 0, 0 },
    margin: f32 = 2,
    opens_to: [max_opens_len + 1]u8 = @splat(0),
    opens_to_len: u8 = 0,

    pub fn getOpensTo(self: *const Room) []const u8 {
        return self.opens_to[0..self.opens_to_len];
    }

    /// Cut at `max_opens_len`.
    pub fn setOpensTo(self: *Room, names: []const u8) void {
        const kept = names[0..@min(names.len, max_opens_len)];
        self.opens_to = @splat(0);
        @memcpy(self.opens_to[0..kept.len], kept);
        self.opens_to_len = @intCast(kept.len);
    }

    /// The names in `opens_to`, one after the other.
    pub fn neighbours(self: *const Room) Names {
        return .{ .rest = std.mem.tokenizeScalar(u8, self.getOpensTo(), ',') };
    }

    pub const Names = struct {
        rest: std.mem.TokenIterator(u8, .scalar),

        pub fn next(self: *Names) ?[]const u8 {
            while (self.rest.next()) |piece| {
                const name = std.mem.trim(u8, piece, " ");
                if (name.len > 0) return name;
            }
            return null;
        }
    };
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "size", .display_name = "Size", .field_type = .vec3, .speed = 0.1, .tooltip = "Half-extents of the box in metres. Never turned: the entity's rotation and scale do not count." },
    .{ .name = "offset", .display_name = "Offset", .field_type = .vec3, .speed = 0.1, .tooltip = "Where the box sits relative to the entity, in metres." },
    .{ .name = "margin", .display_name = "Margin", .field_type = .float, .min = 0.0, .max = 1000.0, .speed = 0.1, .tooltip = "A player this close outside already has what is in the room, so nothing appears as they step in, metres." },
    .{ .name = "opens_to", .display_name = "Opens to", .field_type = .string, .len_field = "opens_to_len", .tooltip = "The rooms seen from this one, by entity name, comma-separated; outside is where no room is. Either of the two may say it." },
};

pub const meta = component_meta.describe(Room, .{
    .name = "Room",
    .category = "Network",
    .description = "A box of the level whose replicated things are told only to the players in it, near it, or in a room it opens to. Everything outside every room is told everywhere.",
    .also = "interest area zone hidden cheat wallhack",
}, &fields);

test "the names a room opens to are read one by one, blanks left out" {
    var room = Room{};
    room.setOpensTo(" Hall, ,Vault ,outside,");
    var names = room.neighbours();
    try std.testing.expectEqualStrings("Hall", names.next().?);
    try std.testing.expectEqualStrings("Vault", names.next().?);
    try std.testing.expectEqualStrings(outside, names.next().?);
    try std.testing.expectEqual(@as(?[]const u8, null), names.next());
}
