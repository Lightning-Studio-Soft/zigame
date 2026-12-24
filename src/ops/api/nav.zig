//! The ops contract's types for `nav_report` and `nav_route`: the walkable
//! ground of a level, who walks on it, and the way from one place to another
//! (docs/NAVIGATION.md → "Seeing it"). Everything is world space, in metres.
//!
//! Part of the ops contract: `api.zig` re-exports every public name here.
const std = @import("std");
const api = @import("../api.zig");

const Entity = api.Entity;

/// `nav_report`: what of the level can be walked on, and how its agents do.
pub const NavReportRequest = struct {
    /// Tell about this agent alone, with every place it was given.
    entity: ?Entity = null,
    /// The middle of the part to look at, and metres from it to the sides of a
    /// square. Without a middle it is all of the level, up to a limit.
    near: ?[3]f32 = null,
    reach: f32 = 40,
    map: NavMapRequest = .{},
};

/// The ground drawn from above.
pub const NavMapRequest = struct {
    /// Where the PNG goes. Inside the project and a `.png` unless
    /// `allow_outside_project`; null draws none.
    out: ?[]const u8 = null,
    /// The command line's own `--out`: any path the person names.
    allow_outside_project: bool = false,
    /// Only the storey whose floor is at this height.
    floor: ?f32 = null,
};

/// A map that was drawn. x runs to the right of it and z down, or in a side
/// view (a 2D project) y up.
pub const NavMap = struct {
    /// Project-relative when inside the project, else as asked.
    path: []const u8,
    width: u32,
    height: u32,
    /// A side view: its corners are x and y, and not x and z.
    from_the_side: bool = false,
    /// The places at two of its corners.
    upper_left: [2]f32,
    lower_right: [2]f32,
};

/// The answer to `nav_report`.
pub const NavReport = struct {
    arena: *std.heap.ArenaAllocator,
    playing: bool = false,
    /// One for each size of agent in the level, or the level's own size when it has none.
    meshes: []const NavMeshRow = &.{},
    /// Agents in the level, and how many are in each state of `nav_states`.
    agent_count: u32 = 0,
    states: [nav_states.len]u32 = @splat(0),
    /// Those with something in their way first.
    agents: []const NavAgentRow = &.{},
    /// Those who can't get there and for whom it was not looked for why: that
    /// takes long, so a report does it for the first of them. Ask about one
    /// (`NavReportRequest.entity`) to be told.
    unexplained: u32 = 0,
    /// Milliseconds a tick of navigation takes: the mean, and the longest but the first.
    mean_ms: f64 = 0,
    worst_ms: f64 = 0,
    ticks: u64 = 0,
    /// The level is bigger than what was looked at.
    cut: bool = false,
    map: ?NavMap = null,

    /// Free the answer (its arena).
    pub fn deinit(self: *const NavReport) void {
        api.freeArena(self.arena);
    }
};

/// What an agent can be doing. The last two are said of a level that does not
/// play: every place it was given can be reached, or one of them can't.
pub const nav_states = [_][]const u8{ "idle", "finding", "walking", "crossing", "arrived", "stuck", "ready", "cut off" };

/// The kinds of link, in the order of `NavMeshRow.links`.
pub const nav_link_kinds = [_][]const u8{ "jump", "drop", "climb", "ladder", "door", "custom" };

/// The ground for one size of agent.
pub const NavMeshRow = struct {
    radius: f32,
    height: f32,
    step_height: f32,
    max_slope_deg: f32,
    /// Agents of this size.
    agents: u32,
    tiles: u32,
    polygons: u32,
    square_metres: f32,
    bytes: u64,
    /// Links by kind, those found by rule and those placed.
    links: [nav_link_kinds.len]u32,
    /// Pieces of ground that hang together on foot: the biggest first, `max_nav_islands` at most.
    islands: []const NavIslandRow,
    island_count: u32,
};

pub const max_nav_islands = 8;

/// Ground that hangs together without a link.
pub const NavIslandRow = struct {
    square_metres: f32,
    /// A place on it, and its corners.
    place: [3]f32,
    low: [3]f32,
    high: [3]f32,
    /// Links that leave it.
    links: u32,
};

pub const NavAgentRow = struct {
    entity: Entity,
    name: []const u8,
    /// One of `nav_states`.
    state: []const u8,
    /// It can't get to where it was sent.
    trouble: bool = false,
    /// What is in its way, or what it stands and waits for, in a sentence; ""
    /// when nothing is.
    why: []const u8,
    /// One of `NavReport.unexplained`.
    unexplained: bool = false,
    /// Its feet.
    place: [3]f32,
    /// Where it goes, when it goes anywhere, and the metres of way left.
    goal: ?[3]f32 = null,
    left: f32 = 0,
    /// Which of the mesh rows it walks on, and which island of it, from 1; 0 is none.
    mesh: u32 = 0,
    island: u32 = 0,
    /// Every place it was given. Only for `NavReportRequest.entity`, and in a
    /// level that does not play for whoever can't reach one.
    places: []const NavPlaceRow = &.{},
};

/// One place an agent was given, and the way there from the one before it.
pub const NavPlaceRow = struct {
    place: [3]f32,
    reached: bool,
    metres: f32,
    why: []const u8,
};

/// `nav_route`: the way from one place to another.
pub const NavRouteRequest = struct {
    /// Who walks: how big, what it can do, what ground costs it. The way begins
    /// where it stands unless `from` says otherwise.
    entity: ?Entity = null,
    from: ?[3]f32 = null,
    to: ?[3]f32 = null,
    /// Somebody to go to, instead of `to`.
    target: ?Entity = null,
    /// What is left out is as `entity` has it, or as the level's `NavMesh` says.
    radius: f32 = 0,
    height: f32 = 0,
    jump_far: ?f32 = null,
    jump_up: ?f32 = null,
    drop: ?f32 = null,
    /// Metres from each end in which walkable ground is looked for.
    within: f32 = 2,
    map: NavMapRequest = .{},
};

/// The answer to `nav_route`.
pub const NavRoute = struct {
    arena: *std.heap.ArenaAllocator,
    /// It gets all the way there. Otherwise the way ends as near as it gets.
    reached: bool = false,
    metres: f32 = 0,
    /// Where it begins and ends on the ground; null when there is none to begin on.
    from: ?[3]f32 = null,
    to: ?[3]f32 = null,
    corners: []const NavCorner = &.{},
    /// Why it does not get there, in a sentence; "" when it does.
    why: []const u8 = "",
    map: ?NavMap = null,

    /// Free the answer (its arena).
    pub fn deinit(self: *const NavRoute) void {
        api.freeArena(self.arena);
    }
};

/// A corner of a way, and how it is reached from the one before.
pub const NavCorner = struct {
    place: [3]f32,
    /// `walk`, or one of `nav_link_kinds`.
    how: []const u8,
};

/// A host that has no level to look at.
pub fn navReportUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: NavReportRequest) api.Error!NavReport {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}

pub fn navRouteUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: NavRouteRequest) api.Error!NavRoute {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}
