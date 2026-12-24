//! **NavAgent**: finds its own way over the level and walks it
//! (docs/NAVIGATION.md → "Agents").
//!
//! Give it a `target` to follow, or `points`: one is "go there", several are a
//! patrol. It walks round walls, over stairs and hills and through doors,
//! steps round the other agents, and looks for another way when the level
//! changes. On an entity with a `CharacterBody` it moves that body; on any
//! other it moves the `Transform`. Beside a `Mover` that walks waypoints it
//! walks the Mover's points, with the Mover's speed, wait and loop.
//!
//! What it can do beside walking is numbers: `jump_far`, `jump_up` and `drop`
//! in metres, 0 when it can't. The links it may take follow from them.
//!
//! It emits `arrived` (`number` is which point), `loop` when a patrol starts
//! over or turns round, and the named events `stuck` (no way there, or no
//! progress for a while) and `link` (it takes a jump, a ladder, a door).
//!
//! Where it is on its way lives in the Session, not here: a scene file only
//! holds what it was told to do.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const World = @import("../ecs/world.zig").World;
const reactions = @import("reactions.zig");
const mover_mod = @import("mover.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const Entity = sparse_set.Entity;
pub const Loop = mover_mod.Loop;
pub const Point = mover_mod.Point;

/// Points in one patrol.
pub const max_points: usize = 8;
/// Longest `costs` text.
pub const max_costs_len: usize = 95;
/// Metres one without a body is carried over the ground, at most.
pub const max_over_ground: f32 = 100;

/// The named events.
pub const stuck_event = "stuck";
pub const link_event = "link";

/// What the agent turns to.
pub const Facing = enum(u8) {
    /// The way it walks.
    travel = 0,
    /// Its target while it has one, also while it backs off or steps aside.
    target = 1,
    /// Nothing: a script or an animation turns it.
    none = 2,
};

pub const NavAgent = struct {
    enabled: bool = true,
    /// The entity it walks to and follows. Before `points` when both are set.
    target: Entity = sparse_set.null_entity,
    /// Metres per second; 0 holds it where it is.
    speed: f32 = 3.5,
    /// Metres per second gained or lost in a second.
    acceleration: f32 = 14,
    /// Degrees it may turn in a second; 0 turns at once.
    turn_speed: f32 = 540,
    facing: Facing = .travel,
    /// How near is there, in metres.
    stop_distance: f32 = 0.3,
    /// What a patrol does after its last point.
    loop: Loop = .loop,
    /// Seconds it stands at each point of a patrol.
    wait: f32 = 0,
    /// The point it walks to. A patrol begins at this one, and a saved game
    /// goes on from there.
    next_point: u8 = 0,
    /// Its size in metres; 0 takes the body's (or 0.4 and 1.8 without one).
    radius: f32 = 0,
    height: f32 = 0,
    /// How high its origin is over its feet, without a body. Below 0 it is as
    /// high as it stands over the ground when it first walks, and is written
    /// here then: in a saved game it may be on a ladder, in the air.
    over_ground: f32 = -1,
    /// The widest gap it jumps over; 0 can't.
    jump_far: f32 = 0,
    /// The highest ledge it gets onto; 0 can't.
    jump_up: f32 = 0,
    /// The deepest drop it takes; 0 doesn't.
    drop: f32 = 0,
    ladders: bool = true,
    /// Whether it opens doors in its way.
    doors: bool = true,
    /// Whether it steps round other agents, and they round it.
    avoid: bool = true,
    /// Who gives way: the lower number does. The same number shares it.
    priority: i32 = 0,
    /// What it pays for a kind of ground, over what the `NavArea` says:
    /// `mud=5, water=0` (0 never sets foot on it).
    costs: [max_costs_len + 1]u8 = @splat(0),
    costs_len: u8 = 0,
    points: [max_points]Point = @splat(.{}),
    point_count: u8 = 0,
    /// What happens on `arrived`, `loop`, `stuck` and `link`.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    pub fn getCosts(self: *const NavAgent) []const u8 {
        return self.costs[0..@min(self.costs_len, max_costs_len)];
    }

    /// Set `costs` (truncated at 95 bytes).
    pub fn setCosts(self: *NavAgent, text: []const u8) void {
        const length = @min(text.len, max_costs_len);
        self.costs = @splat(0);
        @memcpy(self.costs[0..length], text[0..length]);
        self.costs_len = @intCast(length);
    }

    /// How high it is carried over its feet, or null when nobody knows yet.
    pub fn overGround(self: *const NavAgent) ?f32 {
        return if (self.over_ground >= 0) @min(self.over_ground, max_over_ground) else null;
    }

    /// The points in use.
    pub fn path(self: *const NavAgent) []const Point {
        return self.points[0..@min(self.point_count, max_points)];
    }

    /// Send it to one place.
    pub fn goTo(self: *NavAgent, place: [3]f32) void {
        self.target = sparse_set.null_entity;
        self.points[0] = .{ .position = math.vec3(place[0], place[1], place[2]) };
        self.point_count = 1;
        self.next_point = 0;
    }
};

