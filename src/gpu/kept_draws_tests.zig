//! The table of kept draws on its own (`kept_draws.zig`), without a GPU: what
//! it says of eight boxes at once is what `culling.classify` says of each, its
//! order is a stable sort's, and what its rows share is held exactly as long as
//! a row names it. That a frame drawn from it is the same picture is
//! `kept_draws_render_tests.zig`'s to say.
const std = @import("std");
const wgpu = @import("wgpu");
const zm = @import("zmath");
const culling = @import("culling.zig");
const detail_choice = @import("detail_choice.zig");
const forward = @import("forward_pipeline.zig");
const gpu_types = @import("gpu_types.zig");
const kept_draws = @import("kept_draws.zig");
const surface_pipeline = @import("surface_pipeline.zig");
const math = @import("../math/vec.zig");
const Entity = @import("../ecs/sparse_set.zig").Entity;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Kept = kept_draws.Kept;
const Recorded = kept_draws.Recorded;

const unit = culling.Box{ .min = .{ -0.5, -0.5, -0.5 }, .max = .{ 0.5, 0.5, 0.5 } };

/// A buffer nobody draws with: the table only compares it.
fn buffer(number: usize) wgpu.WGPUBuffer {
    return @ptrFromInt(number * 4096);
}

/// A draw of the `number`th mesh at `place`.
fn draws(number: usize, place: [3]f32) Recorded {
    const model = zm.translation(place[0], place[1], place[2]);
    return .{
        .draw = .{
            .vertex_buffer = buffer(number + 1),
            .vertex_count = 24,
            .index_buffer = null,
            .index_count = 0,
            .instance_buffer = buffer(1),
            .instance_offset = 0,
            .instance_count = 1,
            .toon = false,
            .holes = false,
        },
        .instance = .fromMatrix(model, .{}),
        .model = model,
        .bounds = unit,
        .triangles = 12,
    };
}

/// A table, and the choices its levels go back to.
const Rig = struct {
    table: Kept = .{},
    choices: detail_choice.Choices = .{},

    fn deinit(self: *Rig) void {
        self.table.deinit(allocator);
        self.choices.deinit(allocator);
    }

    fn put(self: *Rig, entity: Entity, recorded: []const Recorded) !void {
        try self.table.reach(allocator, entity + 1);
        try self.table.put(allocator, &self.choices, entity, recorded, null);
    }

    fn release(self: *Rig, entity: Entity) void {
        self.table.release(allocator, &self.choices, entity, .absent);
    }

    /// The rows of `entity`, in their order. Caller frees.
    fn rowsOf(self: *const Rig, entity: Entity) ![]u32 {
        var out: std.ArrayList(u32) = .empty;
        var row = self.table.stateOf(entity).first;
        while (row != kept_draws.none) : (row = self.table.rows.items(.next)[row]) try out.append(allocator, row);
        return out.toOwnedSlice(allocator);
    }
};

test "an empty table looks at nothing and arranges nothing" {
    var table = Kept{};
    defer table.deinit(allocator);
    table.look(allocator, &.{ .frustum = null, .depth = .{ 0, 0, 0, 1 } });
    table.beginFrame(false);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arranged = try table.arrange(arena.allocator());
    try expectEqual(0, arranged.ids.len);
    try expectEqual(0, arranged.runs.len);
}

