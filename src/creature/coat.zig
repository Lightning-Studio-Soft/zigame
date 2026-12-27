//! Compare neighbours in metres, including across UV cuts. Dyes are in
//! picture values, shape channels are linear, and lengths are in metres.
const std = @import("std");
const space = @import("space.zig");
const report = @import("report.zig");
const mesh = @import("mesh.zig");
const Dot = @import("surface.zig").Dot;
const Image = @import("../image/png.zig").Image;
const Point = space.Point;
const Review = report.Review;
const Spots = report.Spots;
const add = space.add;
const sub = space.sub;
const dot = space.dot;
const scale = space.scale;
const number = space.number;
const UV = [2]f64;
const Pixel = [4]f64;

pub const Maps = struct {
    shape: ?Image = null,
    color: ?Image = null,
    long: f64,
    fn hair(self: Maps, uv: UV) Hair {
        const pixel = sample(self.shape orelse return .{ .lean = space.zero, .length = self.long }, uv);
        return .{ .lean = .{ pixel[0] * 2 - 1, pixel[1] * 2 - 1, pixel[2] * 2 - 1 }, .length = pixel[3] * self.long };
    }
};
const Hair = struct { lean: Point, length: f64 };

/// Clamp to the border, including a 1x1 map.
fn sample(image: Image, uv: UV) Pixel {
    var result: Pixel = @splat(0);
    const column = std.math.clamp(uv[0] * number(image.width) - 0.5, 0, number(image.width - 1));
    const row = std.math.clamp(uv[1] * number(image.height) - 0.5, 0, number(image.height - 1));
    const left: usize = @intFromFloat(column);
    const top: usize = @intFromFloat(row);
    const across = column - number(left);
    const down = row - number(top);
    for (0..2) |dy| for (0..2) |dx| {
        const pixel = @min(top + dy, image.height - 1) * image.width + @min(left + dx, image.width - 1);
        const weight = (if (dx == 0) 1 - across else across) * (if (dy == 0) 1 - down else down);
        for (&result, 0..) |*lane, index| lane.* += number(image.rgba[pixel * 4 + index]) * weight / 255;
    };
    return result;
}

