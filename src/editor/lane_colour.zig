//! **A lane's colour**: the one mark that ties
//! a lane's view, its label, its chat group and its merge in History together.
//! One of eight, given in the order lanes are made and kept in the lane's
//! record (`lane.pickColour`), so two lanes differ while there are eight or
//! fewer, and a lane keeps its colour across a restart. The views read it
//! with each lane (`Row.colour`); the chat learns it from them (`Known`).
//! Eight hues the dark theme reads well, none of them the accent, the danger
//! red or the success green the chrome already speaks in.
const std = @import("std");
const dvui = @import("dvui");
const lane = @import("../lanes/lane.zig");

pub const palette = [_]dvui.Color{
    .{ .r = 0x7A, .g = 0xA2, .b = 0xF7 }, // blue
    .{ .r = 0xE0, .g = 0xAF, .b = 0x68 }, // amber
    .{ .r = 0xBB, .g = 0x9A, .b = 0xF7 }, // violet
    .{ .r = 0x2A, .g = 0xC3, .b = 0xDE }, // cyan
    .{ .r = 0xF7, .g = 0x76, .b = 0x8E }, // rose
    .{ .r = 0x9E, .g = 0xCE, .b = 0x6A }, // lime
    .{ .r = 0xFF, .g = 0x9E, .b = 0x64 }, // orange
    .{ .r = 0xC0, .g = 0xCA, .b = 0xF5 }, // silver
};

comptime {
    std.debug.assert(palette.len == lane.colour_count);
}

/// The colour in slot `slot` (a lane's `colourOf`).
pub fn at(slot: u8) dvui.Color {
    return palette[slot % palette.len];
}

/// The colour a lane's NAME gives, for one whose record keeps none (made
/// before colours were kept) or that this editor has not seen.
pub fn of(name: []const u8) dvui.Color {
    return at(lane.nameColour(name));
}

/// **The lanes' colours this chat has seen**, by name: what a lane's chat
/// group and its merge in History wear, the colour its view shows
/// (`chat_subagents.joinViews` learns them from the views each frame). A lane
/// gone keeps its colour here while the editor runs (its merge's row still
/// wears it); a name never seen wears its name's (`of`).
pub const Known = struct {
    names: [capacity][max_name]u8 = undefined,
    lengths: [capacity]u8 = @splat(0),
    slots: [capacity]u8 = @splat(0),
    len: usize = 0,
    /// Where the next new name goes once full: the oldest gives way.
    next: usize = 0,

    pub const capacity = 64;
    pub const max_name = 64;

    /// Lane `name` wears `slot`.
    pub fn learn(self: *Known, name: []const u8, slot: u8) void {
        if (name.len == 0 or name.len > max_name) return;
        if (self.find(name)) |index| {
            self.slots[index] = slot;
            return;
        }
        const index = if (self.len < capacity) blk: {
            self.len += 1;
            break :blk self.len - 1;
        } else blk: {
            defer self.next = (self.next + 1) % capacity;
            break :blk self.next;
        };
        @memcpy(self.names[index][0..name.len], name);
        self.lengths[index] = @intCast(name.len);
        self.slots[index] = slot;
    }

    /// The slot lane `name` was seen wearing, or null.
    pub fn slotOf(self: *const Known, name: []const u8) ?u8 {
        return if (self.find(name)) |index| self.slots[index] else null;
    }

    /// Lane `name`'s colour: as seen, else its name's.
    pub fn of(self: *const Known, name: []const u8) dvui.Color {
        return if (self.slotOf(name)) |slot| at(slot) else at(lane.nameColour(name));
    }

    fn find(self: *const Known, name: []const u8) ?usize {
        for (0..self.len) |index| {
            if (std.mem.eql(u8, self.names[index][0..self.lengths[index]], name)) return index;
        }
        return null;
    }
};

test "a lane's colour: its slot's; a name never seen wears its name's; a name seen keeps the colour it was seen in" {
    try std.testing.expectEqual(palette[1], at(1));
    try std.testing.expectEqual(palette[1], at(9));
    try std.testing.expectEqual(at(lane.nameColour("paint-the-sky")), of("paint-the-sky"));
    var known: Known = .{};
    try std.testing.expectEqual(of("paint-the-sky"), known.of("paint-the-sky"));
    known.learn("make-the-fox-pack", 0);
    known.learn("paint-the-sky", 1);
    try std.testing.expectEqual(palette[0], known.of("make-the-fox-pack"));
    try std.testing.expectEqual(palette[1], known.of("paint-the-sky"));
    known.learn("paint-the-sky", 4);
    try std.testing.expectEqual(palette[4], known.of("paint-the-sky"));
    // Full: the oldest gives way.
    var buffer: [16]u8 = undefined;
    for (0..Known.capacity) |index| known.learn(try std.fmt.bufPrint(&buffer, "lane-{d}", .{index}), 2);
    try std.testing.expectEqual(@as(?u8, null), known.slotOf("make-the-fox-pack"));
    try std.testing.expectEqual(@as(?u8, 2), known.slotOf("lane-63"));
}