test "eight boxes looked at at once are each where one looked at alone is" {
    var rig = Rig{};
    defer rig.deinit();
    var prng = std.Random.DefaultPrng.init(0x100c);
    const random = prng.random();
    // More than one block of eight, the last one part empty.
    const count = 1003;
    var models: [count]math.Mat = undefined;
    for (&models, 0..) |*model, index| {
        var record = draws(index % 3, .{ 0, 0, 0 });
        model.* = zm.mul(zm.mul(zm.scaling(0.2 + random.float(f32) * 6, 0.2 + random.float(f32) * 6, 0.2 + random.float(f32) * 6), zm.rotationY(random.float(f32) * 6)), zm.translation(random.float(f32) * 120 - 60, random.float(f32) * 30 - 15, random.float(f32) * 120 - 60));
        record.model = model.*;
        record.draw.cast_shadows = index % 4 != 0;
        if (index % 29 == 0) record.bounds = null;
        try rig.put(@intCast(index), &.{record});
    }

    const eye = zm.lookAtRh(.{ 4, 6, 40, 1 }, .{ 0, 0, 0, 1 }, .{ 0, 1, 0, 0 });
    const sun = zm.mul(zm.lookAtRh(.{ 30, 40, 10, 1 }, .{ 0, 0, 0, 1 }, .{ 0, 1, 0, 0 }), zm.orthographicRh(50, 50, 1, 120));
    const view_proj = zm.mul(eye, zm.perspectiveFovRh(1.0, 1.6, 0.1, 90));
    const frustum = culling.Frustum.fromViewProj(view_proj);
    const lamp = zm.mul(zm.lookAtRh(.{ -20, 25, 30, 1 }, .{ 0, 0, 10, 1 }, .{ 0, 1, 0, 0 }), zm.perspectiveFovRh(1.2, 1, 0.1, 70));
    // Every kind of light: with all its casters, and with those whose shadow is seen.
    const sight = culling.Sight.of(view_proj);
    const cascades = [_]culling.Frustum{ .fromViewProj(sun), .fromViewProj(zm.mul(zm.lookAtRh(.{ 30, 40, 10, 1 }, .{ 0, 0, 0, 1 }, .{ 0, 1, 0, 0 }), zm.orthographicRh(12, 12, 1, 120))) };
    const spot = [_]culling.Frustum{.fromViewProj(lamp)};
    const lights = [_]culling.ShadowLight{
        .{ .holds = .{ .boxes = cascades[0..1] } },
        .{ .holds = .{ .boxes = &cascades }, .seen = culling.castersInto(&sight, .{ -sun[0][2], -sun[1][2], -sun[2][2], 0 }, 0.3) },
        .{ .holds = .{ .boxes = &spot }, .seen = culling.castersInto(&sight, .{ -20, 25, 30, 1 }, 0.3) },
        .{ .holds = .{ .ball = .{ .center = .{ -30, 0, 14 }, .radius = 26 } } },
        .{ .holds = .{ .ball = .{ .center = .{ -30, 0, 14 }, .radius = 36 } }, .seen = culling.castersInto(&sight, .{ -30, 0, 14, 1 }, 0.3) },
    };
    const reaches = [_]culling.ShadowReach{ .{}, .{ .lights = lights[0..1] }, .{ .lights = lights[1..2] }, .{ .lights = lights[2..3] }, .{ .lights = lights[3..4] }, .{ .lights = lights[4..] }, .{ .lights = lights[1..] } };
    for (reaches) |reach| {
        rig.table.look(allocator, &.{ .frustum = frustum, .reach = reach, .depth = .{ 0, 0, -1, 40 } });
        var found = std.EnumArray(culling.Visibility, usize).initFill(0);
        for (&models, 0..) |*model, index| {
            const row = rig.table.stateOf(@intCast(index)).first;
            const seen = rig.table.rows.items(.seen)[row];
            const casts = index % 4 != 0;
            const wanted: culling.Visibility = if (index % 29 == 0) .drawn else culling.classify(culling.transformBox(unit, model.*), frustum, casts, reach);
            found.getPtr(wanted).* += 1;
            try expectEqual(wanted == .drawn, seen.drawn);
            try expectEqual(wanted == .shadow_only, seen.shadow);
            try expect(!seen.hidden);
        }
        // It says something: some of each, where there is a shadow to be thrown.
        try expect(found.get(.drawn) > 50 and found.get(.culled) > 50);
        if (reach.lights.len > 0) try expect(found.get(.shadow_only) > 3);
    }
    // Nothing culled: everything is drawn.
    rig.table.look(allocator, &.{ .frustum = null, .depth = .{ 0, 0, -1, 40 } });
    for (0..count) |index| try expect(rig.table.rows.items(.seen)[rig.table.stateOf(@intCast(index)).first].drawn);
}

