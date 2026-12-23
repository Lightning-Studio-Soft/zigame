//! **A trial of the crowds** (`Crowds.beginTrial`): a chunk of the agent's Lua
//! may fail, and each crowd is then the one it was, with its units, its clock
//! and where a script sent it (`ops/lua_take_back.zig`).
//!
//! What comes back is the table, not what the world would make of it now. The
//! table follows the world in a step, and a paused game has none: it may still
//! hold a crowd that an earlier chunk took out of the world, moved or gave
//! another size, and lack one that was added. Each of those waits for the next
//! step, as it would have without the chunk that failed.
const std = @import("std");
const simulation = @import("simulation.zig");
const system = @import("system.zig");

const Allocator = std.mem.Allocator;
const Instance = system.Instance;

/// The crowds there were when a trial began.
pub const Trial = struct {
    /// In the order they step, strike and report in.
    crowds: []Was,
    /// A `sync` ran since, and laid the walls and the ground of its world
    /// around them.
    synced: bool = false,

    /// One crowd as it was.
    pub const Was = struct {
        instance: *Instance,
        units: []u8 = &.{},
        accumulator: f32,
        ticks: u64,
        manual_target: ?[2]f32,
        dirty_target: bool,

        /// Give the crowd its units, its clock and its target again.
        pub fn putBack(self: *const Was) simulation.Simulation.RestoreError!void {
            const instance = self.instance;
            instance.accumulator = self.accumulator;
            instance.ticks = self.ticks;
            instance.manual_target = self.manual_target;
            instance.dirty_target = self.dirty_target;
            try instance.sim.restore(self.units);
        }
    };

    /// Remember `instances`, each of which may come back from here on
    /// (`Instance.before_trial`).
    pub fn begin(allocator: Allocator, instances: []const *Instance) error{OutOfMemory}!Trial {
        const self: Trial = .{ .crowds = try allocator.alloc(Was, instances.len) };
        for (self.crowds, instances) |*was, instance| was.* = .{
            .instance = instance,
            .accumulator = instance.accumulator,
            .ticks = instance.ticks,
            .manual_target = instance.manual_target,
            .dirty_target = instance.dirty_target,
        };
        errdefer self.deinit(allocator);
        for (self.crowds) |*was| was.units = try was.instance.sim.serialize(allocator);
        for (instances) |instance| instance.before_trial = true;
        return self;
    }

    /// Free what was remembered.
    pub fn deinit(self: *const Trial, allocator: Allocator) void {
        for (self.crowds) |*was| allocator.free(was.units);
        allocator.free(self.crowds);
    }
};
