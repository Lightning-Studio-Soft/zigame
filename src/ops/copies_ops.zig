//! **`list_copies` and `edit_copies`: the copies of a `ModelScatter`, one by one** (docs/RENDERING.md → "Many copies
//! of a model"). They are rows of a binary file, so this is how a person, a script of commands and the agent put some in,
//! take some out and see what is there: in metres and degrees of the level, wherever the entity stands and however it
//! is turned.
//!
//! All or nothing: a refusal says why and changes neither the file nor the scene. A `ModelScatter` that names no file
//! gets one of its own, `assets/<name>.places`, and the scene is saved with it.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const euler = @import("../math/euler.zig");
const components = @import("../components/mod.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const places = @import("../assets/places.zig");
const asset_path = @import("../assets/asset_path.zig");
const file_name = @import("../package/name.zig");
const gltf = @import("../assets/gltf.zig");
const checkpoint_ops = @import("checkpoint_ops.zig");
const hot_reload_ops = @import("hot_reload_ops.zig");
const prefab_ops = @import("prefab_ops.zig");
const procgen_ops = @import("procgen_ops.zig");
const api = @import("api.zig");
const log = @import("../util/log.zig").scoped(.ops);
const Session = @import("ops.zig").Session;
const Transform = @import("../math/transform.zig").Transform;

const Allocator = std.mem.Allocator;

/// Copies one call puts in, and tells of.
pub const most_placed = 4096;
pub const most_listed = 1000;
const suffix = ".places";

/// The `copies` op: `Session.ops()` calls it through the vtable.
pub fn opCopies(ctx: *anyopaque, allocator: Allocator, request: api.CopiesRequest) api.Error!api.Copies {
    const self: *Session = @ptrCast(@alignCast(ctx));
    var result = api.Copies{ .arena = try api.newArena(allocator) };
    errdefer api.freeArena(result.arena);
    const arena = result.arena.allocator();
    try answer(self, arena, &result, request);
    if (result.refused.len > 0 or !request.checkpoint or result.placed + result.removed == 0) return result;
    const caption = try std.fmt.allocPrint(arena, "{s}: {d} copies placed, {d} removed", .{ result.file, result.placed, result.removed });
    if (checkpoint_ops.opCheckpoint(self, self.allocator, .{ .summary = caption, .kind = .direct_edit })) |done| {
        result.commit = try arena.dupe(u8, done.commit);
        checkpoint_ops.freeCheckpointResult(self.allocator, done);
    } else |err| log.warn("edit_copies: no checkpoint ({s}); the file is written", .{@errorName(err)});
    return result;
}

fn answer(self: *Session, arena: Allocator, result: *api.Copies, request: api.CopiesRequest) api.Error!void {
    if (!self.world.isAlive(request.entity)) return error.NotFound;
    const set = self.world.getComponent(request.entity, components.ModelScatter) orelse {
        result.refused = try std.fmt.allocPrint(arena, "entity {d} has no ModelScatter: add one and name its mesh first", .{request.entity});
        return;
    };
    const changes = request.place.len > 0 or request.remove != null;
    if (changes and self.play_state != .stopped) {
        result.refused = "stop the game first: the file is the scene's, not a moment of play";
        return;
    }
    if (request.place.len > most_placed) {
        result.refused = std.fmt.comptimePrint("at most {d} copies a call", .{most_placed});
        return;
    }
    for (request.place, 0..) |*copy, index| {
        const is_whole = for (copy.position ++ copy.rotation ++ copy.scale) |value| {
            if (!std.math.isFinite(value)) break false;
        } else for (copy.scale) |along| {
            if (along == 0) break false;
        } else true;
        if (is_whole) continue;
        result.refused = try std.fmt.allocPrint(arena, "copy {d} has a number that is none, or a scale of 0", .{index});
        return;
    }
    const mesh = try arena.dupe(u8, set.getMesh());
    const named = try arena.dupe(u8, set.getPlaces());
    result.is_new = named.len == 0;
    result.file = if (named.len > 0) named else try freeFile(self, arena, request.entity);
    var rows: std.ArrayList(Transform) = .empty;
    if (!result.is_new and !try readAll(self, arena, result, &rows)) return;

    const stands = hierarchy.worldTransform(&self.world, request.entity);
    const inverse = zm.inverse(hierarchy.worldMatrix(&self.world, request.entity));
    const size: [4]f32 = stands.scale;
    const flattened = for (size[0..3]) |along| {
        if (!(@abs(along) > 1e-6)) break true;
    } else !std.math.isFinite(inverse[0][0]);
    if (flattened) {
        result.refused = try std.fmt.allocPrint(arena, "entity {d} has a scale of 0", .{request.entity});
        return;
    }
    const level = Level{
        .stands = stands,
        .world = stands.toMat4(),
        .box = if (request.standing or request.remove != null or request.around != null) prefab_ops.modelMeasure(self).bounds(mesh) else null,
    };
    if (request.remove) |around| try take(&rows, arena, &level, around, request.nearest_only, result);
    if (result.refused.len > 0) return;
    if (request.place.len > 0) {
        if (request.standing and level.box == null) {
            result.refused = try std.fmt.allocPrint(arena, "standing needs the model's size, and {s} can't be read", .{if (mesh.len > 0) mesh else "a ModelScatter without a mesh"});
            return;
        }
        const box = if (request.standing) level.box else null;
        try rows.ensureUnusedCapacity(arena, request.place.len);
        for (request.place, 0..) |*copy, index| {
            const row = inside(copy, box, stands, inverse);
            if (places.isFar(.{ row.position[0], row.position[1], row.position[2] })) {
                result.refused = try std.fmt.allocPrint(arena, "copy {d} stands more than " ++ places.furthest_text ++ " from entity {d}: put another ModelScatter there", .{ index, request.entity });
                return;
            }
            rows.appendAssumeCapacity(row);
        }
        result.placed = @intCast(request.place.len);
    }
    if (changes) try write(self, arena, result, request.entity, rows.items);
    if (result.refused.len > 0) return;
    result.total = @intCast(rows.items.len);
    if (request.most_listed > 0) try tell(arena, result, rows.items, &level, request);
}

/// The rows of the file as it is, or false with `refused` set.
fn readAll(self: *Session, arena: Allocator, result: *api.Copies, rows: *std.ArrayList(Transform)) api.Error!bool {
    var buffer: [asset_path.max_path_len]u8 = undefined;
    if (!std.mem.endsWith(u8, result.file, suffix) or asset_path.normalize(&buffer, result.file) == null) {
        result.refused = try std.fmt.allocPrint(arena, "{s} is no .places file under assets/", .{result.file});
        return false;
    }
    const bytes = self.project.readFile(arena, result.file, places.max_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Named ahead of its first copy.
        error.FileNotFound => {
            result.is_new = true;
            return true;
        },
        else => {
            result.refused = try std.fmt.allocPrint(arena, "{s} can't be read ({s})", .{ result.file, @errorName(err) });
            return false;
        },
    };
    places.readAll(arena, bytes, rows) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            result.refused = try std.fmt.allocPrint(arena, "{s} is no places file as it should be ({s}); it is left as it is", .{ result.file, @errorName(err) });
            return false;
        },
    };
    return true;
}

