//! **The network's debug layers** (docs/NETWORKING.md → "Who is told"): what the
//! host's own rules say of the world as it is now, drawn over the picture.
//!
//! `told`, for one player: every `Replicated` thing in a box, green when they
//! are told of it and dashed in the colour of what keeps it when they are not;
//! the level's `Room`s, solid where they see and dashed where not; how far the
//! project tells; and their eyes, with a line to each thing that is told only
//! while it can be seen.
//!
//! That player is the one the game's camera follows, else the one in the lowest
//! slot. On a client everything is green: it has only what it was told.
//!
//! `shots` (docs/NETWORKING.md → "Fair hits"): each player's last blows as the
//! host judged them, with the target where that player saw it and where it stood.
const std = @import("std");
const camera_mod = @import("../components/camera.zig");
const components = @import("../components/mod.zig");
const lag_comp = @import("../net/lag_comp.zig");
const math = @import("../math/vec.zig");
const net_settings = @import("../project/net_settings.zig");
const pen_mod = @import("pen.zig");
const physics_mod = @import("../physics/physics.zig");
const player_slot = @import("../components/player_slot.zig");
const relevance = @import("../net/relevance.zig");
const shot_log = @import("../net/shot_log.zig");
const sight = @import("../net/sight.zig");
const told_view = @import("../net/told_view.zig");
const World = @import("../ecs/world.zig").World;

const Color = pen_mod.Color;
const Pen = pen_mod.Pen;

/// What these layers need of a session beside its world (`Session.netView`).
pub const NetView = struct {
    settings: net_settings.Settings = .{},
    /// The blows this host judged (docs/NETWORKING.md → "Fair hits").
    shots: ?*const shot_log.Log = null,
    /// The game is stopped, so no wall stands anywhere: nobody can look what
    /// one hides.
    stopped: bool = false,
};

/// A thing they are told of, and a line of sight that is free.
pub const told_color: Color = .{ 0.29, 0.87, 0.50, 1 };
/// A room they see.
pub const room_color: Color = .{ 0.18, 0.83, 0.75, 1 };
/// How far the project tells, and what is past it; what nobody looked for.
pub const far_color: Color = .{ 0.62, 0.62, 0.66, 1 };
/// A thing that is for others.
pub const others_color: Color = .{ 0.75, 0.52, 0.99, 1 };
/// A room they do not see, and what stands in it.
pub const elsewhere_color: Color = .{ 0.38, 0.65, 0.98, 1 };
/// A thing something solid hides, and the line that ends there.
pub const hidden_color: Color = .{ 0.97, 0.36, 0.36, 1 };
/// Where their eyes are, and where they are looked for.
pub const eye_color: Color = .{ 0.98, 0.80, 0.08, 1 };

/// The colour of a thing they are told of, or of what keeps it from them.
pub fn colorOf(kept: ?relevance.Kept) Color {
    return switch (kept orelse return told_color) {
        .audience => others_color,
        .distance => far_color,
        .room => elsewhere_color,
        .sight => hidden_color,
        .unasked => far_color,
    };
}

/// Whose view is drawn.
pub fn viewedSlot(world: *const World) u8 {
    if (camera_mod.activeEntity(world)) |camera| {
        if (world.getComponent(camera, components.FollowCamera)) |follow| {
            if (world.isAlive(follow.target)) {
                const slot = player_slot.ownerOf(world, follow.target);
                if (slot != 0) return slot;
            }
        }
    }
    var lowest: u8 = 0;
    for (world.componentsWith(components.PlayerSlot)) |player| {
        if (player.slot != 0 and (lowest == 0 or player.slot < lowest)) lowest = player.slot;
    }
    return lowest;
}

/// The `told` layer; how many shapes it drew. What it works with lives in
/// `arena`, for this frame.
pub fn told(pen: *Pen, arena: std.mem.Allocator, world: *const World, physics: ?*physics_mod.PhysicsWorld, view: NetView, flat: bool) !u32 {
    const walls = if (view.stopped) null else physics;
    var rules = try told_view.Rules.of(arena, world, walls, view.settings);
    var viewer = rules.viewer(viewedSlot(world));
    const space = sight.Space{ .world = world, .physics = walls };
    var shapes: u32 = 0;
    // Twice as wide as the other layers': the colour says it all.
    const thin = pen.view;
    pen.view = thin.withStroke(thin.stroke_px * 2);
    defer pen.view = thin;
    for (rules.rooms.list, 0..) |*room, index| {
        const open = viewer.anchor == null or viewer.seen.isSet(index);
        try pen.box(room.box.centre, math.qidentity, room.box.half, if (open) room_color else elsewhere_color, if (open) .solid else .dashed);
        shapes += 1;
    }
    // What stands in one of these everybody is told of.
    for (rules.rooms.rest) |*room| {
        try pen.box(room.box.centre, math.qidentity, room.box.half, room_color, .solid);
        shapes += 1;
    }
    if (viewer.anchor) |at| {
        if (view.settings.relevance > 0) {
            try pen.circle(math.vec3(at[0], at[1], at[2]), math.vec3(1, 0, 0), if (flat) math.vec3(0, 1, 0) else math.vec3(0, 0, 1), view.settings.relevance, far_color, .dashed);
            shapes += 1;
        }
    }
    for (world.entitiesWith(components.Replicated)) |entity| {
        if (world.getComponent(entity, components.Transform) == null) continue;
        const kept = try rules.kept(&viewer, entity);
        const size = sight.Size.of(space, entity) orelse sight.Size.unknown(world, entity);
        // A little larger than its collider, whose own layer may be on too.
        try pen.box(size.middle, math.qidentity, math.vec3(size.side + 0.12, size.up + 0.12, size.side + 0.12), colorOf(kept), if (kept == null) .solid else .dashed);
        shapes += 1;
        const eyes = if (viewer.eyes) |*eyes| eyes else continue;
        if (!asksSight(world, view, entity) or (kept != null and kept.? != .sight)) continue;
        try pen.line(eyes.places[0], size.middle, colorOf(kept), if (kept == null) .solid else .dashed);
        shapes += 1;
    }
    if (viewer.eyes) |*eyes| {
        for (eyes.places[0..eyes.count]) |place| {
            try pen.cross(place, 9 * thin.stroke_px, eye_color);
            shapes += 1;
        }
    }
    return shapes;
}