test "the picks are drawn batch by batch, the nearest batch first, near to far, and at one depth as the world has them" {
    var rig = Rig{};
    defer rig.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng = std.Random.DefaultPrng.init(0xa44a);
    const random = prng.random();
    for (0..20) |round| {
        const batches = 1 + random.uintLessThan(usize, 9);
        const count = random.uintLessThan(usize, 700);
        rig.table.beginFrame(false);
        const Item = struct { id: u32, batch: usize, step: u8 };
        const items = try arena.alloc(Item, count);
        const nearest = try arena.alloc(u8, batches);
        const first = try arena.alloc(usize, batches);
        @memset(nearest, 255);
        @memset(first, std.math.maxInt(usize));
        for (items, 0..) |*item, index| {
            item.* = .{ .id = @intCast(index), .batch = random.uintLessThan(usize, batches), .step = random.uintLessThan(u8, if (round % 2 == 0) 4 else 255) };
            nearest[item.batch] = @min(nearest[item.batch], item.step);
            first[item.batch] = @min(first[item.batch], index);
            // Every draw the frame's own: one of a mesh it had none of yet is another call.
            try rig.table.pickFresh(allocator, item.id, draws(item.batch, .{ 0, 0, 0 }).draw, item.step, 1, null);
        }
        const Order = struct {
            nearest: []const u8,
            first: []const usize,
            fn before(self: @This(), left: Item, right: Item) bool {
                if (left.batch != right.batch) {
                    if (self.nearest[left.batch] != self.nearest[right.batch]) return self.nearest[left.batch] < self.nearest[right.batch];
                    return self.first[left.batch] < self.first[right.batch];
                }
                return left.step < right.step;
            }
        };
        std.mem.sort(Item, items, Order{ .nearest = nearest, .first = first }, Order.before);
        const arranged = try rig.table.arrange(arena);
        try expectEqual(count, arranged.ids.len);
        var at: usize = 0;
        for (arranged.runs) |run| {
            try expect(run.count > 0);
            const known = &rig.table.shown.items[run.shown];
            for (items[at..][0..run.count], arranged.ids[at..][0..run.count]) |item, id| {
                try expectEqual(item.id | kept_draws.fresh_bit, id);
                try expectEqual(buffer(item.batch + 1), known.draw.vertex_buffer);
                try expect(known.nearest <= item.step);
            }
            at += run.count;
            if (at < items.len) try expect(items[at].batch != items[at - 1].batch);
        }
        try expectEqual(count, at);
    }
}

test "a row given back is anybody's, and nobody's twice" {
    var rig = Rig{};
    defer rig.deinit();
    var prng = std.Random.DefaultPrng.init(0xf4ee);
    const random = prng.random();
    // Entities of none to five draws, made, made again larger or smaller, and
    // let go: every row has one owner, and names only its own.
    var counts: [40]usize = @splat(0);
    for (0..2000) |_| {
        const entity = random.uintLessThan(Entity, counts.len);
        const wanted = random.uintLessThan(usize, 6);
        var records: [5]Recorded = undefined;
        for (records[0..wanted], 0..) |*record, index| record.* = draws((entity + index) % 7, .{ @floatFromInt(entity), @floatFromInt(index), 0 });
        if (wanted == 0) rig.release(entity) else try rig.put(entity, records[0..wanted]);
        counts[entity] = wanted;
        var owners: [512]?Entity = @splat(null);
        for (counts, 0..) |count, owner| {
            const rows = try rig.rowsOf(@intCast(owner));
            defer allocator.free(rows);
            try expectEqual(count, rows.len);
            for (rows, 0..) |row, index| {
                try expectEqual(null, owners[row]);
                owners[row] = @intCast(owner);
                try expect(rig.table.rows.items(.flags)[row].used);
                try expectEqual(@as(f32, @floatFromInt(index)), rig.table.rows.items(.instance)[row].model_c3[1]);
            }
        }
        for (owners[0..rig.table.rows.len], rig.table.rows.items(.flags)) |owner, flags| try expectEqual(owner != null, flags.used);
    }
    // And the batches: as many rows each as name it.
    for (0..counts.len) |entity| rig.release(@intCast(entity));
    for (rig.table.batches.items) |batch| try expectEqual(0, batch.rows);
    try expectEqual(rig.table.batches.items.len, rig.table.free_batches.items.len);
    try expectEqual(0, rig.table.batch_places.count());
}

