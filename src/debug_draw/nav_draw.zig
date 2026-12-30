//! **The `nav_mesh` debug layer** (docs/NAVIGATION.md → "Seeing it"): the ground
//! agents walk on, where it ends, the links that leave it, who walks and the
//! way each of them takes.
//!
//! It draws the mesh that is there and builds nothing: `ops/nav_ops.zig`
//! `show` has it built, and says which one through the hidden `Shown`.
//!
//! To follow a hill takes thousands of looks at the ground. So it is kept as it
//! was drawn, and drawn anew when it is another one or is seen from elsewhere.
const std = @import("std");
const math = @import("../math/vec.zig");
const mesh_mod = @import("../nav/mesh.zig");
const tile_mod = @import("../nav/tile.zig");
const link_mod = @import("../nav/link.zig");
const search = @import("../nav/search.zig");
const map = @import("../nav/map.zig");
const areas = @import("../nav/areas.zig");
const walker_mod = @import("../nav/walker.zig");
const shapes_mod = @import("../nav/shapes.zig");
const components = @import("../components/mod.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const Shown = @import("../nav/shown.zig").Shown;
const Lay = @import("../nav/lay.zig").Lay;
const Settings = @import("../nav/settings.zig").Settings;
const World = @import("../ecs/world.zig").World;
const overlay_batch = @import("../gpu/overlay_batch.zig");
const pen_mod = @import("pen.zig");

const Mesh = mesh_mod.Mesh;
const Ref = mesh_mod.Ref;
const Vec = math.Vec;
const Pen = pen_mod.Pen;
const Color = pen_mod.Color;

pub const ground_color: Color = .{ 0.10, 0.72, 0.86, 1 };
/// Where the ground ends.
pub const edge_color: Color = .{ 0.62, 0.95, 1.0, 1 };
pub const way_color: Color = .{ 1.0, 0.93, 0.47, 1 };
pub const walking_color: Color = .{ 0.36, 0.86, 0.52, 1 };
pub const waiting_color: Color = .{ 1.0, 0.70, 0.20, 1 };
pub const stuck_color: Color = .{ 0.97, 0.33, 0.33, 1 };
/// How much of the picture under it the ground hides.
const ground_alpha: f32 = 0.26;
const inner_alpha: f32 = 0.35;
/// Metres it is drawn above the ground, so that uneven ground does not cut it.
const lift: f32 = 0.08;
/// Metres to the eye past which only where the ground ends is drawn, not how
/// it is divided.
const near_enough: f32 = 45;
/// Metres the ground may leave a drawn piece by before the piece is cut.
const smooth: f32 = 0.06;
/// Metres to the eye past which both grow with the distance: there a pixel is more.
const grows_from: f32 = 60;
/// How often a piece of uneven ground is cut at most.
const most_cuts = 5;
/// Vertices kept for the layers drawn after this one.
const kept_back = pen_mod.max_vertices / 4;
const most_tiles = 2048;
/// Corners of one way that are drawn.
const most_corners = 64;

const Near = struct {
    away: f32,
    slot: u32,

    fn before(_: void, left: Near, right: Near) bool {
        return if (left.away != right.away) left.away < right.away else left.slot < right.slot;
    }
};

/// All that decides how the ground comes out. `Mesh.digest` stands for what its
/// tiles are made of, `Mesh.revision` for the order they are drawn in.
const Look = struct {
    view: pen_mod.View,
    lay: Lay,
    settings: Settings,
    digest: u64,
    revision: u64,
};

/// The ground as it was last drawn, for the next picture of the same.
pub const Kept = struct {
    allocator: std.mem.Allocator,
    look: ?Look = null,
    lines: std.ArrayList(overlay_batch.Vertex) = .empty,
    triangles: std.ArrayList(overlay_batch.Vertex) = .empty,
    shapes: u32 = 0,
    /// Vertices the pen could still draw before it, and whether those were too few.
    budget: usize = 0,
    truncated: bool = false,
    /// How often the ground was drawn anew.
    drawn: u32 = 0,

    pub fn init(allocator: std.mem.Allocator) Kept {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Kept) void {
        self.lines.deinit(self.allocator);
        self.triangles.deinit(self.allocator);
    }

    fn count(self: *const Kept) usize {
        return self.lines.items.len + self.triangles.items.len;
    }

    /// Whether a pen with `budget` left would draw just this.
    fn is(self: *const Kept, look: *const Look, budget: usize) bool {
        const own = &(self.look orelse return false);
        if (!std.meta.eql(own.*, look.*)) return false;
        return budget == self.budget or (!self.truncated and budget > self.count() + kept_back);
    }
};

/// Draw it, the ground nearest to the eye first. Answers the shapes drawn.
pub fn draw(pen: *Pen, world: *const World, kept: *Kept) !u32 {
    const carriers = world.entitiesWith(Shown);
    if (carriers.len == 0) return 0;
    const shown = world.getComponent(carriers[0], Shown).?.*;
    if (shown.ground >= shown.navigation.grounds.list.items.len) return 0;
    var drawing: Drawing = .{
        .pen = pen,
        .mesh = &shown.navigation.grounds.at(shown.ground).mesh,
        .lay = shown.lay,
    };
    try drawing.groundOnce(kept);
    try drawing.links();
    try drawing.placed(world);
    if (shown.plays) try drawing.agents(&shown);
    return drawing.shapes;
}

/// The colour of a kind of ground: its own for each area.
pub fn areaColor(area: u8) Color {
    if (area == areas.plain) return ground_color;
    const hues = [_]Color{
        .{ 0.80, 0.52, 0.25, 1 }, .{ 0.62, 0.45, 0.96, 1 }, .{ 0.93, 0.78, 0.20, 1 }, .{ 0.93, 0.36, 0.62, 1 },
        .{ 0.40, 0.78, 0.32, 1 }, .{ 0.95, 0.45, 0.25, 1 }, .{ 0.35, 0.50, 0.98, 1 }, .{ 0.75, 0.75, 0.80, 1 },
    };
    return hues[area % hues.len];
}

fn faded(color: Color, alpha: f32) Color {
    return .{ color[0], color[1], color[2], alpha };
}

const Drawing = struct {
    pen: *Pen,
    mesh: *const Mesh,
    lay: Lay,
    shapes: u32 = 0,

    fn at(self: *const Drawing, place: [3]f32) Vec {
        const drawn = self.lay.drawn(place);
        return math.vec3(drawn[0], drawn[1] + lift * self.growth(place), drawn[2]);
    }

    fn growth(self: *const Drawing, place: [3]f32) f32 {
        return @max(1, self.away(place) / grows_from);
    }

    fn away(self: *const Drawing, place: [3]f32) f32 {
        const eye = self.pen.view.eye;
        return search.distance(self.lay.on(.{ eye[0], eye[1], eye[2] }), place);
    }

    // ─── The ground ──────────────────────────────────────────────────────────

    /// The ground, from `kept` when it would come out the same.
    fn groundOnce(self: *Drawing, kept: *Kept) !void {
        const pen = self.pen;
        const batch = pen.batch;
        const look: Look = .{ .view = pen.view, .lay = self.lay, .settings = self.mesh.settings, .digest = self.mesh.digest, .revision = self.mesh.revision };
        if (kept.is(&look, pen.budget)) {
            try batch.lines.appendSlice(batch.allocator, kept.lines.items);
            try batch.triangles.appendSlice(batch.allocator, kept.triangles.items);
            pen.budget -= kept.count();
            pen.truncated = pen.truncated or kept.truncated;
            self.shapes += kept.shapes;
            return;
        }
        kept.look = null;
        kept.budget = pen.budget;
        const lines = batch.lines.items.len;
        const triangles = batch.triangles.items.len;
        const shapes = self.shapes;
        const truncated = pen.truncated;
        pen.truncated = false;
        defer pen.truncated = pen.truncated or truncated;
        try self.ground();
        kept.drawn += 1;
        kept.truncated = pen.truncated;
        kept.shapes = self.shapes - shapes;
        kept.lines.clearRetainingCapacity();
        kept.triangles.clearRetainingCapacity();
        try kept.lines.appendSlice(kept.allocator, batch.lines.items[lines..]);
        try kept.triangles.appendSlice(kept.allocator, batch.triangles.items[triangles..]);
        kept.look = look;
    }

    fn ground(self: *Drawing) !void {
        const side = self.mesh.settings.tileSize();
        var buffer: [most_tiles]Near = undefined;
        var count: usize = 0;
        for (self.mesh.slots.items, 0..) |*slot, number| {
            if (!slot.used or slot.tile.polygons.len == 0) continue;
            if (count == buffer.len) break;
            const middle = [3]f32{
                (@as(f32, @floatFromInt(slot.tile.x)) + 0.5) * side,
                slot.tile.polygons[0].heights[0],
                (@as(f32, @floatFromInt(slot.tile.z)) + 0.5) * side,
            };
            buffer[count] = .{ .away = self.away(middle), .slot = @intCast(number) };
            count += 1;
        }
        const list = buffer[0..count];
        std.mem.sort(Near, list, {}, Near.before);
        // Fills first: lines over them stay whole.
        for ([2]bool{ true, false }) |fills| for (list) |*one| {
            const slot = &self.mesh.slots.items[one.slot];
            const near = one.away <= near_enough + side;
            for (slot.tile.polygons, 0..) |*polygon, item| {
                if (self.pen.budget <= kept_back) {
                    self.pen.truncated = true;
                    return;
                }
                const ref: Ref = .{ .item = @intCast(item), .slot = @intCast(one.slot), .salt = slot.salt };
                if (fills) {
                    try self.fill(ref, polygon.area);
                    self.shapes += 1;
                } else try self.outline(ref, near);
            }
        };
    }

    fn fill(self: *Drawing, ref: Ref, area: u8) !void {
        var buffer: [tile_mod.max_corners][3]f32 = undefined;
        const corners = self.mesh.cornersOf(ref, &buffer);
        if (corners.len < 3) return;
        const color = faded(areaColor(area), ground_alpha);
        const cuts: u32 = if (self.mesh.isLevel(ref)) 0 else most_cuts;
        for (corners[1 .. corners.len - 1], corners[2..]) |one, other| try self.piece(ref, .{ corners[0], one, other }, color, cuts);
    }

    /// A triangle of the ground, cut where the ground leaves it. Whether a side
    /// is cut is a matter of that side alone: pieces that share one always meet.
    fn piece(self: *Drawing, ref: Ref, corners: [3][3]f32, color: Color, cuts: u32) error{OutOfMemory}!void {
        var halves: [3]?[3]f32 = @splat(null);
        if (cuts > 0) for (&halves, corners, [3][3]f32{ corners[1], corners[2], corners[0] }) |*half, from, to| {
            half.* = self.bend(ref, from, to);
        };
        var cut: u32 = 0;
        for (halves) |half| cut += @intFromBool(half != null);
        // Turned so that the sides that are cut come first.
        const turn: usize = switch (cut) {
            1 => if (halves[0] != null) 0 else if (halves[1] != null) 1 else 2,
            2 => if (halves[2] == null) 0 else if (halves[0] == null) 1 else 2,
            else => 0,
        };
        const first = corners[turn];
        const second = corners[(turn + 1) % 3];
        const third = corners[(turn + 2) % 3];
        const pieces: []const [3][3]f32 = switch (cut) {
            0 => if (cuts == 0) &.{} else if (self.hump(ref, corners)) |middle| &.{ .{ first, second, middle }, .{ second, third, middle }, .{ third, first, middle } } else &.{},
            1 => &.{ .{ first, halves[turn].?, third }, .{ halves[turn].?, second, third } },
            2 => &.{ .{ halves[turn].?, second, halves[(turn + 1) % 3].? }, .{ first, halves[turn].?, halves[(turn + 1) % 3].? }, .{ first, halves[(turn + 1) % 3].?, third } },
            else => &.{ .{ first, halves[0].?, halves[2].? }, .{ halves[0].?, second, halves[1].? }, .{ halves[2].?, halves[1].?, third }, .{ halves[0].?, halves[1].?, halves[2].? } },
        };
        if (pieces.len == 0) return self.pen.fill(self.at(first), self.at(second), self.at(third), color);
        for (pieces) |smaller| try self.piece(ref, smaller, color, cuts - 1);
    }

    /// The ground halfway between two of its points, when it is not where a
    /// straight line from one to the other has it.
    fn bend(self: *const Drawing, ref: Ref, one: [3]f32, two: [3]f32) ?[3]f32 {
        if (search.flatDistance(one, two) < self.mesh.settings.cell * 4) return null;
        var middle: [3]f32 = undefined;
        var leaves = false;
        for ([3]f32{ 0.25, 0.75, 0.5 }) |share| {
            var line: [3]f32 = undefined;
            for (&line, one, two) |*to, from, other| to.* = from * (1 - share) + other * share;
            middle = self.mesh.closestIn(ref, line) orelse return null;
            if (@abs(middle[1] - line[1]) > smooth * self.growth(line)) leaves = true;
        }
        return if (leaves) middle else null;
    }

    /// The ground in the middle of a triangle whose sides lie on it, when the middle does not.
    fn hump(self: *const Drawing, ref: Ref, corners: [3][3]f32) ?[3]f32 {
        if (search.flatDistance(corners[0], corners[1]) < self.mesh.settings.cell * 4) return null;
        var line: [3]f32 = undefined;
        for (&line, corners[0], corners[1], corners[2]) |*to, one, two, three| to.* = (one + two + three) / 3;
        const middle = self.mesh.closestIn(ref, line) orelse return null;
        return if (@abs(middle[1] - line[1]) > smooth * self.growth(line)) middle else null;
    }

    fn outline(self: *Drawing, ref: Ref, near: bool) !void {
        var buffer: [tile_mod.max_corners][3]f32 = undefined;
        const corners = self.mesh.cornersOf(ref, &buffer);
        const cuts: u32 = if (self.mesh.isLevel(ref)) 0 else most_cuts;
        for (corners, 0..) |corner, edge| {
            const next = corners[if (edge + 1 == corners.len) 0 else edge + 1];
            const ends = self.mesh.endsAt(ref, edge);
            if (ends or near) try self.along(ref, corner, next, ends, cuts);
        }
    }

    fn along(self: *Drawing, ref: Ref, one: [3]f32, two: [3]f32, ends: bool, cuts: u32) !void {
        if (cuts > 0) if (self.bend(ref, one, two)) |middle| {
            try self.along(ref, one, middle, ends, cuts - 1);
            return self.along(ref, middle, two, ends, cuts - 1);
        };
        if (ends) return self.pen.line(self.at(one), self.at(two), edge_color, .solid);
        try self.pen.hairline(self.at(one), self.at(two), faded(ground_color, inner_alpha));
    }

    // ─── The links ───────────────────────────────────────────────────────────

    fn links(self: *Drawing) !void {
        var all = self.mesh.links();
        while (all.next()) |link| {
            if (self.away(link.from) > near_enough * 2) continue;
            const bytes = map.colorOf(link.kind);
            const color: Color = .{ @as(f32, @floatFromInt(bytes[0])) / 255, @as(f32, @floatFromInt(bytes[1])) / 255, @as(f32, @floatFromInt(bytes[2])) / 255, 1 };
            // Those found by rule are many: thin, so that placed ones stand out.
            try self.arch(link, color, link.owner == 0);
            self.shapes += 1;
        }
    }

    /// A line from end to end, over a gap or down an edge as a body goes, with
    /// a head at each end it leads to.
    fn arch(self: *Drawing, link: *const link_mod.Link, color: Color, thin: bool) !void {
        const from = self.at(link.from);
        const to = self.at(link.to);
        const leaps = switch (link.kind) {
            .jump, .drop, .climb => true,
            .ladder, .door, .custom => false,
        };
        const height: f32 = if (leaps) @max(search.flatDistance(link.from, link.to) * 0.25, 0.25) else 0;
        const parts: u32 = if (leaps) 8 else 1;
        var before = from;
        for (1..parts + 1) |part| {
            const share = @as(f32, @floatFromInt(part)) / @as(f32, @floatFromInt(parts));
            // A drop falls at its end: it goes out first.
            const fall = if (leaps) share * share else share;
            var next = from + (to - from) * math.vec3(share, 0, share);
            next[1] = from[1] + (to[1] - from[1]) * (if (to[1] < from[1]) fall else 1 - (1 - share) * (1 - share)) + height * 4 * share * (1 - share);
            if (!leaps) next = to;
            if (thin) try self.pen.hairline(before, next, color) else try self.pen.line(before, next, color, .solid);
            if (part == parts) try self.head(before, next, color);
            if (part == 1 and link.both) try self.head(next, before, color);
            before = next;
        }
    }

    fn head(self: *Drawing, from: Vec, tip: Vec, color: Color) !void {
        const along_raw = tip - from;
        const length = math.length3(along_raw)[0];
        if (length < 1e-4) return;
        const forward = along_raw / math.splat3(length);
        const sides = pen_mod.perpendiculars(forward);
        for ([2]Vec{ sides[0], -sides[0] }) |side| try self.pen.hairline(tip, tip - forward * math.splat3(0.16) + side * math.splat3(0.08), color);
    }

    /// A `NavLink` that leads nowhere: one of its ends is on no ground.
    fn placed(self: *Drawing, world: *const World) !void {
        for (world.entitiesWith(components.NavLink)) |entity| {
            const link = world.getComponent(entity, components.NavLink) orelse continue;
            if (!link.enabled) continue;
            const owner = if (link.kind == .door and world.isAlive(link.door)) link.door else entity;
            const leads = for (self.mesh.placed.items) |*entry| {
                if (entry.salt != 0 and entry.link.owner == owner and !entry.from.isNone() and !entry.to.isNone()) break true;
            } else false;
            if (leads) continue;
            const pose = hierarchy.worldTransform(world, entity);
            const place = shapes_mod.Placement.of(
                .{ pose.position[0], pose.position[1], pose.position[2] },
                .{ pose.rotation[0], pose.rotation[1], pose.rotation[2], pose.rotation[3] },
                .{ 1, 1, 1 },
            );
            const ends = [2][3]f32{ place.apply(.{ link.start[0], link.start[1], link.start[2] }), place.apply(.{ link.end[0], link.end[1], link.end[2] }) };
            const start = math.vec3(ends[0][0], ends[0][1], ends[0][2]);
            const end = math.vec3(ends[1][0], ends[1][1], ends[1][2]);
            try self.pen.line(start, end, stuck_color, .dashed);
            try self.pen.cross(start, 9 * self.pen.view.stroke_px, stuck_color);
            try self.pen.cross(end, 9 * self.pen.view.stroke_px, stuck_color);
            self.shapes += 1;
        }
    }

    // ─── The agents ──────────────────────────────────────────────────────────

    fn agents(self: *Drawing, shown: *const Shown) !void {
        for (shown.navigation.agents.walkers.items) |*walker| {
            if (self.away(walker.place) > near_enough * 2) continue;
            self.shapes += 1;
            const color = switch (walker.state) {
                .walking, .crossing, .arrived, .idle => walking_color,
                .finding => waiting_color,
                .stuck => stuck_color,
            };
            const held = switch (walker.holdup) {
                .doorway, .waiting, .ground, .halted => true,
                .none, .off_ground, .no_way, .blocked => false,
            };
            const middle = self.at(walker.place);
            try self.pen.circle(middle, math.vec3(1, 0, 0), math.vec3(0, 0, 1), @max(walker.radius, 0.1), if (held and walker.state != .stuck) waiting_color else color, .solid);
            const nose = math.vec3(walker.facing[0], 0, walker.facing[1]) * math.splat3(walker.radius);
            try self.pen.line(middle, middle + nose, color, .solid);
            try self.way(shown, walker);
        }
    }

    /// The way it is on, on whichever mesh it walks.
    fn way(self: *Drawing, shown: *const Shown, walker: *const walker_mod.Walker) !void {
        if (walker.crossing) |crossing| try self.pen.line(self.at(walker.place), self.at(crossing.to), way_color, .dashed);
        if (!walker.hasWay() or walker.ground >= shown.navigation.grounds.list.items.len) return;
        const mesh = &shown.navigation.grounds.at(walker.ground).mesh;
        var buffer: [most_corners]search.Turn = undefined;
        const turns = search.straighten(mesh, walker.legs.items[walker.at..], walker.spot.point, walker.end, &buffer);
        var before = self.at(if (walker.crossing) |crossing| crossing.to else walker.place);
        for (turns) |*turn| {
            const corner = self.at(turn.point);
            try self.pen.line(before, corner, way_color, .solid);
            before = corner;
            const link = mesh.linkOf(turn.link) orelse continue;
            const landing = self.at(link.end(turn.backwards));
            try self.pen.line(before, landing, way_color, .dashed);
            before = landing;
        }
        if (turns.len > 0) try self.pen.cross(before, 9 * self.pen.view.stroke_px, way_color);
    }
};
