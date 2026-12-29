//! The copies of a solid `ModelScatter`, as a tile meets them (docs/NAVIGATION.md → "What counts as ground"): the
//! triangles physics has of the model, once for all of them, wherever the file puts one. Which of them have a body at
//! the moment follows from what moves near them (`ops/solid_growth_ops.zig`), and is never asked here.
const std = @import("std");
const places = @import("../assets/places.zig");
const growth = @import("../physics/growth.zig");
const growth_ground = @import("growth_ground.zig");
const mesh_index = @import("mesh_index.zig");
const shapes_mod = @import("shapes.zig");
const voxels = @import("voxels.zig");

const Allocator = std.mem.Allocator;
const Shape = shapes_mod.Shape;
const Placement = shapes_mod.Placement;
const Bounds = shapes_mod.Bounds;

/// Borrowed from whoever read the files.
pub const Copies = struct {
    grid: *const places.Grid,
    model: *const growth.Model,
    index: *const mesh_index.MeshIndex,
    /// How many times its own size the entity is along x, y and z.
    stretch: [3]f32,
    /// How far one reaches from where it was put, in metres.
    overhang: f32,
    /// Another when any of this is.
    signature: u64,
};

pub const CopiesGround = struct {
    copies: Copies,
    /// The entity's own space in the level, without its size.
    stands: Placement,
    bounds: Bounds,

    /// `placement` has the entity's own space in the level, its size with it.
    pub fn init(copies: Copies, placement: Placement) CopiesGround {
        var own: Bounds = .empty;
        for (copies.grid.cells) |cell| {
            const x = @as(f32, @floatFromInt(cell.x)) * places.side;
            const z = @as(f32, @floatFromInt(cell.z)) * places.side;
            const low, const high = copies.grid.heightsOf(cell) orelse continue;
            own.add(.{ x, low, z });
            own.add(.{ x + places.side, high, z + places.side });
        }
        var bounds = placement.boundsOf(&own);
        for (&bounds.min, &bounds.max) |*low, *high| {
            low.* -= copies.overhang;
            high.* += copies.overhang;
        }
        return .{ .copies = copies, .stands = growth_ground.withoutSize(&placement, copies.stretch), .bounds = bounds };
    }

    /// The shape that cuts this ground. It holds a pointer to `self`.
    pub fn shape(self: *const CopiesGround) Shape {
        return .{ .bounds = self.bounds, .form = .{ .maker = .{ .context = self, .emit = emit } } };
    }

    fn emit(context: *const anyopaque, scratch: Allocator, rasterizer: *voxels.Rasterizer, area: u8) Allocator.Error!void {
        const self: *const CopiesGround = @ptrCast(@alignCast(context));
        const copies = &self.copies;
        const limits = rasterizer.grid.bounds();
        const grid: Bounds = .{ .min = .{ limits[0], self.bounds.min[1], limits[1] }, .max = .{ limits[2], self.bounds.max[1], limits[3] } };
        var inside = grid;
        for ([_]usize{ 0, 2 }) |axis| {
            inside.min[axis] -= copies.overhang;
            inside.max[axis] += copies.overhang;
        }
        const near = self.stands.ownBounds(&inside) orelse return;
        const kind: growth.Kind = .ofCopies(copies.model);
        // The file counts before the entity's size.
        for (copies.grid.columns(near.min[0] / copies.stretch[0], near.max[0] / copies.stretch[0])) |cell| {
            const from = @as(f32, @floatFromInt(cell.z)) * places.side;
            if (from > near.max[2] / copies.stretch[2] or from + places.side < near.min[2] / copies.stretch[2]) continue;
            for (copies.grid.inCell(cell)) |*place| {
                if (places.isFar(place.position)) continue;
                var size: growth.Bounds = .{};
                const thing = kind.thingAt(place, copies.stretch, .{ 0, 0, 0 }, &size) orelse continue;
                var one: Shape = .ofSurface(copies.index, growth_ground.placementOf(&thing, &self.stands));
                one.area = area;
                if (one.bounds.touches(&grid)) try one.emit(scratch, rasterizer);
            }
        }
    }
};