/// A copy of the level as a row of the file.
fn inside(copy: *const api.Copy, box: ?gltf.Bounds, stands: Transform, inverse: math.Mat) Transform {
    var place = Transform{
        .position = math.vec3(copy.position[0], copy.position[1], copy.position[2]),
        .rotation = euler.quatFromDegrees(copy.rotation),
        .scale = math.vec3(copy.scale[0], copy.scale[1], copy.scale[2]),
    };
    if (box) |bounds| {
        var turned = place;
        turned.position = .{ 0, 0, 0, 0 };
        place.position[1] -= bounds.transformed(turned.toMat4()).min[1];
    }
    const at = zm.mul(zm.f32x4(place.position[0], place.position[1], place.position[2], 1), inverse);
    return .{
        .position = .{ at[0], at[1], at[2], 0 },
        .rotation = zm.qmul(place.rotation, zm.conjugate(stands.rotation)),
        .scale = .{ place.scale[0] / stands.scale[0], place.scale[1] / stands.scale[1], place.scale[2] / stands.scale[2], 0 },
    };
}

/// A row of the file as a copy of the level.
fn outside(row: *const Transform, index: usize, stands: Transform) api.Copy {
    const at = pointOf(row, stands);
    return .{
        .index = @intCast(index),
        .position = at,
        .rotation = euler.degreesFromQuat(zm.qmul(row.rotation, stands.rotation)),
        .scale = .{ row.scale[0] * stands.scale[0], row.scale[1] * stands.scale[1], row.scale[2] * stands.scale[2] },
    };
}

