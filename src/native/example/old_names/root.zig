//! A game's own sides and rooms, from before zigame had a `Team` and a `Room`.
const zigame = @import("zigame");

const Room = struct {
    number: i32 = 1,

    pub const component = zigame.describe(@This(), .{ .name = "Room", .description = "Which room this is." }, &.{
        .{ .name = "number", .field_type = .int, .tooltip = "Counted from the door." },
    });
};

const Team = struct {
    side: i32 = 1,
    score: f32 = 0,

    pub const component = zigame.describe(@This(), .{ .name = "Team", .description = "Which side this is on." }, &.{
        .{ .name = "side", .field_type = .int, .tooltip = "1 or 2." },
        .{ .name = "score", .field_type = .float, .tooltip = "Points." },
    });
};

pub const components = .{ Room, Team };
pub const systems = .{zigame.system("march", march)};

/// Each side walks its own way, and is paid for it.
fn march(ctx: *zigame.Context) void {
    for (ctx.query(Team)) |entity| {
        const team = ctx.get(entity, Team) orelse continue;
        const transform = ctx.get(entity, zigame.Transform) orelse continue;
        transform.position[0] += (if (team.side == 2) @as(f32, -1) else 1) * ctx.dt();
        team.score += 0.5;
    }
}