test "a style is held while a row wears it, and its place is the next style's after" {
    var rig = Rig{};
    defer rig.deinit();
    var records: [3]Recorded = undefined;
    for (&records, 0..) |*record, index| {
        record.* = draws(0, .{ 0, 0, 0 });
        var style = gpu_types.StyleParams.none;
        style.kind[0] = if (index < 2) 2 else 3;
        record.wears = .{ .style = style };
    }
    // Two of three wear the same: two styles.
    try rig.put(1, records[0..1]);
    try rig.put(2, records[1..2]);
    try rig.put(3, records[2..3]);
    const number = struct {
        fn of(table: *const Kept, entity: Entity) f32 {
            return table.rows.items(.instance)[table.stateOf(entity).first].flags[3];
        }
    }.of;
    try expectEqual(2, rig.table.styles.items.items.len);
    try expectEqual(number(&rig.table, 1), number(&rig.table, 2));
    try expect(number(&rig.table, 1) != number(&rig.table, 3));
    // 0 is the plain surface's.
    try expect(number(&rig.table, 1) > 0 and number(&rig.table, 3) > 0);
    // Let go by one of the two, it is still the other's.
    rig.release(1);
    try expectEqual(1, rig.table.styles.rows.items[@intFromFloat(number(&rig.table, 2) - 1)]);
    // Made again with what it wore, a row keeps its number.
    const before = number(&rig.table, 3);
    try rig.put(3, records[2..3]);
    try expectEqual(before, number(&rig.table, 3));
    // Let go by all, its place is the next one's.
    rig.release(2);
    records[0].wears.style.kind[0] = 4;
    try rig.put(1, records[0..1]);
    try expectEqual(2, rig.table.styles.items.items.len);
    try expectEqual(4, rig.table.styles.items.items[@intFromFloat(number(&rig.table, 1) - 1)].kind[0]);
}

test "a surface is held while a row has it, and what lies on it while a surface does" {
    var rig = Rig{};
    defer rig.deinit();
    // The same lies on the first two, which are not the same surface, and
    // nothing on the third.
    for ([_]f32{ 0.1, 0.2, 0.3 }, 0..) |depth, index| {
        var record = draws(0, .{ 0, 0, 0 });
        var surface = std.mem.zeroes(surface_pipeline.SurfaceParams);
        surface.depth[0] = depth;
        var wear = std.mem.zeroes(surface_pipeline.WearParams);
        wear.amounts[3] = 0.7;
        record.wears = .{ .surface = .{ .surface = surface, .wear = if (index < 2) wear else null } };
        try rig.put(@intCast(index), &.{record});
    }
    const table = &rig.table;
    try expectEqual(3, table.surfaces.places.count());
    try expectEqual(1, table.wears.places.count());
    for ([_]f32{ 0.1, 0.2, 0.3 }, 0..) |depth, entity| {
        // 0 is the plain surface's.
        const number = table.rows.items(.instance)[table.stateOf(@intCast(entity)).first].flags[3];
        try expect(number > 0);
        const surface = table.surfaces.items.items[@as(usize, @intFromFloat(number)) - 1];
        try expectEqual(depth, surface.depth[0]);
        if (entity < 2) try expectEqual(0.7, table.wears.items.items[@intFromFloat(surface.range[3])].amounts[3]);
    }
    rig.release(0);
    try expectEqual(2, table.surfaces.places.count());
    try expectEqual(1, table.wears.places.count());
    rig.release(1);
    try expectEqual(1, table.surfaces.places.count());
    try expectEqual(0, table.wears.places.count());
    rig.release(2);
    try expectEqual(0, table.surfaces.places.count());
}

test "a row that only slides keeps what it wears by its size; one that grows is made again" {
    var rig = Rig{};
    defer rig.deinit();
    var record = draws(0, .{ 0, 0, 0 });
    record.by_scale = true;
    try rig.put(0, &.{record});
    try expect(try rig.table.move(allocator, 0, zm.translation(3, 4, 5), null));
    try expectEqual([4]f32{ 3, 4, 5, 1 }, rig.table.rows.items(.instance)[rig.table.stateOf(0).first].model_c3);
    try expect(!try rig.table.move(allocator, 0, zm.scaling(2, 2, 2), null));
    // Of a surface with no size to it, both only move it.
    record.by_scale = false;
    try rig.put(0, &.{record});
    try expect(try rig.table.move(allocator, 0, zm.scaling(2, 2, 2), null));
    // And one laid out by where it stands is made again wherever it goes.
    record.by_place = true;
    try rig.put(0, &.{record});
    try expect(!try rig.table.move(allocator, 0, zm.translation(3, 4, 5), null));
}
