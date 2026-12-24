//! Ways between two places that are not walked: a jump, a drop, a ledge to
//! climb, a ladder, a door (docs/NAVIGATION.md → "Links"). A link says what has
//! to be done and how much of it; whether an agent can is the agent's business.
const std = @import("std");

pub const Kind = enum(u8) {
    /// Over a gap, to ground about as high.
    jump = 0,
    /// Off an edge, down.
    drop = 1,
    /// Up a ledge higher than a step.
    climb = 2,
    ladder = 3,
    /// Through a door that may be shut.
    door = 4,
    /// Something of the game's own: a lift, a rope, a portal.
    custom = 5,

    /// Whether it is taken without a stop, and left behind at once.
    pub fn isRun(self: Kind) bool {
        return switch (self) {
            .jump, .drop, .climb => true,
            .ladder, .door, .custom => false,
        };
    }
};

pub const Link = struct {
    from: [3]f32,
    to: [3]f32,
    kind: Kind,
    /// True when it can be taken from `to` back to `from` as well.
    both: bool = false,
    /// Metres to get over between the two edges, seen from above.
    gap: f32 = 0,
    /// Metres walked that taking it is worth, beside its own length.
    cost: f32 = 0,
    /// The entity it was placed by; 0 for one found by rule.
    owner: u64 = 0,
    /// The polygon `from` is on, in the tile the link was found in.
    polygon: u16 = std.math.maxInt(u16),

    /// Metres it goes up from start to end, as it is taken.
    pub fn rise(self: *const Link, backwards: bool) f32 {
        const up = self.to[1] - self.from[1];
        return if (backwards) -up else up;
    }

    /// What it is when taken this way round: a drop taken backwards is a climb.
    pub fn kindOf(self: *const Link, backwards: bool) Kind {
        if (!backwards) return self.kind;
        return switch (self.kind) {
            .drop => .climb,
            .climb => .drop,
            else => self.kind,
        };
    }

    pub fn start(self: *const Link, backwards: bool) [3]f32 {
        return if (backwards) self.to else self.from;
    }

    pub fn end(self: *const Link, backwards: bool) [3]f32 {
        return if (backwards) self.from else self.to;
    }
};

/// What a body can do beside walking. Zero is "it can't".
pub const Abilities = struct {
    /// The widest gap it jumps, in metres.
    jump_far: f32 = 0,
    /// The highest ledge it gets onto, by a jump or by climbing.
    jump_up: f32 = 0,
    /// The deepest drop it takes.
    drop: f32 = 0,
    /// Whether it uses ladders, doors and links of the game's own: a bit for
    /// each kind.
    uses: u8 = 0xff,

    pub const none: Abilities = .{ .uses = 0 };

    pub fn usesKind(self: *const Abilities, kind: Kind) bool {
        return self.uses & (@as(u8, 1) << @intCast(@backingInt(kind))) != 0;
    }

    /// True when the body can take a link this way round.
    pub fn takes(self: *const Abilities, link: *const Link, backwards: bool) bool {
        if (backwards and !link.both) return false;
        const kind = link.kindOf(backwards);
        // Rounding must not turn away a body built for exactly this ledge.
        const slack = 0.02;
        // Whoever placed a leap says how far it is; the body only has to leap at all.
        if (link.owner != 0) return switch (kind) {
            .jump => self.jump_far > 0 or self.jump_up > 0,
            .climb => self.jump_up > 0,
            .drop => self.drop > 0,
            .ladder, .door, .custom => self.usesKind(kind),
        };
        return switch (kind) {
            .jump, .drop, .climb => {
                const up = link.rise(backwards);
                if (up > self.jump_up + slack and up > 0) return false;
                if (-up > self.drop + slack and kind == .drop) return false;
                return link.gap <= self.jump_far + slack or link.gap <= 0;
            },
            .ladder, .door, .custom => self.usesKind(kind),
        };
    }

    /// True when any link found by rule could be of use.
    pub fn leavesGround(self: *const Abilities) bool {
        return self.jump_far > 0 or self.jump_up > 0 or self.drop > 0;
    }
};

const testing = std.testing;

test "navmesh link: a drop taken backwards is a climb, for whoever gets that high" {
    const ledge: Link = .{ .from = .{ 0, 2, 0 }, .to = .{ 1, 0.5, 0 }, .kind = .drop, .both = true };
    const jumper: Abilities = .{ .jump_up = 1.5, .drop = 1.5 };
    const faller: Abilities = .{ .drop = 3 };
    try testing.expect(jumper.takes(&ledge, false) and jumper.takes(&ledge, true));
    try testing.expect(faller.takes(&ledge, false) and !faller.takes(&ledge, true));
    try testing.expect(!Abilities.none.takes(&ledge, false));
    try testing.expectEqual(Kind.climb, ledge.kindOf(true));
    var one_way = ledge;
    one_way.both = false;
    try testing.expect(!jumper.takes(&one_way, true));
}
