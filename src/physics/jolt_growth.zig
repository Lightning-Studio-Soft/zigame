//! **What grows, solid, in Jolt** (docs/PHYSICS.md → "What grows, solid"): the
//! forms of `growth.zig` made once, and any number of things made of them as one
//! shape for one static body.
const std = @import("std");
const zphy = @import("zphysics");
const jolt_glue = @import("jolt_glue.zig");
const growth = @import("growth.zig");
const GroundMesh = @import("jolt_ground_mesh.zig").GroundMesh;

/// The forms, a reference to each, and behind them the models of the project (`Model.form`): null for one that wasn't
/// asked for. A physics world must exist when they are made, and outlive them.
pub const Forms = struct {
    allocator: std.mem.Allocator,
    shapes: std.ArrayList(?*zphy.Shape),
    /// The forms of the models Jolt takes no shape of: it is asked once.
    refused: std.AutoArrayHashMapUnmanaged(usize, void) = .empty,

    pub fn init(allocator: std.mem.Allocator) error{ OutOfMemory, GrowthFailed }!Forms {
        // They outlive whatever the world at work on this thread goes back to.
        const block = zphy.memory_block;
        zphy.memory_block = null;
        defer zphy.memory_block = block;
        var self: Forms = .{ .allocator = allocator, .shapes = try .initCapacity(allocator, growth.form_count) };
        errdefer self.deinit();
        for (std.enums.values(growth.Form)) |form| self.shapes.appendAssumeCapacity(try shapeOf(allocator, form));
        return self;
    }

    pub fn deinit(self: *Forms) void {
        for (self.shapes.items) |given| if (given) |shape| shape.release();
        self.shapes.deinit(self.allocator);
        self.refused.deinit(self.allocator);
        self.* = undefined;
    }

    /// Have the shape of `model`, once for all the copies of it. Before any thread builds with it.
    /// Whether Jolt has just refused it: no copy of it is solid then, and it is not asked again.
    pub fn hold(self: *Forms, model: *const growth.Model) error{OutOfMemory}!bool {
        const index = @backingInt(model.form);
        if (self.has(model) or self.refused.contains(index)) return false;
        const block = zphy.memory_block;
        zphy.memory_block = null;
        defer zphy.memory_block = block;
        if (index >= self.shapes.items.len) try self.shapes.appendNTimes(self.allocator, null, index + 1 - self.shapes.items.len);
        const mesh = GroundMesh.build([3]f32, model.corners, model.triangles, null) catch {
            try self.refused.put(self.allocator, index, {});
            return true;
        };
        self.shapes.items[index] = mesh.shape;
        return false;
    }

    /// Whether copies of `model` can be built: `hold` was asked, and Jolt took it.
    pub fn has(self: *const Forms, model: *const growth.Model) bool {
        const index = @backingInt(model.form);
        return index < self.shapes.items.len and self.shapes.items[index] != null;
    }

    /// `things` as one shape, in the space of the body it will be. On any thread.
    pub fn build(self: *const Forms, things: []const growth.Thing) error{GrowthFailed}!GroundMesh {
        const block = zphy.memory_block;
        zphy.memory_block = null;
        defer zphy.memory_block = block;
        const shape = jolt_glue.JPC_ZG_Growth_Create(@ptrCast(self.shapes.items.ptr), @intCast(self.shapes.items.len), things.ptr, @intCast(things.len));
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
            _ => return error.GrowthFailed,
        };
        defer settings.release();
        return settings.createShape() catch error.GrowthFailed;
    }
};
