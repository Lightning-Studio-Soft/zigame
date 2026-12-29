//! Where the surfaces of a `TraceScene` are, for who has to know it without a
//! ray: the light probes work only where there is something to light
//! (`gpu/light_probes.zig`).
const std = @import("std");
const zm = @import("zmath");
const culling = @import("culling.zig");
const trace_bvh = @import("trace_bvh.zig");
const trace_mesh = @import("trace_mesh.zig");
const trace_scene = @import("trace_scene.zig");

const Box = trace_bvh.Box;
const Mat = zm.Mat;
const Vec = zm.Vec;
const TraceScene = trace_scene.TraceScene;

pub const Which = enum {
    /// What stands still.
    still,
    /// What moved lately.
    loose,
};

/// Whether any surface that stands still is in `within`, give or take `least`. Ground that
/// was just dug and a thing just put down do, though the tree of still things hasn't them yet.
pub fn meets(scene: *const TraceScene, within: Box, least: f32) bool {
    var seeker = Seeker{};
    visit(scene, .still, within, least, &seeker);
    for (scene.loose.items) |id| {
        if (seeker.met) break;
        if (!scene.instances.items[id].moves) visitInstance(scene, id, within, least, &seeker);
    }
    return seeker.met;
}

const Seeker = struct {
    met: bool = false,

    fn meet(self: *Seeker, _: Box) void {
        self.met = true;
    }
};

/// Whether a visitor has seen what it came for.
fn hasEnough(visitor: anytype) bool {
    if (@TypeOf(visitor) != *Seeker) return false;
    return visitor.met;
}

/// Call `visitor.meet(box)` for boxes that together hold every surface in
/// `within`, each no wider than `least` unless a whole thing is smaller still:
/// near surfaces, not the space between them.
pub fn visit(scene: *const TraceScene, which: Which, within: Box, least: f32, visitor: anytype) void {
    switch (which) {
        .still => {
            if (scene.still.count == 0) return;
            const base = scene.still.at.? / trace_mesh.node_words;
            var waiting: [trace_bvh.stack_size + trace_bvh.width]u32 = undefined;
            waiting[0] = 0;
            var count: usize = 1;
            while (count > 0) {
                count -= 1;
                const node = &scene.still.nodes[waiting[count]];
                for (node.children, 0..) |child, slot| {
                    if (child == trace_bvh.no_child or !overlap(node.childBox(slot), within)) continue;
                    if (trace_bvh.Leaf.of(child)) |leaf| {
                        visitInstance(scene, leaf.first, within, least, visitor);
                        if (hasEnough(visitor)) return;
                        continue;
                    }
                    waiting[count] = child - base;
                    count += 1;
                }
            }
        },
        .loose => for (scene.loose.items) |id| visitInstance(scene, id, within, least, visitor),
    }
}

fn visitInstance(scene: *const TraceScene, id: trace_scene.InstanceId, within: Box, least: f32, visitor: anytype) void {
    const instance = &scene.instances.items[id];
    if (!overlap(instance.box, within)) return;
    if (widest(instance.box) <= least) return visitor.meet(instance.box);
    const mesh = &instance.mesh.built.?;
    const nodes = mesh.nodeSlice();
    var waiting: [trace_bvh.stack_size + trace_bvh.width]u32 = undefined;
    waiting[0] = 0;
    var count: usize = 1;
    while (count > 0) {
        count -= 1;
        const node = &nodes[waiting[count]];
        for (node.children, 0..) |child, slot| {
            if (child == trace_bvh.no_child) continue;
            const box = culling.transformBox(node.childBox(slot), instance.matrix);
            if (!overlap(box, within)) continue;
            if (hasEnough(visitor)) return;
            if (widest(box) <= least) {
                visitor.meet(box);
                continue;
            }
            const leaf = trace_bvh.Leaf.of(child) orelse {
                waiting[count] = child;
                count += 1;
                continue;
            };
            for (mesh.shapes()[leaf.first..][0..leaf.count]) |*shape| visitTriangle(shape, instance.matrix, within, least, visitor);
        }
    }
}

fn visitTriangle(shape: *const trace_mesh.Shape, matrix: Mat, within: Box, least: f32, visitor: anytype) void {
    const corner = zm.mul(Vec{ shape.corner[0], shape.corner[1], shape.corner[2], 1 }, matrix);
    const edge_ab = zm.mul(Vec{ shape.edge_ab[0], shape.edge_ab[1], shape.edge_ab[2], 0 }, matrix);
    const edge_ac = zm.mul(Vec{ shape.edge_ac[0], shape.edge_ac[1], shape.edge_ac[2], 0 }, matrix);
    _ = visitPieces(.{ corner, corner + edge_ab, corner + edge_ac }, within, least, visitor);
}

/// So many pieces of one triangle are looked at. Ground across the whole of a level takes some thirty thousand.
pub const most_pieces = 1 << 18;

/// A wide triangle is a surface, not the box around it: cut in halves until the
/// pieces are small. Says how many it looked at.
pub fn visitPieces(triangle: [3]Vec, within: Box, least: f32, visitor: anytype) usize {
    // Each cut halves the longest side, so a hundred kilometres are cut to a metre in forty.
    var waiting: [64][3]Vec = undefined;
    waiting[0] = triangle;
    var count: usize = 1;
    var looked: usize = 0;
    while (count > 0) {
        count -= 1;
        looked += 1;
        const piece = waiting[count];
        const low: [4]f32 = @min(piece[0], piece[1], piece[2]);
        const high: [4]f32 = @max(piece[0], piece[1], piece[2]);
        const box = Box{ .min = low[0..3].*, .max = high[0..3].* };
        if (!overlap(box, within)) continue;
        if (hasEnough(visitor)) return looked;
        if (widest(box) <= least or count + 2 > waiting.len or looked >= most_pieces) {
            visitor.meet(box);
            continue;
        }
        var longest: usize = 0;
        var most: f32 = -1;
        for (0..3) |side| {
            const along = piece[(side + 1) % 3] - piece[side];
            const long = zm.dot3(along, along)[0];
            if (long > most) {
                most = long;
                longest = side;
            }
        }
        const first = piece[longest];
        const second = piece[(longest + 1) % 3];
        const across = piece[(longest + 2) % 3];
        const middle = (first + second) * @as(Vec, @splat(0.5));
        // Far from the origin the middle of a short side is one of its ends, and a half would be as wide as the whole, for ever.
        const runs: [4]f32 = @abs(second - first);
        const axis = std.mem.findMax(f32, runs[0..3]);
        const ends = [3][4]f32{ first, middle, second };
        if (!(most >= 0) or !std.math.isFinite(most) or ends[1][axis] == ends[0][axis] or ends[1][axis] == ends[2][axis]) {
            visitor.meet(box);
            continue;
        }
        waiting[count] = .{ first, middle, across };
        waiting[count + 1] = .{ middle, second, across };
        count += 2;
    }
    return looked;
}

fn overlap(box: Box, within: Box) bool {
    for (box.min, box.max, within.min, within.max) |low, high, least, most| {
        if (!(low <= most and high >= least)) return false;
    }
    return true;
}

fn widest(box: Box) f32 {
    return @max(box.max[0] - box.min[0], box.max[1] - box.min[1], box.max[2] - box.min[2]);
}

test {
    _ = @import("trace_visit_tests.zig");
}
