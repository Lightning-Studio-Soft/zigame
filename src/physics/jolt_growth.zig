//! **What grows, solid, in Jolt** (docs/PHYSICS.md → "What grows, solid"): the
//! forms of `growth.zig` made once, and any number of things made of them as one
//! shape for one static body.
const std = @import("std");
const zphy = @import("zphysics");
const jolt_glue = @import("jolt_glue.zig");
const growth = @import("growth.zig");
const GroundMesh = @import("jolt_ground_mesh.zig").GroundMesh;

/// The forms, a reference to each. A physics world must exist when they are made,
/// and outlive them.
pub const Forms = struct {
    shapes: [growth.form_count]*zphy.Shape,

    pub fn init(allocator: std.mem.Allocator) error{ OutOfMemory, GrowthFailed }!Forms {
        // They outlive whatever the world at work on this thread goes back to.
        const block = zphy.memory_block;
        zphy.memory_block = null;
        defer zphy.memory_block = block;
        var self: Forms = undefined;
        var made: usize = 0;
        errdefer for (self.shapes[0..made]) |shape| shape.release();
        for (&self.shapes, std.enums.values(growth.Form)) |*shape, form| {
            shape.* = try shapeOf(allocator, form);
            made += 1;
        }
        return self;
    }

    pub fn deinit(self: *Forms) void {
        for (self.shapes) |shape| shape.release();
        self.* = undefined;
    }

    /// `things` as one shape, in the space of the body it will be. On any thread.
    pub fn build(self: *const Forms, things: []const growth.Thing) error{GrowthFailed}!GroundMesh {
        const block = zphy.memory_block;
        zphy.memory_block = null;
        defer zphy.memory_block = block;
        const shape = jolt_glue.JPC_ZG_Growth_Create(@ptrCast(&self.shapes), self.shapes.len, things.ptr, @intCast(things.len));
        return .{ .shape = @ptrCast(shape orelse return error.GrowthFailed), .grown = true };
    }

    fn shapeOf(allocator: std.mem.Allocator, form: growth.Form) error{ OutOfMemory, GrowthFailed }!*zphy.Shape {
        const half = 0.5;
        const settings = switch (form) {
            .box, .sheet => (zphy.BoxShapeSettings.create(.{ half, half, half }) catch return error.GrowthFailed).asShapeSettings(),
            .ball => (zphy.SphereShapeSettings.create(half) catch return error.GrowthFailed).asShapeSettings(),
            .post => (zphy.CylinderShapeSettings.create(half, half) catch return error.GrowthFailed).asShapeSettings(),
            .pebble, .boulder, .drum, .cone, .ring => {
                const solid = (try growth.solidOf(allocator, form)).?;
                defer solid.deinit(allocator);
                if (solid.triangles.len > 0) {
                    const mesh = GroundMesh.build([3]f32, solid.corners, solid.triangles, null) catch return error.GrowthFailed;
                    return mesh.shape;
                }
                const hull = zphy.ConvexHullShapeSettings.create(solid.corners.ptr, @intCast(solid.corners.len), @sizeOf([3]f32)) catch return error.GrowthFailed;
                defer hull.asShapeSettings().release();
                return hull.asShapeSettings().createShape() catch error.GrowthFailed;
            },
        };
        defer settings.release();
        return settings.createShape() catch error.GrowthFailed;
    }
};
