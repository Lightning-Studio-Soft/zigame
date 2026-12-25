//! **Every emitter of one effect, stepped on the processor**: what
//! `System.catchUp` does for the few that need it, for all of them. The tests
//! hold the graphics card against it.
const std = @import("std");
const definition_mod = @import("definition.zig");
const params = @import("params.zig");
const sim = @import("sim.zig");
const instance_mod = @import("instance.zig");

const Allocator = std.mem.Allocator;
const Instance = instance_mod.Instance;

pub const WholeRun = struct {
    allocator: Allocator,
    particles: [definition_mod.max_parts][]params.Particle = @splat(&.{}),
    /// The step they are at.
    step: u32 = 0,

    pub fn init(allocator: Allocator, instance: *const Instance) error{OutOfMemory}!WholeRun {
        var out: WholeRun = .{ .allocator = allocator };
        errdefer out.deinit();
        for (instance.variant.compiled.emitters, 0..) |_, index| {
            out.particles[index] = try allocator.alloc(params.Particle, instance.emitters[index].places);
            @memset(out.particles[index], .{});
        }
        return out;
    }

    pub fn deinit(self: *WholeRun) void {
        for (&self.particles) |*held| {
            self.allocator.free(held.*);
            held.* = &.{};
        }
    }

    /// Run the steps from the one it is at, or the oldest that is known, up
    /// to where `instance` is.
    pub fn catchUp(self: *WholeRun, instance: *const Instance) void {
        self.step = @max(self.step, instance.oldestStep());
        while (self.step < instance.steps) : (self.step += 1) {
            for (instance.variant.compiled.order) |index| self.one(instance, index, &instance.stepOf(index, self.step));
        }
    }

    /// One step of one emitter.
    pub fn one(self: *WholeRun, instance: *const Instance, index: usize, step: *const params.Step) void {
        const compiled = &instance.variant.compiled.emitters[index];
        const own = instance.emitterOf(index);
        sim.run(&.{
            .emitter = &own,
            .table = &compiled.table,
            .step = step,
            .parent = if (compiled.parent) |above| self.particles[above] else &.{},
        }, self.particles[index]);
    }
};
