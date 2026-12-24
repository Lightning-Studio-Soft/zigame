//! **The ground of a landscape where volumes are set into it** (docs/PROCGEN.md →
//! "A volume set into a height map"): what its height map alone cannot say. The
//! topmost ground at a place, for a script or a crowd that asks how high it is
//! there; and whether the map's own ground still stands, for what grows on it.
//!
//! A pure reading of the map and the edits: the same on every machine, whatever has
//! been built of the ground so far.
const std = @import("std");
const edits_mod = @import("edits.zig");
const registry_mod = @import("registry.zig");
const height_map = @import("../terrain/height_map.zig");
const scatter = @import("../terrain/scatter.zig");
const Changes = @import("chunk_world.zig").Changes;

const Edit = edits_mod.Edit;
const Entity = registry_mod.Entity;
const Instance = registry_mod.Instance;
const Registry = registry_mod.Registry;

/// Metres the map's surface may have been scraped where its own ground still
/// stands: where its turf is still drawn (`shaders/height_ground.wgsl`).
const scraped: f32 = 0.06;
/// Metres under and over the surface that are looked at as well: ground with a hole
/// right below it, or something heaped on it, is not as it was.
const beside: f32 = 0.3;
/// Edits a question about one place keeps apart. With more there it reads the
/// whole log.
const most_near = 256;

/// A place in the space of the volume that is the ground there.
pub const Spot = struct { instance: *Instance, x: f32, z: f32 };

/// The volume that is the ground of `terrain` at a place, `across` and `down` its
/// map from 0 to 1, or null where the map is.
pub fn spotAt(registry: *const Registry, terrain: Entity, across: f32, down: f32) ?Spot {
    var found: ?Spot = null;
    var instances = registry.iterator();
    while (instances.next()) |entry| {
        const instance = entry.*;
        const window = instance.window orelse continue;
        if (instance.terrain != terrain) continue;
        const at = window.placeOf(.{ across, down });
        if (!window.covers(at[0], at[1])) continue;
        // Where two of them meet it is always the same one that answers.
        if (found) |other| if (other.instance.entity < instance.entity) continue;
        found = .{ .instance = instance, .x = at[0], .z = at[1] };
    }
    return found;
}

/// The topmost ground at a spot, in the volume's space.
pub const Top = struct {
    height: f32,
    normal: [3]f32,
    /// It is the map's own, as it was before anybody dug.
    own: bool,
};

pub fn topAt(spot: Spot) Top {
    const instance = spot.instance;
    const window = instance.window.?;
    const cell = instance.world.cellSize(0);
    var held: [most_near]Edit = undefined;
    const edits = near(instance, .{ spot.x, spot.z }, &held);
    const ground = window.heightAt(spot.x, spot.z);
    if (edits.len == 0 and !carved(instance)) return .{ .height = ground, .normal = window.normalAt(spot.x, spot.z), .own = true };

    // From over the highest thing heaped here down to the first solid.
    var top = ground;
    for (edits) |edit| if (edit.op != .dig) {
        top = @max(top, edit.bounds(cell).max[1]);
    };
    const step = cell * 0.5;
    var air = @min(top + step, window.top);
    while (air > ground + scraped) {
        const next = @max(air - step, ground + scraped);
        if (densityAt(instance, edits, spot, next) <= 0) return surfaceBetween(instance, edits, spot, air, next);
        air = next;
    }
    // Not where only a skin of it is left, over a hollow that touches it from below.
    if (@abs(densityAt(instance, edits, spot, ground)) <= scraped and densityAt(instance, edits, spot, ground - scraped) <= 0) {
        return .{ .height = ground, .normal = window.normalAt(spot.x, spot.z), .own = isOwn(instance, edits, spot) };
    }
    air = ground;
    while (air > window.base[1]) {
        const next = air - step;
        if (densityAt(instance, edits, spot, next) <= 0) return surfaceBetween(instance, edits, spot, air, next);
        air = next;
    }
    return .{ .height = window.base[1], .normal = .{ 0, 1, 0 }, .own = false };
}