const point_fields = [_]FieldDescriptor{
    .{ .name = "position", .display_name = "Position", .field_type = .vec3, .speed = 0.05, .tooltip = "Where to walk, in world metres. The nearest walkable ground to it counts." },
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off stops it where it is; other agents then walk through it." },
    .{ .name = "target", .display_name = "Target", .field_type = .entity, .tooltip = "The entity it walks to and follows. Empty uses the points." },
    .{ .name = "speed", .display_name = "Speed", .field_type = .float, .min = 0, .max = 200, .speed = 0.1, .tooltip = "Metres per second. 0 holds it where it is, as a stun does: it keeps its way, and the others go round it." },
    .{ .name = "acceleration", .display_name = "Acceleration", .field_type = .float, .min = 0.1, .max = 1000, .speed = 0.5, .tooltip = "Metres per second gained or lost in a second." },
    .{ .name = "turn_speed", .display_name = "Turn Speed", .field_type = .float, .min = 0, .max = 3600, .speed = 5, .tooltip = "Degrees it may turn in a second; 0 turns at once." },
    .{ .name = "facing", .display_name = "Facing", .field_type = .enum_field, .tooltip = "travel faces the way it walks, target faces its target, none leaves turning to a script or an animation." },
    .{ .name = "stop_distance", .display_name = "Stop Distance", .field_type = .float, .min = 0, .max = 1000, .speed = 0.05, .tooltip = "How near is there, in metres from its middle. Give a follower the room it keeps; at the least it stops where the two bodies meet." },
    .{ .name = "loop", .display_name = "Loop", .field_type = .enum_field, .tooltip = "After the last point of a patrol: loop goes to the first, ping_pong walks back, once stops." },
    .{ .name = "wait", .display_name = "Wait", .field_type = .float, .min = 0, .max = 600, .speed = 0.1, .tooltip = "Seconds it stands at each point of a patrol." },
    .{ .name = "next_point", .display_name = "Next Point", .field_type = .int, .min = 0, .max = max_points - 1, .tooltip = "Which of its points it walks to, from 0. A patrol begins there, and a saved game goes on from there." },
    .{ .name = "radius", .display_name = "Radius", .field_type = .float, .min = 0, .max = 10, .speed = 0.01, .section = "Body", .tooltip = "Its half width in metres; 0 takes the body's." },
    .{ .name = "height", .display_name = "Height", .field_type = .float, .min = 0, .max = 60, .speed = 0.01, .section = "Body", .tooltip = "How tall it is in metres; 0 takes the body's." },
    .{ .name = "over_ground", .display_name = "Over Ground", .field_type = .float, .min = -1, .max = max_over_ground, .speed = 0.01, .section = "Body", .tooltip = "Without a CharacterBody: how high its origin is over its feet, in metres. Below 0 it is taken from where the agent first stands, and kept here." },
    .{ .name = "jump_far", .display_name = "Jump Far", .field_type = .float, .min = 0, .max = 30, .speed = 0.05, .section = "Can do", .tooltip = "The widest gap it jumps over, in metres; 0 can't." },
    .{ .name = "jump_up", .display_name = "Jump Up", .field_type = .float, .min = 0, .max = 20, .speed = 0.05, .section = "Can do", .tooltip = "The highest ledge it gets onto, in metres; 0 can't." },
    .{ .name = "drop", .display_name = "Drop", .field_type = .float, .min = 0, .max = 100, .speed = 0.1, .section = "Can do", .tooltip = "The deepest drop it takes, in metres; 0 doesn't." },
    .{ .name = "ladders", .display_name = "Ladders", .field_type = .bool, .section = "Can do", .tooltip = "Whether it climbs ladders (a NavLink of kind ladder)." },
    .{ .name = "doors", .display_name = "Doors", .field_type = .bool, .section = "Can do", .tooltip = "Whether it opens doors in its way. Off walks through open ones only." },
    .{ .name = "avoid", .display_name = "Avoid", .field_type = .bool, .section = "Others", .tooltip = "Whether it steps round other agents, and they round it." },
    .{ .name = "priority", .display_name = "Priority", .field_type = .int, .min = -100, .max = 100, .section = "Others", .tooltip = "Who gives way: the lower number does. The same number shares it." },
    .{ .name = "costs", .display_name = "Costs", .field_type = .string, .len_field = "costs_len", .section = "Can do", .tooltip = "What it pays for a kind of ground, over what the NavArea says: mud=5, water=0. 0 never sets foot on it." },
};

