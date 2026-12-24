//! What navigation knows, in sentences (docs/NAVIGATION.md → "Seeing it"):
//! why somebody stands still, and why there is no way to a place and what
//! would make one.
const std = @import("std");
const link_mod = @import("link.zig");
const walker_mod = @import("walker.zig");
const settings_mod = @import("settings.zig");
const questions = @import("questions.zig");

const Writer = std.Io.Writer;
const Reason = questions.Questions.Reason;

/// What keeps somebody from getting on, or "" when nothing does.
pub fn holdup(why: walker_mod.Holdup) []const u8 {
    return switch (why) {
        .none => "",
        .ground => "the ground round it is still being built",
        .off_ground => "it is not on walkable ground, and there is none near it",
        .no_way => no_way,
        .doorway => "it lets others go first, through a doorway or over a link",
        .blocked => "somebody, or something that is not part of the ground, is in its way",
        .waiting => "it waits at a point of its patrol",
        .halted => "its speed is 0",
    };
}

/// Said of who has its speed, and stands because it speaks (docs/STORY.md).
pub const speaks = "it speaks in a conversation";
/// Said of who can't get there when it is not looked for why.
pub const no_way = "no way leads there";
/// Said of a way longer than one question can look at.
pub const too_far = "it is too far off for one question. Who walks there finds the way in stretches: play it to see";

/// Why there is no way, and what would make one, for somebody of this size who
/// can do this much.
pub fn reason(out: *Writer, why: *const Reason, size: *const settings_mod.AgentSize, able: *const link_mod.Abilities) Writer.Error!void {
    switch (why.*) {
        .no_start => try out.writeAll("there is no walkable ground near where it starts"),
        .no_goal => try out.writeAll("there is no walkable ground near where it is to go"),
        .link => |taken| {
            const link = &taken.link;
            const place = link.start(taken.backwards);
            const up = link.rise(taken.backwards);
            switch (link.kindOf(taken.backwards)) {
                .jump, .climb, .drop => |kind| {
                    try out.print("the way needs a {s} at {f}: ", .{ @tagName(kind), at(place) });
                    // Each number it asks for, and what this one has instead.
                    var joint: []const u8 = "";
                    if (link.gap > 0.02 or kind == .jump) {
                        try out.print("a jump_far of {d:.1} (it has {d:.1})", .{ enough(link.gap), able.jump_far });
                        joint = " and ";
                    }
                    if (up > 0.02) try out.print("{s}a jump_up of {d:.1} (it has {d:.1})", .{ joint, enough(up), able.jump_up });
                    if (kind == .drop) try out.print("{s}a drop of {d:.1} (it has {d:.1})", .{ joint, enough(-up), able.drop });
                },
                .ladder => try out.print("the way needs the ladder at {f}, and it takes none (ladders)", .{at(place)}),
                .door => try out.print("the way needs the door at {f}, and it opens none (doors)", .{at(place)}),
                .custom => try out.print("the way needs the link at {f}, and it takes none of that kind", .{at(place)}),
            }
        },
        .area => |name| try out.print("the way leads over \"{s}\", where it never sets foot (its costs)", .{name}),
        .gap => |*gap| {
            const up = gap.up();
            try out.print("the ground ends at {f} and goes on at {f}, {d:.1} m away", .{ at(gap.from), at(gap.to), gap.across() });
            if (@abs(up) > 0.05) try out.print(" and {d:.1} m {s}", .{ @abs(up), if (up > 0) "higher" else "lower" });
            if (gap.across() > questions.Questions.most_leap + size.radius * 2) {
                try out.writeAll(": too far for a jump. A bridge, a ramp or a NavLink gets it there");
                return;
            }
            try out.print(", and no jump leads over: something is in between, the opening is too small for a body {d:.1} m wide and {d:.1} m high, or the slope is steeper than {d:.0} degrees. A door, stairs, a ramp or a NavLink gets it there", .{ size.radius * 2, size.height, size.max_slope_deg });
        },
        .unknown => try out.writeAll("no way was found in the ground one question may look at"),
    }
}

/// The next tenth of a metre that is enough for a leap of so many: a body
/// takes one that is two centimetres more than its number.
fn enough(metres: f32) f32 {
    return @max(@ceil(metres * 10 - 0.15) / 10, 0.1);
}

/// A place as `(x, y, z)`.
pub fn at(place: [3]f32) Shown {
    return .{ .place = place };
}

pub const Shown = struct {
    place: [3]f32,

    pub fn format(self: Shown, out: *Writer) Writer.Error!void {
        // Nothing is shown as -0.0.
        const place = [3]f32{ self.place[0] + 0.0, self.place[1] + 0.0, self.place[2] + 0.0 };
        try out.print("({d:.1}, {d:.1}, {d:.1})", .{ tidy(place[0]), tidy(place[1]), tidy(place[2]) });
    }

    fn tidy(value: f32) f32 {
        return if (@abs(value) < 0.05) 0 else value;
    }
};

const testing = std.testing;

fn expectSaid(wanted: []const u8, why: Reason, able: link_mod.Abilities) !void {
    var buffer: [512]u8 = undefined;
    var out: Writer = .fixed(&buffer);
    try reason(&out, &why, &.{}, &able);
    try testing.expectEqualStrings(wanted, out.buffered());
}

test "navmesh words: a missing way is told with what would make one" {
    const leap: link_mod.Link = .{ .from = .{ 1, 3, -0.01 }, .to = .{ 4, 3, 0 }, .kind = .jump, .both = true, .gap = 2.4 };
    try expectSaid("the way needs a jump at (1.0, 3.0, 0.0): a jump_far of 2.4 (it has 1.0)", .{ .link = .{ .link = leap, .backwards = false } }, .{ .jump_far = 1 });
    const ledge: link_mod.Link = .{ .from = .{ 0, 2, 0 }, .to = .{ 1, 0.47, 0 }, .kind = .drop, .both = true };
    try expectSaid("the way needs a drop at (0.0, 2.0, 0.0): a drop of 1.6 (it has 0.0)", .{ .link = .{ .link = ledge, .backwards = false } }, .{});
    try expectSaid("the way needs a climb at (1.0, 0.5, 0.0): a jump_up of 1.6 (it has 0.0)", .{ .link = .{ .link = ledge, .backwards = true } }, .{ .drop = 9 });
    var roof = ledge;
    roof.gap = 1.01;
    try expectSaid("the way needs a drop at (0.0, 2.0, 0.0): a jump_far of 1.0 (it has 0.0) and a drop of 1.6 (it has 2.0)", .{ .link = .{ .link = roof, .backwards = false } }, .{ .drop = 2 });
    try expectSaid("the way leads over \"lava\", where it never sets foot (its costs)", .{ .area = "lava" }, .{});
    try expectSaid("the ground ends at (0.0, 0.0, 0.0) and goes on at (0.8, 0.9, 0.0), 0.8 m away and 0.9 m higher, and no jump leads over: something is in between, the opening is too small for a body 0.8 m wide and 1.8 m high, or the slope is steeper than 45 degrees. A door, stairs, a ramp or a NavLink gets it there", .{ .gap = .{ .from = .{ 0, 0, 0 }, .to = .{ 0.8, 0.9, 0 } } }, .{});
    try expectSaid("the ground ends at (0.0, 3.0, 0.0) and goes on at (9.0, 3.0, 0.0), 9.0 m away: too far for a jump. A bridge, a ramp or a NavLink gets it there", .{ .gap = .{ .from = .{ 0, 3, 0 }, .to = .{ 9, 3, 0 } } }, .{});
}