/// The surface between a height in the air and one in the ground.
fn surfaceBetween(instance: *const Instance, edits: []const Edit, spot: Spot, high: f32, low: f32) Top {
    var air = high;
    var rock = low;
    for (0..12) |_| {
        const middle = (air + rock) * 0.5;
        if (densityAt(instance, edits, spot, middle) > 0) air = middle else rock = middle;
    }
    const reach = @max(instance.world.cellSize(0) * 0.5, 0.05);
    var normal: [3]f32 = undefined;
    var long: f32 = 0;
    for (&normal, 0..) |*lane, axis| {
        var ahead = [3]f32{ spot.x, air, spot.z };
        var behind = ahead;
        ahead[axis] += reach;
        behind[axis] -= reach;
        const field = &instance.world.field;
        lane.* = field.density(ahead, edits, instance.world.cellSize(0)) - field.density(behind, edits, instance.world.cellSize(0));
        long += lane.* * lane.*;
    }
    if (!(long > 1e-12)) return .{ .height = air, .normal = .{ 0, 1, 0 }, .own = false };
    for (&normal) |*lane| lane.* /= @sqrt(long);
    return .{ .height = air, .normal = normal, .own = false };
}

fn densityAt(instance: *const Instance, edits: []const Edit, spot: Spot, height: f32) f32 {
    return instance.world.field.density(.{ spot.x, height, spot.z }, edits, instance.world.cellSize(0));
}

/// Whether its graph digs caves of its own.
fn carved(instance: *const Instance) bool {
    return instance.graph.caveDepth() > 0;
}

/// The edits that can change the ground over or under a point, in the log's order.
fn near(instance: *const Instance, at: [2]f32, held: *[most_near]Edit) []const Edit {
    const log = instance.world.edits.slice();
    const listed = instance.world.edit_squares.over(log.len, at);
    var count: usize = 0;
    for (0..if (listed) |numbers| numbers.len else log.len) |index| {
        const edit = &log[if (listed) |numbers| numbers[index] else index];
        if (!reaches(edit.*, instance, .{ at, at })) continue;
        if (count == held.len) return log;
        held[count] = edit.*;
        count += 1;
    }
    return held[0..count];
}

/// Whether an edit can change the ground over or under a square from its low corner
/// to its high one.
fn reaches(edit: Edit, instance: *const Instance, square: [2][2]f32) bool {
    const box = edit.bounds(instance.world.edit_squares.reach);
    return box.min[0] <= square[1][0] and box.max[0] >= square[0][0] and box.min[2] <= square[1][1] and box.max[2] >= square[0][1];
}

/// Whether the map's own ground still stands at a spot.
fn isOwn(instance: *const Instance, edits: []const Edit, spot: Spot) bool {
    const ground = instance.window.?.heightAt(spot.x, spot.z);
    return @abs(densityAt(instance, edits, spot, ground)) <= scraped and
        densityAt(instance, edits, spot, ground + beside) > 0 and
        densityAt(instance, edits, spot, ground - beside) < 0;
}

/// Takes from `placed`, what grows on `terrain`, all that stood on ground that was
/// dug, filled or carved since. The rest keep their order.
pub fn keepRooted(allocator: std.mem.Allocator, registry: *const Registry, terrain: Entity, scale: height_map.Scale, placed: *std.ArrayList(scatter.Placed)) error{OutOfMemory}!void {
    if (registry.count() == 0 or placed.items.len == 0) return;
    var square = [2][2]f32{ @splat(std.math.inf(f32)), @splat(-std.math.inf(f32)) };
    for (placed.items) |thing| {
        const at = [2]f32{ thing.position[0], thing.position[2] };
        for (&square[0], &square[1], at) |*low, *high, value| {
            low.* = @min(low.*, value);
            high.* = @max(high.*, value);
        }
    }
    var instances = registry.iterator();
    while (instances.next()) |entry| {
        const instance = entry.*;
        const window = instance.window orelse continue;
        if (instance.terrain != terrain) continue;
        const low = window.placeOf(partOf(scale, square[0]));
        const high = window.placeOf(partOf(scale, square[1]));
        const wide = @as(f32, @floatFromInt(window.opening.quads)) * window.step;
        if (high[0] < window.base[0] or low[0] > window.base[0] + wide or high[1] < window.base[2] or low[1] > window.base[2] + wide) continue;
        var edits: std.ArrayList(Edit) = .empty;
        defer edits.deinit(allocator);
        for (instance.world.edits.slice()) |edit| {
            if (reaches(edit, instance, .{ low, high })) try edits.append(allocator, edit);
        }
        if (edits.items.len == 0 and !carved(instance)) continue;
        var kept: usize = 0;
        for (placed.items) |thing| {
            const at = window.placeOf(partOf(scale, .{ thing.position[0], thing.position[2] }));
            if (window.covers(at[0], at[1]) and !isOwn(instance, edits.items, .{ .instance = instance, .x = at[0], .z = at[1] })) continue;
            placed.items[kept] = thing;
            kept += 1;
        }
        placed.shrinkRetainingCapacity(kept);
    }
}

