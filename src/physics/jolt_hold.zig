//! **What bodies stand on outside the memory that goes back** (docs/PHYSICS.md
//! → "Going back a few ticks"). A Jolt world that can go back has everything
//! in one block, save the shapes made from files, height maps and the noise of
//! a `Terrain`: they are large, they never change, and copying them every tick
//! would be most of a save.
//!
//! Such a shape counts who refers to it. The bodies that do come and go with
//! the block, and putting the block back does not count for them, so the count
//! is worth nothing here: a `Hold` gives each shape more references than any
//! number of bodies could give back, and the true number once the block is
//! gone: at the first reset after the match.
//!
//! Ground that comes and goes with what moves on it (`JoltWorld.setGroundMesh`)
//! would pile up like that. Its shapes count true: a save keeps those that
//! bodies stand on in it, for as long as there is that save, and `goBack` has
//! the bodies that go and those that come tell their shapes.
const std = @import("std");
const zphy = @import("zphysics");
const jolt_glue = @import("jolt_glue.zig");

const Allocator = std.mem.Allocator;

/// Who has a reference to a held shape besides the block and the hold.
pub const Owner = enum {
    /// Nobody: it was made for one body.
    none,
    /// The settings it was made from, kept in a cache (`BuiltShapes`).
    settings,
    /// A `HeightField`, which says on the shape itself when it is done with it.
    field,
};

/// What a `HeightField` writes on its shape as it lets go of it.
pub const given_up: u64 = 0x601D_0FF0;

/// Half of what a count of references can say: as far from none as from too many.
pub const plenty: u32 = 1 << 31;

pub const Hold = struct {
    /// Outlives the block.
    allocator: Allocator,
    shapes: std.AutoArrayHashMapUnmanaged(*zphy.Shape, Owner) = .empty,
    /// Settings whose file changed since: a body that is put back may still
    /// stand on the shape they made.
    retired: std.ArrayList(*zphy.ShapeSettings) = .empty,
    /// In how many saves something stands on each of the shapes that count true.
    pieces: std.AutoArrayHashMapUnmanaged(*zphy.Shape, u32) = .empty,
    /// Nobody goes back any more (`PhysicsWorld.stopRewinding`): a shape made
    /// from here on goes with its last body, as in any other world.
    over: bool = false,

    /// Keep `shape` until the block is gone. Once for each shape; again does nothing.
    pub fn keep(self: *Hold, shape: *zphy.Shape, owner: Owner) error{OutOfMemory}!void {
        if (self.over) return;
        const slot = try self.shapes.getOrPut(self.allocator, shape);
        if (slot.found_existing) return;
        slot.value_ptr.* = owner;
        jolt_glue.JPC_ZG_Shape_SetRefCount(shape, plenty);
    }

    /// One more save has a body on `shape`.
    pub fn keepPiece(self: *Hold, shape: *zphy.Shape) error{OutOfMemory}!void {
        const slot = try self.pieces.getOrPut(self.allocator, shape);
        if (!slot.found_existing) {
            slot.value_ptr.* = 0;
            shape.addRef();
        }
        slot.value_ptr.* += 1;
    }

    /// One of those saves is no more.
    pub fn letPieceGo(self: *Hold, shape: *zphy.Shape) void {
        const saves = self.pieces.getPtr(shape) orelse return;
        saves.* -= 1;
        if (saves.* > 0) return;
        _ = self.pieces.swapRemove(shape);
        shape.release();
    }

    /// Settings a cache drops: kept until the block is gone.
    pub fn retire(self: *Hold, settings: *zphy.ShapeSettings) void {
        // Without room for it, it is never freed: better than a body on
        // nothing.
        self.retired.append(self.allocator, settings) catch {};
    }

    /// The block went back: whatever was counted since is not so.
    pub fn level(self: *Hold) void {
        for (self.shapes.keys()) |shape| jolt_glue.JPC_ZG_Shape_SetRefCount(shape, plenty);
    }

    /// The block is gone: every shape has the references that are left, and
    /// goes when there are none.
    pub fn deinit(self: *Hold) void {
        for (self.shapes.keys(), self.shapes.values()) |shape, owner| {
            const owned = switch (owner) {
                .none => false,
                .settings => true,
                .field => shape.getUserData() != given_up,
            };
            jolt_glue.JPC_ZG_Shape_SetRefCount(shape, if (owned) 2 else 1);
            shape.release();
        }
        self.shapes.deinit(self.allocator);
        for (self.pieces.keys()) |shape| shape.release();
        self.pieces.deinit(self.allocator);
        for (self.retired.items) |settings| settings.release();
        self.retired.deinit(self.allocator);
    }
};