fn pointOf(row: *const Transform, stands: Transform) [3]f32 {
    const at = zm.rotate(stands.rotation, row.position * stands.scale) + stands.position;
    return .{ at[0], at[1], at[2] };
}

/// Where the entity stands, and how large its model is, where that is asked for and can be told.
const Level = struct {
    stands: Transform,
    world: math.Mat,
    box: ?gltf.Bounds,

    /// How far `point` is from a copy.
    fn away(self: *const Level, row: *const Transform, point: [3]f32) Away {
        const at = pointOf(row, self.stands);
        var least = at;
        var most = at;
        if (self.box) |box| {
            const held = box.transformed(zm.mul(row.toMat4(), self.world));
            for (0..3) |axis| {
                least[axis] = @min(least[axis], held.min[axis]);
                most[axis] = @max(most[axis], held.max[axis]);
            }
        }
        return .{
            .from_it = apart(point, .{ at[0], std.math.clamp(point[1], least[1], most[1]), at[2] }),
            .outside = apart(point, .{ std.math.clamp(point[0], least[0], most[0]), std.math.clamp(point[1], least[1], most[1]), std.math.clamp(point[2], least[2], most[2]) }),
        };
    }
};

const Away = struct {
    /// From the upright through its own point: a tree is where its trunk meets the ground, and a model's own point may be
    /// metres above that.
    from_it: f32,
    /// From the box around it, 0 inside.
    outside: f32,

    /// A click on a house means the house, not the lamp beside it, however far off the house's own point is.
    fn isNearer(self: Away, other: Away) bool {
        return self.outside < other.outside or (self.outside == other.outside and self.from_it < other.from_it);
    }
};

fn apart(one: [3]f32, other: [3]f32) f32 {
    var total: f32 = 0;
    for (one, other) |here, there| total += (here - there) * (here - there);
    return @sqrt(total);
}

/// Take out what `around` holds.
fn take(rows: *std.ArrayList(Transform), arena: Allocator, level: *const Level, around: api.CopiesAround, nearest_only: bool, result: *api.Copies) api.Error!void {
    if (!(around.radius > 0) or !std.math.isFinite(around.radius)) {
        result.refused = try std.fmt.allocPrint(arena, "radius: metres above 0", .{});
        return;
    }
    if (nearest_only) {
        var best: ?usize = null;
        var least = Away{ .outside = std.math.inf(f32), .from_it = std.math.inf(f32) };
        for (rows.items, 0..) |*row, index| {
            const away = level.away(row, around.center);
            if (!(away.outside <= around.radius) or !away.isNearer(least)) continue;
            least = away;
            best = index;
        }
        if (best) |index| {
            _ = rows.orderedRemove(index);
            result.removed = 1;
        }
        return;
    }
    var kept: usize = 0;
    for (rows.items, 0..) |*row, index| {
        if (level.away(row, around.center).from_it <= around.radius) continue;
        if (kept != index) rows.items[kept] = row.*;
        kept += 1;
    }
    result.removed = @intCast(rows.items.len - kept);
    rows.shrinkRetainingCapacity(kept);
}