/// The square of its terrain, in the terrain's metres, that a box in the space of a
/// volume set into it is over: no more of it than the volume's own.
pub fn squareOf(instance: *const Instance, scale: height_map.Scale, box: edits_mod.Box) Square {
    const window = instance.window.?;
    const wide = @as(f32, @floatFromInt(window.opening.quads)) * window.step;
    var square: Square = undefined;
    for (&square, [2][3]f32{ box.min, box.max }) |*corner, point| {
        const x = std.math.clamp(point[0], window.base[0], window.base[0] + wide);
        const z = std.math.clamp(point[2], window.base[2], window.base[2] + wide);
        const part = window.uvOf(x, z);
        corner.* = .{ (part[0] - 0.5) * scale.size, (part[1] - 0.5) * scale.size };
    }
    return square;
}

/// A square of a terrain in its own metres, low corner first.
pub const Square = [2][2]f32;

/// **Where the ground of terrains was changed**, for one who keeps something of what
/// grows there: every volume set into one, as it was when last asked about.
pub const Watch = struct {
    known: std.AutoArrayHashMapUnmanaged(Pair, Known) = .empty,

    const Pair = struct { terrain: Entity, volume: Entity };
    const Known = struct {
        serial: u64,
        changes: u64,
        square: Square,

        /// Whether that volume is set into that terrain as it was.
        fn isStill(self: Known, registry: *const Registry, pair: Pair) bool {
            const instance = registry.get(pair.volume) orelse return false;
            return instance.window != null and instance.terrain == pair.terrain and instance.serial == self.serial;
        }
    };

    pub fn deinit(self: *Watch, allocator: std.mem.Allocator) void {
        self.known.deinit(allocator);
        self.* = .{};
    }

    /// Append to `out` the squares of `terrain` whose ground is another than when
    /// this was last asked: under what was dug or filled, and under a volume that
    /// came, went or was made again. An answer there was no memory for counts as not
    /// given: the next one has all of it.
    pub fn follow(self: *Watch, allocator: std.mem.Allocator, registry: *const Registry, terrain: Entity, scale: height_map.Scale, out: *std.ArrayList(Square)) error{OutOfMemory}!void {
        if (registry.count() == 0 and self.known.count() == 0) return;
        for (self.known.keys(), self.known.values()) |pair, before| {
            if (pair.terrain == terrain and !before.isStill(registry, pair)) try out.append(allocator, before.square);
        }
        var came: usize = 0;
        var instances = registry.iterator();
        while (instances.next()) |entry| {
            const instance = entry.*;
            if (instance.window == null or instance.terrain != terrain) continue;
            const pair = Pair{ .terrain = terrain, .volume = instance.entity };
            const before = self.known.get(pair);
            if (before == null or !before.?.isStill(registry, pair)) {
                came += 1;
                try out.append(allocator, squareOf(instance, scale, Changes.everywhere));
                continue;
            }
            var held: [Changes.kept]edits_mod.Box = undefined;
            for (instance.world.changes.since(before.?.changes, &held)) |box| try out.append(allocator, squareOf(instance, scale, box));
        }
        try self.known.ensureUnusedCapacity(allocator, came);
        // All of it is said, and nothing fails from here on.
        var index = self.known.count();
        while (index > 0) {
            index -= 1;
            const pair = self.known.keys()[index];
            if (pair.terrain == terrain and !self.known.values()[index].isStill(registry, pair)) self.known.swapRemoveAt(index);
        }
        instances = registry.iterator();
        while (instances.next()) |entry| {
            const instance = entry.*;
            if (instance.window == null or instance.terrain != terrain) continue;
            const slot = self.known.getOrPutAssumeCapacity(.{ .terrain = terrain, .volume = instance.entity });
            if (!slot.found_existing) slot.value_ptr.* = .{ .serial = instance.serial, .changes = 0, .square = squareOf(instance, scale, Changes.everywhere) };
            slot.value_ptr.changes = instance.world.changes.count;
        }
    }
};

/// Where a place of a terrain is on its map, from 0 to 1 both ways.
pub fn partOf(scale: height_map.Scale, at: [2]f32) [2]f32 {
    return .{ at[0] / scale.size + 0.5, at[1] / scale.size + 0.5 };
}

test {
    _ = @import("window_ground_tests.zig");
}
