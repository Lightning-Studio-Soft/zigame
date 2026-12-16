//! Fuzz target: the crowds a saved game carries (`crowds` in `save/save.zig`,
//! base64) and a peer's state snapshot holds (`net/state_snapshot.zig`): the
//! binary blob `Crowds.restore` -> `Simulation.restore` -> `Units.read`
//! reads. What restores is stepped once (where a wrapped counter or a stray
//! slot crashed), saved, restored into a fresh copy and saved again: the same
//! bytes. A refused blob leaves every crowd exactly as it was.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const components = @import("../../components/mod.zig");
const crowd_system = @import("../../crowd/system.zig");
const world_mod = @import("../../ecs/world.zig");
const vec = @import("../../math/vec.zig");
const Transform = @import("../../math/transform.zig").Transform;
const blocking_io = @import("../../util/blocking_io.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;
const World = world_mod.World;
const Crowds = crowd_system.Crowds;

/// `Crowds.serialize`'s bytes (`crowd/system.zig`): a saved game's and a
/// state snapshot's crowds.
pub const target = Target{
    .name = "crowd_state",
    .format = .binary,
    .run = runCrowdState,
    .dictionary = &.{
        "ZGCS",             "ZGCR",             "\x01\x00\x00\x00", "\x02\x00\x00\x00",
        "\xff\xff\xff\xff", "\x00\x00\x80\x7f", "\x00\x00\xc0\x7f", "\x00\x00\x80\xff",
        "\x2c\x01\x00\x00", "\x28\x00\x00\x00", "\x00\x00\x10\x00", "\xff\x0f",
    },
};

/// A world with two crowds of 300 slots and 40 units each, the scene every
/// seed under `tests/fuzz/crowd_state/` was saved from.
pub const Scene = struct {
    world: World,
    crowds: Crowds,

    pub fn init(allocator: Allocator) !Scene {
        var self = Scene{ .world = World.init(allocator), .crowds = Crowds.init(allocator, blocking_io.io()) };
        errdefer self.deinit();
        self.crowds.threads = 1;
        for (0..2) |index| {
            const crowd = try self.world.createNamedEntity("Swarm");
            try self.world.setComponent(crowd, Transform, .{ .position = vec.vec3(@as(f32, @floatFromInt(index)) * 50, 0, 0) });
            try self.world.setComponent(crowd, components.Crowd, .{ .capacity = 300, .spawn_at_start = 40, .spawn_radius = 3, .region_size = 40, .cell_size = 1, .speed = 3, .radius = 0.3 });
        }
        try self.crowds.sync(&self.world);
        return self;
    }

    pub fn deinit(self: *Scene) void {
        self.crowds.deinit();
        self.world.deinit();
    }
};

fn runCrowdState(allocator: Allocator, input: []const u8) anyerror!void {
    var scene = try Scene.init(allocator);
    defer scene.deinit();
    const before = try scene.crowds.serialize(allocator);
    defer allocator.free(before);
    scene.crowds.restore(input) catch |err| {
        if (err == error.OutOfMemory) return err;
        // Refused: not one crowd moved.
        const after = try scene.crowds.serialize(allocator);
        defer allocator.free(after);
        if (!std.mem.eql(u8, before, after)) return common.oracle("crowd_state: a refused blob changed the crowds", before, after);
        return err;
    };
    // The step after a load, with every counter as the blob left it.
    try scene.crowds.tick(&scene.world, 1.0 / 30.0);

    // What the engine saves after that, it restores to the same bytes.
    const first = try scene.crowds.serialize(allocator);
    defer allocator.free(first);
    var fresh = try Scene.init(allocator);
    defer fresh.deinit();
    fresh.crowds.restore(first) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("crowd_state: the engine does not restore the crowds it saved", first, err);
    };
    const second = try fresh.crowds.serialize(allocator);
    defer allocator.free(second);
    if (!std.mem.eql(u8, first, second)) return common.oracle("crowd_state: saving after restoring wrote different bytes", first, second);
}
