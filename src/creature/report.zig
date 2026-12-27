//! Findings carry a physical measurement and rest-space locations. The
//! preview and the text use the very same sets of samples.
const std = @import("std");
const space = @import("space.zig");
const places = @import("places.zig");
const Point = space.Point;
const Text = []const u8;

pub const Vertex = struct { point: Point, normal: Point = space.zero, uv: [2]f64 = .{ 0, 0 }, bone: Text = "body", weight: f64 = 1 };
pub const Face = [3]usize;
pub const Part = struct {
    name: Text,
    vertices: []const Vertex,
    faces: []const Face,
    pub fn bounds(self: Part) space.Bounds {
        var box: space.Bounds = .{};
        for (self.vertices) |vertex| box.push(vertex.point);
        return box;
    }
    pub fn points(self: Part, arena: std.mem.Allocator) ![]Point {
        const result = try arena.alloc(Point, self.vertices.len);
        for (self.vertices, result) |vertex, *point| point.* = vertex.point;
        return result;
    }
};
pub const Place = struct { bone: Text, at: Point, amount: f64, peak: ?f64 = null };
pub const Finding = struct {
    state: enum { FAIL, warn },
    part: Text,
    what: Text,
    value: f64,
    limit: f64,
    unit: Text,
    where: []const Place,
    hint: Text,
};
pub const Excused = struct { name: Text, valley_mm: f64 = 0, bald_cm2: f64 = 0, jump_cm2: f64 = 0 };
pub const Report = struct {
    model: Text,
    part: Text,
    fur: Text,
    failed: usize = 0,
    warnings: usize = 0,
    findings: []const Finding = &.{},
    excused: []Excused,
    measured: places.Drawing = .{},
    skipped: []const Text = &.{},
    questions: []const Text = &@import("questions.zig").questions,
    marks: Text = "",
    json: Text = "",
};
pub const Spot = struct { point: Point, amount: f64 = 1, peak: ?f64 = null };
pub const Spots = std.ArrayList(Spot);
pub const Review = struct {
    arena: std.mem.Allocator,
    config: places.Config,
    body: Part,
    tree: space.Tree,
    report: Report,
    rows: std.ArrayList(Finding) = .empty,
    marks: std.ArrayList(Point) = .empty,
    skips: std.ArrayList(Text) = .empty,
    rims: std.ArrayList(f64) = .empty,

    pub fn init(arena: std.mem.Allocator, config: places.Config, body: Part) !Review {
        const excused = try arena.alloc(Excused, config.bare.len);
        for (excused, config.bare) |*entry, region| entry.* = .{ .name = region.name };
        return .{ .arena = arena, .config = config, .body = body, .tree = try .init(arena, try body.points(arena)), .report = .{ .model = "", .part = body.name, .fur = "skipped (no fur)", .excused = excused } };
    }
    pub fn skip(self: *Review, why: Text) !void {
        try self.skips.append(self.arena, why);
        self.report.skipped = self.skips.items;
    }
    /// Only these three tests allow exceptions. Credit each sample once, to
    /// the first matching region, before the remaining patches are grouped.
    pub fn excuse(self: *Review, point: Point, comptime field: Text, amount: f64) bool {
        for (self.config.bare, self.report.excused) |region, *entry| {
            if (!region.contains(point)) continue;
            @field(entry, field) += amount;
            return true;
        }
        return false;
    }
    pub fn bone(self: *Review, point: Point) !Text {
        return self.body.vertices[(try self.tree.nearest(point)).index].bone;
    }
    pub fn mark(self: *Review, point: Point) !void {
        if (self.marks.items.len >= 2_000_000) return error.TooManyMarks;
        try self.marks.append(self.arena, point);
    }
    pub fn emit(self: *Review, part: Text, what: Text, value: f64, limit: f64, unit: Text, spots: []const Spot, hint: Text, warn: bool) !void {
        if (spots.len == 0) return;
        const locations = try self.arena.alloc(Place, @min(256, spots.len));
        for (locations, spots[0..locations.len]) |*location, spot| {
            location.* = .{ .at = spot.point, .bone = try self.bone(spot.point), .amount = spot.amount, .peak = spot.peak };
        }
        try self.rows.append(self.arena, .{ .part = part, .what = what, .value = value, .limit = limit, .unit = unit, .where = locations, .hint = hint, .state = if (warn) .warn else .FAIL });
        self.report.findings = self.rows.items;
        if (warn) self.report.warnings += 1 else self.report.failed += 1;
    }
    pub fn count(self: *Review, part: Text, what: Text, spots: []const Spot, hint: Text) !void {
        for (spots) |spot| try self.mark(spot.point);
        try self.emit(part, what, space.number(spots.len), 0, "count", spots, hint, false);
    }
    /// Sum qualifying areas or edge lengths, or measure the span of a parting.
    pub fn patches(self: *Review, what: Text, samples: []const Spot, radius: f64, threshold: f64, unit: Text, hint: Text, metric: enum { area, length, span, coverage }) !void {
        if (samples.len == 0) return;
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const temp = scratch.allocator();
        const points = try temp.alloc(Point, samples.len);
        for (samples, points) |sample, *point| point.* = sample.point;
        var tree = try space.Tree.init(temp, points);
        const groups = try space.Groups.init(temp, samples.len);
        var neighbors: space.Tree.List = .{};
        for (samples, 0..) |_, index| for (try tree.around(index, radius, &neighbors)) |other| groups.join(index, other);
        const Patch = struct { count: usize = 0, sum: Point = space.zero, box: space.Bounds = .{}, amount: f64 = 0, peak: ?f64 = null };
        const grouped = try temp.alloc(Patch, samples.len);
        @memset(grouped, .{});
        for (samples, 0..) |sample, index| {
            const patch = &grouped[groups.root(index)];
            patch.count += 1;
            patch.sum = space.add(patch.sum, sample.point);
            patch.box.push(sample.point);
            patch.amount += sample.amount;
            if (sample.peak) |peak| patch.peak = @max(peak, patch.peak orelse 0);
        }
        var result: Spots = .empty;
        var total: f64 = 0;
        for (grouped) |*patch| {
            if (patch.count == 0) continue;
            if (metric == .span) patch.amount = patch.box.span() * 100;
            if (metric != .coverage and patch.amount <= threshold) continue;
            total += patch.amount;
            try result.append(temp, .{ .point = space.scale(patch.sum, 1 / space.number(patch.count)), .amount = patch.amount, .peak = patch.peak });
        }
        for (samples, 0..) |sample, index| if (metric == .coverage or grouped[groups.root(index)].amount > threshold) {
            try self.mark(sample.point);
        };
        std.mem.sort(Spot, result.items, {}, struct {
            fn more(_: void, left: Spot, right: Spot) bool {
                return left.amount > right.amount;
            }
        }.more);
        try self.emit(self.body.name, what, total, threshold, unit, result.items, hint, metric == .span or metric == .coverage);
    }
};