pub const rows = [_]RowsDescriptor{
    .{
        .name = "points",
        .display_name = "Points",
        .row_name = "Point",
        .count_field = "point_count",
        .fields = &point_fields,
        .tooltip = "Where to walk: one point is go there, several are a patrol. Up to 8, in world metres.",
    },
    reactions.rows_descriptor,
};

pub const meta = component_meta.describeWithRows(NavAgent, .{
    .name = "NavAgent",
    .category = "Behaviour",
    .description = "Walks an NPC, an enemy or an animal by itself to where it is sent, round walls, up stairs, over gaps it can jump and through doors it opens. Follows a target, goes to a point or keeps to a patrol, and steps round other agents. Moves the CharacterBody beside it, or the Transform.",
    .also = "navigation pathfinding ai enemy npc guard monster pet companion follow chase patrol",
}, &fields, &rows);

/// True when the entity has an agent that is switched on: it walks, and a
/// `Mover` beside it leaves its waypoints to it.
pub fn isWalking(world: *const World, entity: Entity) bool {
    const agent = world.getComponent(entity, NavAgent) orelse return false;
    return agent.enabled;
}

/// One `kind=price` of a `costs` text.
pub const Cost = struct { kind: []const u8, price: f32 };

/// The entries of a `costs` text. One that can't be read is left out;
/// `zigame check` names it.
pub const Costs = struct {
    rest: std.mem.SplitIterator(u8, .scalar),

    pub fn of(text: []const u8) Costs {
        return .{ .rest = std.mem.splitScalar(u8, text, ',') };
    }

    pub fn next(self: *Costs) ?Cost {
        while (self.rest.next()) |entry| if (read(entry)) |cost| return cost;
        return null;
    }

    /// One entry read, or null for one that says nothing.
    pub fn read(entry: []const u8) ?Cost {
        const equals = std.mem.indexOfScalar(u8, entry, '=') orelse return null;
        const kind = std.mem.trim(u8, entry[0..equals], " \t");
        const price = std.fmt.parseFloat(f32, std.mem.trim(u8, entry[equals + 1 ..], " \t")) catch return null;
        if (kind.len == 0 or !std.math.isFinite(price) or price < 0) return null;
        return .{ .kind = kind, .price = price };
    }
};

const testing = std.testing;

test "navmesh agent: costs are read by kind, and nonsense is left out" {
    var agent: NavAgent = .{};
    agent.setCosts("mud=5, water = 0,, road=0.5,ice,=3,fire=nan,lava=-2");
    var costs = Costs.of(agent.getCosts());
    try testing.expectEqualDeep(@as(?Cost, .{ .kind = "mud", .price = 5 }), costs.next());
    try testing.expectEqualDeep(@as(?Cost, .{ .kind = "water", .price = 0 }), costs.next());
    try testing.expectEqualDeep(@as(?Cost, .{ .kind = "road", .price = 0.5 }), costs.next());
    try testing.expectEqual(@as(?Cost, null), costs.next());
}
