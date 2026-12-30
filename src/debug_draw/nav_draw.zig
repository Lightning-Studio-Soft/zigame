//! **The `nav_mesh` debug layer** (docs/NAVIGATION.md → "Seeing it"): the ground
//! agents walk on, where it ends, the links that leave it, who walks and the
//! way each of them takes.
//!
//! It draws the mesh that is there and builds nothing: `ops/nav_ops.zig`
//! `show` has it built, and says which one through the hidden `Shown`.
//!
//! The ground is kept as it was drawn, for as long as it is the same and is seen
//! from the same place. From elsewhere it is drawn anew, in the pieces that
//! `nav_cuts.zig` keeps.
const std = @import("std");
const math = @import("../math/vec.zig");
const mesh_mod = @import("../nav/mesh.zig");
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
const nav_cuts = @import("nav_cuts.zig");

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
/// Metres to the eye past which both grow with the distance: there a pixel is more.
const grows_from: f32 = 60;
/// Vertices kept for the layers drawn after this one.
const kept_back = pen_mod.max_vertices / 4;
/// Tiles drawn at most, the nearest to the eye. A mesh can have more: it keeps
/// those of earlier looks for a while.
const most_tiles = 2048;
/// Corners of one way that are drawn.
const most_corners = 64;

const Near = struct {
    away: f32,
    /// The tile's place in the grid. Its slot is a matter of what was built first.
    place: [2]i32,
    slot: u32,

    fn before(_: void, left: Near, right: Near) bool {
        if (left.away != right.away) return left.away < right.away;
        if (left.place[1] != right.place[1]) return left.place[1] < right.place[1];
        return left.place[0] < right.place[0];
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
    cuts: nav_cuts.Cuts,
    /// The tiles with ground, the nearest first. Kept for its memory alone.
    near: std.ArrayList(Near) = .empty,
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
        return .{ .allocator = allocator, .cuts = .init(allocator) };
    }

    pub fn deinit(self: *Kept) void {
        self.cuts.deinit();
        self.near.deinit(self.allocator);
        self.lines.deinit(self.allocator);
        self.triangles.deinit(self.allocator);
    }

    /// Give the memory back: nobody looks at the ground any more.
    pub fn letGo(self: *Kept) void {
        if (self.look == null and self.cuts.list.items.len == 0) return;
        self.deinit();
        self.* = .init(self.allocator);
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

/// Draw it, the ground nearest to the eye first. Ground that `looks` looks do
/// not suffice for is left out until a later picture. Answers the shapes drawn.
pub fn draw(pen: *Pen, world: *const World, kept: *Kept, looks: usize) !u32 {
    const carriers = world.entitiesWith(Shown);
    if (carriers.len == 0) return 0;
    const shown = world.getComponent(carriers[0], Shown).?.*;
    if (shown.ground >= shown.navigation.grounds.list.items.len) return 0;
    var drawing: Drawing = .{
        .pen = pen,
        .mesh = &shown.navigation.grounds.at(shown.ground).mesh,
        .lay = shown.lay,
    };
    try drawing.groundOnce(kept, looks);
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
    fn groundOnce(self: *Drawing, kept: *Kept, looks: usize) !void {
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
        try kept.cuts.begin(self.mesh, looks);
        try self.ground(kept);
        kept.drawn += 1;
        // There is more to come.
        if (kept.cuts.behind) return;
        kept.truncated = pen.truncated;
        kept.shapes = self.shapes - shapes;
        kept.lines.clearRetainingCapacity();
        kept.triangles.clearRetainingCapacity();
        try kept.lines.appendSlice(kept.allocator, batch.lines.items[lines..]);
        try kept.triangles.appendSlice(kept.allocator, batch.triangles.items[triangles..]);
        kept.look = look;
    }

    fn ground(self: *Drawing, kept: *Kept) !void {
        const cuts = &kept.cuts;
        const side = self.mesh.settings.tileSize();
        kept.near.clearRetainingCapacity();
        for (self.mesh.slots.items, 0..) |*slot, number| {
            if (!slot.used or slot.tile.polygons.len == 0) continue;
            const middle = [3]f32{
                (@as(f32, @floatFromInt(slot.tile.x)) + 0.5) * side,
                slot.tile.polygons[0].heights[0],
                (@as(f32, @floatFromInt(slot.tile.z)) + 0.5) * side,
            };
            try kept.near.append(kept.allocator, .{ .away = self.away(middle), .place = .{ slot.tile.x, slot.tile.z }, .slot = @intCast(number) });
        }
        std.mem.sort(Near, kept.near.items, {}, Near.before);
        const list = kept.near.items[0..@min(kept.near.items.len, most_tiles)];
        for (list) |*one| cuts.want(one.slot, one.away);
        const Tile = struct { cut: *const nav_cuts.Cut, polygons: u32, near: bool };
        var tiles: [most_tiles]Tile = undefined;
        var ready: usize = 0;
        var room = self.pen.budget -| kept_back;
        for (list) |*one| {
            const cut = try cuts.of(self.mesh, one.slot) orelse continue;
            const near = one.away <= near_enough + side;
            const inner = if (near) cut.lines.items.len - cut.ends else 0;
            const vertices = cut.pieces.items.len * 3 + cut.ends * self.pen.lineVertices() + inner * 2;
            if (vertices > room) {
                self.pen.truncated = true;
                break;
            }
            room -= vertices;
            tiles[ready] = .{ .cut = cut, .polygons = @intCast(self.mesh.slots.items[one.slot].tile.polygons.len), .near = near };
            ready += 1;
        }
        // Fills first: lines over them stay whole.
        for (tiles[0..ready]) |*tile| {
            for (tile.cut.pieces.items) |*piece| {
                try self.pen.fill(self.at(piece.corners[0]), self.at(piece.corners[1]), self.at(piece.corners[2]), faded(areaColor(piece.area), ground_alpha));
            }
            self.shapes += tile.polygons;
        }
        for (tiles[0..ready]) |*tile| for (tile.cut.lines.items) |*line| {
            if (line.ends) {
                try self.pen.line(self.at(line.from), self.at(line.to), edge_color, .solid);
            } else if (tile.near) try self.pen.hairline(self.at(line.from), self.at(line.to), faded(ground_color, inner_alpha));
        };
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
