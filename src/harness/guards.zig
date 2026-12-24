//! Guards: the three ways a run goes wrong that no assertion catches, turned
//! into events instead of silence (docs/TESTING.md → "Guards").
//!
//! 1. **A runaway script.** Already handled by the Lua instruction hook
//!    (`scripting/runtime.zig`, `Options.instruction_limit`): an infinite loop
//!    becomes a normal script error inside the enclosing pcall. This file's job
//!    is only to make sure that error reaches the event trace, which
//!    `ops.Session` does when it drains the runtime's failures.
//! 2. **A NaN or infinity in the world.** One bad divide turns a position into
//!    NaN, the renderer draws nothing, physics goes quiet, and every later
//!    assertion fails for the wrong reason. `scanWorld` walks every float field
//!    of every registered component and names the first offender: entity,
//!    component, field.
//! 3. **A headless run that never ends.** `Watchdog` is a wall-clock budget for
//!    a `zigame test` / `zigame run --replay` process, so CI reports "the
//!    platformer test hung after 30 s" instead of timing out with no output.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const component_meta = @import("../ecs/component_meta.zig");
const component_registry = @import("../ecs/component_registry.zig");
const field_access = @import("../ecs/field_access.zig");
const sparse_set = @import("../ecs/sparse_set.zig");

const World = world_mod.World;
const ComponentRegistry = component_registry.ComponentRegistry;
const FieldDescriptor = component_meta.FieldDescriptor;
const Entity = sparse_set.Entity;

/// What a scan found: the first non-finite value, with everything needed to
/// name it in one sentence.
pub const NonFinite = struct {
    entity: Entity,
    entity_name: []const u8,
    component: []const u8,
    field: []const u8,
    /// Which lane of a vector field, or 0 for a scalar.
    lane: u8 = 0,
    /// True for ±inf, false for NaN.
    infinite: bool,

    /// One line for the event detail and the log.
    pub fn describe(self: NonFinite, buffer: []u8) []const u8 {
        return std.fmt.bufPrint(buffer, "{s}.{s}{s} is {s}", .{
            self.component,
            self.field,
            laneSuffix(self.lane),
            if (self.infinite) "infinite" else "not a number",
        }) catch "a value is not finite";
    }
};

fn laneSuffix(lane: u8) []const u8 {
    return switch (lane) {
        0 => "",
        1 => ".y",
        2 => ".z",
        3 => ".w",
        else => "",
    };
}

/// Walk the world for the first non-finite float: the lowest entity id that
/// holds one, and of its components the first in registry order. Returns null
/// when everything is finite. Cheap enough to run every frame in a test, and
/// the Session runs it on a stride outside tests.
///
/// It sweeps each component store's dense array once — a lookup per kind of
/// component, a read per component that exists. It used to ask every entity
/// for every registered kind, a hash lookup each: 94,000 lookups for 1,000
/// sprites, every 30 frames (2026-12-08).
pub fn scanWorld(world: *const World, registry: *const ComponentRegistry) ?NonFinite {
    return scanWorldCounted(world, registry, null);
}

/// What one scan cost: the store lookups it made and the components it read
/// (a test holds the scan to them).
pub const ScanCost = struct {
    lookups: usize = 0,
    components: usize = 0,
};

/// `scanWorld`, adding what it cost to `cost`.
pub fn scanWorldCounted(world: *const World, registry: *const ComponentRegistry, cost: ?*ScanCost) ?NonFinite {
    var best: ?struct { entity: Entity, meta: *const component_meta.ComponentMeta, hit: FieldHit } = null;
    // Registry order, so the first hit kept for an entity is its first
    // component in that order; a later kind replaces it only for a lower id.
    for (registry.allMetas()) |*meta| {
        if (!hasFloats(meta.fields)) continue;
        if (cost) |sum| sum.lookups += 1;
        const store = world.getStore(meta.type_id) orelse continue;
        for (store.entities(), 0..) |entity, index| {
            if (best) |kept| if (entity >= kept.entity) continue;
            if (cost) |sum| sum.components += 1;
            const found = scanComponent(store.dataAt(index), meta.fields) orelse continue;
            best = .{ .entity = entity, .meta = meta, .hit = found };
        }
    }
    const kept = best orelse return null;
    return .{
        .entity = kept.entity,
        .entity_name = world.getName(kept.entity) orelse "",
        .component = kept.meta.name,
        .field = kept.hit.field,
        .lane = kept.hit.lane,
        .infinite = kept.hit.infinite,
    };
}