/// Write the file, name it on the component where that had none, and tell whoever has the old one.
fn write(self: *Session, arena: Allocator, result: *api.Copies, entity: api.Entity, rows: []const Transform) api.Error!void {
    if (result.refused.len > 0 or result.placed + result.removed == 0) return;
    const bytes = places.encode(arena, rows) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooManyPlaces => {
            result.refused = std.fmt.comptimePrint("a file holds at most {d} copies: use another ModelScatter for more", .{places.most});
            return;
        },
    };
    places.validate(bytes) catch |err| {
        result.refused = try std.fmt.allocPrint(arena, "a copy stands too far away or is too large for a file to hold ({s})", .{@errorName(err)});
        return;
    };
    if (self.watcher) |watcher| watcher.expectWrite(result.file) catch {};
    self.project.writeFile(result.file, bytes) catch |err| {
        log.err("edit_copies: {s}: {s}", .{ result.file, @errorName(err) });
        return error.IoFailed;
    };
    if (self.watcher) |watcher| watcher.confirmWrite(result.file) catch {};
    const set = self.world.getComponentMut(entity, components.ModelScatter).?;
    // Named once it is there: a component never names a file that was not written.
    if (set.places_len == 0) {
        set.setPlaces(result.file);
        if (self.scene_path) |scene| try self.ops().saveScene(try arena.dupe(u8, scene));
    }
    hot_reload_ops.onAssetChanged(self, result.file, .modified);
}

/// A file nothing is in yet, named after the entity.
fn freeFile(self: *Session, arena: Allocator, entity: api.Entity) api.Error![]const u8 {
    var buffer: [components.planet_mod.max_path_len]u8 = undefined;
    const edits = procgen_ops.defaultEditsPath(&buffer, self.world.getName(entity) orelse "", entity);
    const named = edits[0 .. edits.len - ".edits.json".len];
    // Windows makes no file called `con` or `aux`, whatever its ending.
    const stem = if (file_name.reservedIn(named) != null) try std.fmt.allocPrint(arena, "{s}-copies", .{named}) else named;
    var number: u32 = 1;
    while (true) : (number += 1) {
        const path = if (number == 1) try std.fmt.allocPrint(arena, "{s}" ++ suffix, .{stem}) else try std.fmt.allocPrint(arena, "{s}-{d}" ++ suffix, .{ stem, number });
        if (!self.project.exists(path)) return path;
    }
}

const Near = struct {
    index: u32,
    distance: f32,

    fn lessThan(_: void, one: Near, other: Near) bool {
        if (one.distance != other.distance) return one.distance < other.distance;
        return one.index < other.index;
    }
};

fn tell(arena: Allocator, result: *api.Copies, rows: []const Transform, level: *const Level, request: api.CopiesRequest) api.Error!void {
    const most: usize = @min(request.most_listed, most_listed);
    var near: std.ArrayList(Near) = .empty;
    for (rows, 0..) |*row, index| {
        const distance = if (request.around) |around| level.away(row, around.center).from_it else 0;
        if (request.around) |around| if (!(distance <= around.radius)) continue;
        try near.append(arena, .{ .index = @intCast(index), .distance = distance });
    }
    std.mem.sortUnstable(Near, near.items, {}, Near.lessThan);
    result.found = @intCast(near.items.len);
    const told = try arena.alloc(api.Copy, @min(near.items.len, most));
    for (told, near.items[0..told.len]) |*copy, one| copy.* = outside(&rows[one.index], one.index, level.stands);
    result.rows = told;
}

test {
    _ = @import("copies_ops_tests.zig");
}