pub fn inspect(review: *Review, samples: []Dot, maps: Maps, others: *space.Tree, parts: []const report.Part) !void {
    const arena = review.arena;
    const limits = review.config.limits;
    const points = try arena.alloc(Point, samples.len);
    var total: f64 = 0;
    for (samples, points) |*sample_at, *point| {
        point.* = sample_at.point;
        const hair = maps.hair(sample_at.uv);
        sample_at.lean = space.length(hair.lean);
        sample_at.length = hair.length;
        sample_at.way = space.unit(hair.lean);
        total += sample_at.cm2;
        const angle = @min(sample_at.lean, 1) * (std.math.pi / 2.0);
        const normal = sample_at.normal;
        const tangent = space.unit(sub(sample_at.way, scale(normal, dot(sample_at.way, normal))));
        const direction = add(scale(normal, @cos(angle)), scale(tangent, @sin(angle)));
        sample_at.tip = add(sample_at.point, scale(direction, hair.length));
    }
    var tree = try space.Tree.init(arena, points);
    var list: space.Tree.List = .{};
    // A short-to-long transition around the lip of a thin sheet (an ear)
    // is expected. Identify both sides before inspecting pairs.
    for (samples, 0..) |*first, index| {
        for (try tree.around(index, 0.008, &list)) |other| {
            const second = &samples[other];
            if (dot(first.normal, second.normal) < -0.3) {
                first.thin = true;
                second.thin = true;
            }
        }
    }
    var partings: Spots = .empty;
    for (samples, 0..) |*first, index| {
        for (try tree.around(index, 0.0045, &list)) |other| {
            const second = &samples[other];
            const direction = dot(first.normal, second.normal);
            const diff = sub(first.point, second.point);
            const distance = space.length(diff);
            if (direction <= 0.6 or distance <= 0.0025) continue;
            if (!(first.thin and second.thin and direction < 0.93)) {
                const jump = @abs(first.length - second.length) / distance;
                first.jump = @max(first.jump, jump);
                second.jump = @max(second.jump, jump);
            }
            if (@min(first.length, second.length) > 0.008 and @min(first.lean, second.lean) > 0.35 and
                dot(diff, sub(first.way, second.way)) > 0 and space.degrees(dot(first.way, second.way)) > limits.part_deg)
            {
                if (partings.items.len >= 524288) return error.TooManyPartings;
                try partings.append(arena, .{ .point = scale(add(first.point, second.point), 0.5) });
            }
        }
    }
    var bald: Spots = .empty;
    var jumps: Spots = .empty;
    var inward: Spots = .empty;
    for (samples) |one| {
        const spot: report.Spot = .{ .point = one.point, .amount = one.cm2 };
        if (one.lean > 0.2 and dot(one.way, one.normal) < -0.35 and one.length > 0.003) try inward.append(arena, spot);
        const short = one.length < limits.bald_mm / 1000;
        if (!short and one.jump <= limits.jump) continue;
        if ((try others.nearest(one.point)).squared <= 0.008 * 0.008) continue;
        if (short and !review.excuse(one.point, "bald_cm2", one.cm2)) try bald.append(arena, spot);
        if (one.jump > limits.jump and !review.excuse(one.point, "jump_cm2", one.cm2)) try jumps.append(arena, .{ .point = one.point, .amount = one.cm2, .peak = one.jump });
    }
    try review.patches("bald spots", bald.items, 0.004, limits.bald_cm2, "cm2", "Grow hair here or declare an intentional bare patch.", .area);
    try review.patches("abrupt length change", jumps.items, 0.005, limits.jump_cm2, "cm2", "Spread the change over more skin.", .area);
    try review.patches("partings that show skin", partings.items, 0.006, limits.part_cm, "cm", "Comb both sides in the same direction.", .span);
    try percentage(review, review.body.name, "hair grows into the skin", inward.items, total, limits.into_skin_pct, "Turn the comb out of the body.", false);
    try seams(review, samples, &tree, maps);
    for (parts) |part| {
        if (!std.ascii.startsWithIgnoreCase(part.name, "eye")) continue;
        const box = part.bounds();
        const center = box.center();
        const radius = box.span() / 2;
        var hits: Spots = .empty;
        for (samples) |one| {
            if (space.length(sub(one.tip, center)) < radius and space.length(sub(one.point, center)) > radius * 1.15)
                try hits.append(arena, .{ .point = one.point, .amount = one.cm2 });
        }
        try percentage(review, part.name, "hair ends inside the eye", hits.items, std.math.pi * radius * radius * 1e4, limits.eye_hair_pct, "Shorten the hair or comb it away from the eye.", true);
    }
}
fn percentage(review: *Review, part: []const u8, what: []const u8, spots: []const report.Spot, total: f64, limit: f64, hint: []const u8, warn: bool) !void {
    if (total <= 0) return;
    var area: f64 = 0;
    for (spots) |spot| area += spot.amount;
    const pct = 100 * area / total;
    if (pct <= limit) return;
    for (spots) |spot| try review.mark(spot.point);
    try review.emit(part, what, pct, limit, "%", spots, hint, warn);
}
fn seams(review: *Review, samples: []const Dot, tree: *space.Tree, maps: Maps) !void {
    var previous: std.AutoHashMapUnmanaged([3]i64, usize) = .empty;
    const arena = review.arena;
    const limits = review.config.limits;
    const Cut = struct { point: Point, steps: [3]f64 };
    var cuts: std.ArrayList(Cut) = .empty;
    for (review.body.vertices, 0..) |vertex, index| {
        const entry = try previous.getOrPut(arena, mesh.key(vertex.point));
        defer entry.value_ptr.* = index;
        if (!entry.found_existing) continue;
        const other = review.body.vertices[entry.value_ptr.*];
        if (@max(@abs(vertex.uv[0] - other.uv[0]), @abs(vertex.uv[1] - other.uv[1])) <= 0.002) continue;
        const first = maps.hair(vertex.uv);
        const second = maps.hair(other.uv);
        const edge = samples[(try tree.nearest(vertex.point)).index].thin;
        const diff = if (edge) 0 else @abs(first.length - second.length) * 1000;
        const tilt = if (@min(space.length(first.lean), space.length(second.lean)) > 0.3 and @min(first.length, second.length) > 0.004)
            space.degrees(dot(space.unit(first.lean), space.unit(second.lean)))
        else
            0;
        var dye: f64 = 0;
        if (maps.color) |image| {
            const left = sample(image, vertex.uv);
            const right = sample(image, other.uv);
            for (0..3) |lane| dye = @max(dye, @abs(left[lane] - right[lane]));
        }
        try cuts.append(arena, .{ .point = vertex.point, .steps = .{ diff, tilt, dye } });
    }
    if (cuts.items.len == 0) {
        try review.skip("No duplicated positions with different UVs. No cuts to compare.");
        return;
    }
    const values = try arena.alloc(f64, cuts.items.len);
    for ([_]f64{ limits.seam_mm, limits.seam_deg, limits.seam_color }, [_][]const u8{ "step across cuts in length", "step across cuts in comb", "step across cuts in dye" }, [_][]const u8{ "mm", "degrees", "0-1" }, 0..) |limit, what, unit, index| {
        var worst: report.Spot = .{ .point = space.zero, .amount = 0 };
        for (cuts.items, values) |cut, *value| {
            value.* = cut.steps[index];
            if (value.* > worst.amount) worst = .{ .point = cut.point, .amount = value.* };
        }
        const pct = space.percentile(values, 0.98);
        if (pct <= limit) continue;
        for (cuts.items) |cut| if (cut.steps[index] > limit) {
            try review.mark(cut.point);
        };
        try review.emit(review.body.name, what, pct, limit, unit, &.{worst}, "Paint the cut from both sides so they match.", false);
    }
}
