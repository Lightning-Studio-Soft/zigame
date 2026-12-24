//! Where in the picture something may be (`gpu/decal_cover.zig`): what is seen
//! of a box is never missed, wherever the eye is, and a small one far off is
//! not taken to be everywhere.
const std = @import("std");
const decal_cover = @import("decal_cover.zig");
const culling = @import("culling.zig");
const world_renderer = @import("world_renderer.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;

const Cells = decal_cover.Cells;
const Cover = decal_cover.Cover;
const expect = std.testing.expect;

const unit = culling.Box{ .min = .{ -0.5, -0.5, -0.5 }, .max = .{ 0.5, 0.5, 0.5 } };
const eye = world_renderer.EntityCamera{ .pos = .{ 0, 0, 0, 0 }, .forward = .{ 0, 0, -1, 0 }, .up = .{ 0, 1, 0, 0 }, .fov_y = 1, .near = 0.05, .far = 500 };

fn from(random: std.Random, low: f32, high: f32) f32 {
    return low + (high - low) * random.float(f32);
}

fn withLane(vector: math.Vec, axis: usize, value: f32) math.Vec {
    var lanes: [4]f32 = vector;
    lanes[axis] = value;
    return lanes;
}

/// The outermost cells of `cells`, side by side.
fn edges(cells: Cells) [4]Cells {
    var out: [4]Cells = @splat(cells);
    out[0].right = cells.left;
    out[1].left = cells.right;
    out[2].high = cells.low;
    out[3].low = cells.high;
    return out;
}

/// The cell a point of the picture is in, null when it is outside of it.
fn cellOf(to_clip: math.Mat, point: [3]f32) ?Cells {
    var clip = to_clip[3];
    for (point, 0..) |value, axis| clip += to_clip[axis] * @as(math.Vec, @splat(value));
    if (!(clip[3] > 0) or @abs(clip[0]) > clip[3] or @abs(clip[1]) > clip[3] or clip[2] < 0 or clip[2] > clip[3]) return null;
    const column: u6 = @intFromFloat(@min((clip[0] / clip[3] + 1) * 32, 63));
    const row: u6 = @intFromFloat(@min((clip[1] / clip[3] + 1) * 32, 63));
    return .{ .left = column, .right = column, .low = row, .high = row };
}

test "decal cover: no point of a box is seen outside its cells, before the eye, beside it or behind it" {
    var state = std.Random.DefaultPrng.init(11);
    const random = state.random();
    var seen: usize = 0;
    var round_the_eye: usize = 0;
    for ([_]components.ProjectionMode{ .perspective, .orthographic }) |mode| {
        var camera = eye;
        camera.mode = mode;
        camera.ortho_size = 6;
        const view_proj = camera.camera().viewProjection(1.6);
        for (0..3000) |_| {
            const turn = math.normalize3(math.vec3(from(random, -1, 1), from(random, -1, 1), from(random, -1, 1) + 1e-3));
            const placed = Transform.ident
                .withScaleVec(math.vec3(from(random, 0.05, 6), from(random, 0.05, 6), from(random, 0.05, 6)))
                .withRotation(turn, from(random, 0, std.math.tau))
                .translate(math.vec3(from(random, -9, 9), from(random, -6, 6), from(random, -24, 4)));
            const to_clip = math.mul(placed.toMat4(), view_proj);
            const cells = Cells.of(unit, to_clip);
            var cover = Cover{};
            if (cells) |there| cover.add(there);
            if (cells) |there| if (std.meta.eql(there, Cells.everywhere)) {
                round_the_eye += 1;
            };
            for (0..60) |_| {
                const point = [3]f32{ from(random, -0.5, 0.5), from(random, -0.5, 0.5), from(random, -0.5, 0.5) };
                const at = cellOf(to_clip, point) orelse continue;
                seen += 1;
                try expect(cover.meets(at));
            }
        }
    }
    // It was tried on what is seen, and on boxes the eye is in or beside.
    try expect(seen > 20_000);
    try expect(round_the_eye > 100);
}

test "decal cover: eight boxes asked about at once are told apart as each is alone, and none over a covered cell is missed" {
    var state = std.Random.DefaultPrng.init(5);
    const random = state.random();
    var asked: usize = 0;
    var alone: usize = 0;
    var together: usize = 0;
    for ([_]components.ProjectionMode{ .perspective, .orthographic }) |mode| {
        var camera = eye;
        camera.mode = mode;
        camera.ortho_size = 6;
        const view_proj = camera.camera().viewProjection(1.6);
        // How large a cell is out there, whatever its distance.
        const cell = [2]f32{ 1 / (32 * view_proj[0][0]), 1 / (32 * view_proj[1][1]) };
        for (0..1500) |round| {
            var cover = Cover{};
            for (0..round % 5) |_| {
                const left = random.uintLessThan(u6, 60);
                const low = random.uintLessThan(u6, 60);
                cover.add(.{ .left = left, .right = left + random.uintAtMost(u6, 3), .low = low, .high = low + random.uintAtMost(u6, 3) });
            }
            var min: [3][decal_cover.lane_count]f32 = undefined;
            var max = min;
            // Where each is by itself: as it lies, and as the box round it does.
            var cells_of: [decal_cover.lane_count][2]?Cells = undefined;
            for (&cells_of, 0..) |*found, lane| {
                const turn = math.normalize3(math.vec3(from(random, -1, 1), from(random, -1, 1), from(random, -1, 1) + 1e-3));
                var transform = Transform.ident
                    .withScaleVec(math.vec3(from(random, 0.05, 2), from(random, 0.05, 2), from(random, 0.05, 2)))
                    .withRotation(turn, from(random, 0, std.math.tau))
                    .translate(math.vec3(from(random, -12, 12), from(random, -8, 8), from(random, -40, 2)));
                // Some have their sides where cells end: the two ways to work it
                // out round to either side of that.
                if (mode == .orthographic and lane % 2 == 0) {
                    transform.rotation = Transform.ident.rotation;
                    for (cell, 0..) |size, axis| {
                        const wide: f32 = @floatFromInt(random.intRangeAtMost(i32, 1, 5));
                        const first: f32 = @floatFromInt(random.intRangeAtMost(i32, -32, 26));
                        transform.scale = withLane(transform.scale, axis, wide * size);
                        transform.position = withLane(transform.position, axis, (first + wide / 2) * size);
                    }
                }
                const placed = transform.toMat4();
                const box = culling.transformBox(unit, placed);
                for (0..3) |axis| {
                    min[axis][lane] = box.min[axis];
                    max[axis][lane] = box.max[axis];
                }
                found.* = .{ Cells.of(unit, math.mul(placed, view_proj)), Cells.of(box, view_proj) };
            }
            const answers: [decal_cover.lane_count]bool = cover.meetsEach(&min, &max, &view_proj);
            for (answers, cells_of, 0..) |answer, found, lane| {
                var over = [2]bool{ false, false };
                for (found, &over) |by_itself, *is_over| {
                    const cells = by_itself orelse continue;
                    is_over.* = cover.meets(cells);
                    // Nor is one missed that only its last cells are over.
                    if (round % 8 == 0) for (edges(cells)) |edge| {
                        var strip = Cover{};
                        strip.add(edge);
                        const there: [decal_cover.lane_count]bool = strip.meetsEach(&min, &max, &view_proj);
                        try expect(there[lane]);
                    };
                }
                try expect(answer or !(over[0] or over[1]));
                asked += 1;
                alone += @intFromBool(over[1]);
                together += @intFromBool(answer);
            }
        }
    }
    // One box alone is not said to be there much oftener, and most are not.
    std.debug.print("decal cover: of {d} boxes, {d} may be over a covered cell; asked about together, {d}\n", .{ asked, alone, together });
    try expect(alone > 1000 and together < alone * 5 / 4 and together * 2 < asked);
}

test "decal cover: a box takes the cells it is seen in and no more, and one off the picture takes none" {
    const view_proj = eye.camera().viewProjection(1);
    // Half a metre ten metres ahead, in a picture 10.9 m across there.
    const ahead = Cells.of(unit, math.mul(Transform.ident.withScale(0.5).translate(math.vec3(0, 0, -10)).toMat4(), view_proj)).?;
    try std.testing.expectEqual(Cells{ .left = 30, .right = 33, .low = 30, .high = 33 }, ahead);
    const beside = Cells.of(unit, math.mul(Transform.ident.withScale(0.5).translate(math.vec3(3, 2, -10)).toMat4(), view_proj)).?;
    try expect(beside.left > ahead.right and beside.low > ahead.high);
    try std.testing.expectEqual(null, Cells.of(unit, math.mul(Transform.ident.translate(math.vec3(9, 0, -10)).toMat4(), view_proj)));

    var cover = Cover{};
    try expect(!cover.meets(.everywhere));
    cover.add(ahead);
    try expect(cover.meets(ahead) and cover.meets(.everywhere) and !cover.meets(beside));
    // The same rows, the same columns, and neither.
    try expect(!cover.meets(.{ .left = 34, .right = 63, .low = 30, .high = 33 }));
    try expect(!cover.meets(.{ .left = 30, .right = 33, .low = 34, .high = 63 }));
    cover.add(.everywhere);
    try expect(cover.meets(beside));
}