/// Whether `scanComponent` has anything to read in these fields.
fn hasFloats(fields: []const FieldDescriptor) bool {
    for (fields) |*descriptor| switch (descriptor.field_type) {
        .float, .vec2, .vec3, .vec4, .color => return true,
        else => {},
    };
    return false;
}

const FieldHit = struct { field: []const u8, lane: u8, infinite: bool };

fn scanComponent(ptr: [*]const u8, fields: []const FieldDescriptor) ?FieldHit {
    for (fields) |*descriptor| {
        switch (descriptor.field_type) {
            .float => {
                const value = field_access.readFloat(ptr, descriptor);
                if (!std.math.isFinite(value)) {
                    return .{ .field = descriptor.name, .lane = 0, .infinite = !std.math.isNan(value) };
                }
            },
            .vec2, .vec3, .vec4, .color => {
                const lanes = field_access.readLanes(ptr, descriptor);
                for (lanes[0..descriptor.field_type.lanes()], 0..) |lane_value, lane| {
                    if (std.math.isFinite(lane_value)) continue;
                    return .{
                        .field = descriptor.name,
                        .lane = @intCast(lane),
                        .infinite = !std.math.isNan(lane_value),
                    };
                }
            },
            else => {},
        }
    }
    return null;
}

/// A wall-clock budget for a headless run. Nothing here kills a process — the
/// caller decides what "expired" means — but every long-running harness entry
/// point checks one, so a hang is reported rather than waited out.
pub const Watchdog = struct {
    io: std.Io,
    /// Nanoseconds allowed; 0 disables the watchdog.
    budget_ns: u64,
    started_ns: i96,
    /// Of the time since `start`, what was not the run's own: it uses up no budget.
    excused_ns: u64 = 0,

    /// The default a `zigame test` case gets before it is called a hang: five
    /// times as long in a Debug build on macOS, whose allocator records every
    /// stack trace through DWARF (`bench.slow_allocator_build`): Knockabout's
    /// play test outran 60 s in the M5's Debug test build (2026-11-11).
    pub const default_seconds: f64 = if (@import("bench.zig").slow_allocator_build) 300 else 60;

    pub fn start(io: std.Io, seconds: f64) Watchdog {
        const budget: u64 = if (seconds <= 0) 0 else @intFromFloat(seconds * 1_000_000_000.0);
        return .{ .io = io, .budget_ns = budget, .started_ns = nowNs(io) };
    }

    /// Nanoseconds since `start`.
    pub fn elapsedNs(self: *const Watchdog) u64 {
        const delta = nowNs(self.io) - self.started_ns;
        if (delta <= 0) return 0;
        return @intCast(delta);
    }

    pub fn elapsedSeconds(self: *const Watchdog) f64 {
        return @as(f64, @floatFromInt(self.elapsedNs())) / 1_000_000_000.0;
    }

    /// True once the budget is gone (always false when the budget is 0).
    pub fn expired(self: *const Watchdog) bool {
        if (self.budget_ns == 0) return false;
        return self.elapsedNs() -| self.excused_ns >= self.budget_ns;
    }

    fn nowNs(io: std.Io) i96 {
        return std.Io.Timestamp.now(io, .awake).nanoseconds;
    }
};

test {
    _ = @import("guards_tests.zig");
}