/// A blow that counts, one that met only somebody behind cover, and one that met
/// somebody where its player did not see them.
pub const hit_color: Color = told_color;
pub const covered_color: Color = .{ 0.98, 0.57, 0.12, 1 };
pub const elsewhere_shot_color: Color = hidden_color;
/// Where the host had the target.
pub const stood_color: Color = .{ 0.93, 0.93, 0.96, 1 };
/// Ticks a blow stays in the picture.
const shot_shown_ticks: u64 = 180;

fn shotColor(verdict: shot_log.Verdict) Color {
    return switch (verdict) {
        .both, .looked_back => hit_color,
        .covered => covered_color,
        .elsewhere => elsewhere_shot_color,
        .missed => far_color,
    };
}

/// The `shots` layer; how many shapes it drew. The blows of the last three
/// seconds: the line of each, its target where its player saw it (solid, in the
/// colour of what came of it) and where the host had it (dashed white).
pub fn shots(pen: *Pen, view: NetView, flat: bool) !u32 {
    const log = view.shots orelse return 0;
    var shapes: u32 = 0;
    const thin = pen.view;
    pen.view = thin.withStroke(thin.stroke_px * 2);
    defer pen.view = thin;
    for (0..log.count()) |back| {
        const shot = log.recent(back).?;
        if (shot.tick + shot_shown_ticks < log.now) break;
        const color = shotColor(shot.verdict);
        const end = vecOf(shot.to);
        try pen.line(vecOf(shot.from), end, color, if (shot.verdict.counts()) .solid else .dashed);
        try pen.cross(end, 9 * thin.stroke_px, color);
        shapes += 2;
        if (shot.now) |*stood| {
            try outline(pen, stood, stood_color, .dashed, flat);
            shapes += 1;
        }
        const seen = if (shot.then) |*then| then else continue;
        try outline(pen, seen, color, .solid, flat);
        if (shot.now) |*stood| try pen.line(vecOf(seen.centre), vecOf(stood.centre), stood_color, .dashed);
        shapes += 2;
    }
    return shapes;
}

/// The shape of a recorded pose.
fn outline(pen: *Pen, pose: *const lag_comp.Pose, color: Color, style: pen_mod.Style, flat: bool) !void {
    const centre = vecOf(pose.centre);
    const turn: math.Quat = pose.rotation;
    const right = math.rotate(turn, math.vec3(1, 0, 0));
    const up = math.rotate(turn, math.vec3(0, 1, 0));
    const front = math.rotate(turn, math.vec3(0, 0, 1));
    switch (pose.shape) {
        .box => |half| {
            if (flat) return pen.rectangle(centre, right, up, half[0], half[1], color, style);
            try pen.box(centre, turn, math.vec3(half[0], half[1], half[2]), color, style);
        },
        .sphere => |radius| {
            try pen.circle(centre, right, up, radius, color, style);
            if (flat) return;
            try pen.circle(centre, right, front, radius, color, style);
            try pen.circle(centre, up, front, radius, color, style);
        },
        .capsule => |capsule| {
            const end = up * math.splat3(capsule.half);
            const sides = [_]math.Vec{ right, front };
            for (sides[0..if (flat) 1 else 2]) |side| {
                const edge = side * math.splat3(capsule.radius);
                for ([_]math.Vec{ edge, -edge }) |out| try pen.line(centre + out - end, centre + out + end, color, style);
                try pen.arc(centre + end, side, up, capsule.radius, 0, std.math.pi, 12, color, style);
                try pen.arc(centre - end, side, up, capsule.radius, std.math.pi, std.math.tau, 12, color, style);
            }
            if (flat) return;
            for ([_]math.Vec{ end, -end }) |way| try pen.circle(centre + way, right, front, capsule.radius, color, style);
        },
        // Only where it stood is known.
        .none => try pen.cross(centre, 18 * pen.view.stroke_px, color),
    }
}

fn vecOf(place: [3]f32) math.Vec {
    return math.vec3(place[0], place[1], place[2]);
}

/// Whether a thing is told only while it can be seen.
fn asksSight(world: *const World, view: NetView, entity: u32) bool {
    const root = relevance.rootOf(world, entity);
    const replicated = world.getComponent(root, components.Replicated) orelse return false;
    return root == entity and !replicated.always and (replicated.sight or view.settings.sight);
}

test {
    _ = @import("net_layers_tests.zig");
}
