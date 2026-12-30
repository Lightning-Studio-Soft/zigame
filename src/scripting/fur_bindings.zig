//! zigame.fur. Copy all arguments before borrowing simulation state:
//! looking up a field can call a Lua metamethod.
const std = @import("std");
const Lua = @import("zlua").Lua;
const bindings = @import("bindings.zig");
const ScriptRuntime = @import("runtime.zig").ScriptRuntime;
const surface = @import("../fur/surface.zig");
const math = @import("../math/vec.zig");
const raise = bindings.raise;
const what = "zigame.fur";

pub fn install(lua: *Lua) void {
    bindings.setFn(lua, "prepare", prepare);
    bindings.setFn(lua, "snapshot", snapshot);
    bindings.setFn(lua, "restore", restore);
    bindings.setFn(lua, "raycast", raycast);
    inline for (comptime std.meta.tags(stroke.Tool)) |tool| bindings.setFn(lua, @tagName(tool), Apply(tool).call);
}

fn get(lua: *Lua, owner: *ScriptRuntime, entity: u32) *surface.Animal {
    const library = owner.animation_library orelse raise(lua, "zigame.fur needs a game session", .{});
    const seconds: f32 = if (owner.time_hook) |hook| @floatCast(hook.elapsed(hook.ctx)) else 0;
    return owner.fur_cache.get(owner.allocator, owner.world, library, entity, seconds) catch |err| raise(lua, "zigame.fur: entity {d}: {s}", .{ entity, @errorName(err) });
}
fn prepare(lua: *Lua) i32 {
    const animal = get(lua, ScriptRuntime.fromState(lua), bindings.entityArg(lua, 1));
    lua.pushInteger(animal.maps.width);
    lua.pushInteger(animal.maps.height);
    return 2;
}
fn field(lua: *Lua, key: [:0]const u8, value: math.Vec) void {
    bindings.pushVec3(lua, value);
    lua.setField(-2, key);
}
fn number(lua: *Lua, key: [:0]const u8, value: f64) void {
    lua.pushNumber(value);
    lua.setField(-2, key);
}
fn raycast(lua: *Lua) i32 {
    const entity = bindings.entityArg(lua, 1);
    const origin = bindings.finiteVec3Arg(lua, 2, what);
    const direction = bindings.finiteVec3Arg(lua, 3, what);
    const limit = bindings.finiteNumberAt(lua, 4, 1000, what);
    if (surface.norm(direction) < 1e-6) raise(lua, "zigame.fur.raycast needs a direction", .{});
    const animal = get(lua, ScriptRuntime.fromState(lua), entity);
    const hit = animal.raycast(surface.Ray.init(origin, direction), limit) orelse {
        lua.pushNil();
        return 1;
    };
    lua.newTable();
    field(lua, "point", hit.point);
    field(lua, "root", hit.root);
    field(lua, "normal", hit.normal);
    field(lua, "direction", hit.ray.direction);
    field(lua, "origin", origin);
    field(lua, "uv", hit.uv);
    number(lua, "distance", hit.distance);
    number(lua, "length", animal.maps.sample(hit.uv)[3] * animal.coat.length);
    const state = animal.maps.state(hit.uv);
    number(lua, "wet", state[0]);
    number(lua, "dirt", state[1]);
    lua.pushInteger(hit.region);
    lua.setField(-2, "region");
    return 1;
}

const stroke = @import("../fur/stroke.zig");
fn vector(lua: *Lua, table: i32, key: [:0]const u8) ?math.Vec {
    if (lua.typeOf(table) != .table) return null;
    defer lua.pop(1);
    if (lua.getField(table, key) == .nil) return null;
    const value = bindings.finiteVec3Arg(lua, -1, what);
    if (surface.norm(value) > 1e8) raise(lua, "zigame.fur: {s} too large", .{key});
    return value;
}
fn option(lua: *Lua, key: [:0]const u8, default: f32) f32 {
    if (lua.typeOf(3) != .table) return default;
    const value: f32 = @floatCast(bindings.tableNumber(lua, 3, key) orelse default);
    if (!std.math.isFinite(value)) raise(lua, "zigame.fur: {s} must be finite", .{key});
    return value;
}
fn required(lua: *Lua, key: [:0]const u8) math.Vec {
    return vector(lua, 2, key) orelse raise(lua, "zigame.fur needs a raycast hit with {s}", .{key});
}
fn regionId(lua: *Lua) u8 {
    const message = "zigame.fur: region must be an integer from 0 to 255 or a list of them";
    if (lua.typeOf(-1) != .number) raise(lua, message, .{});
    const id = lua.toInteger(-1) catch raise(lua, message, .{});
    return std.math.cast(u8, id) orelse raise(lua, message, .{});
}

fn regions(lua: *Lua) ?stroke.Regions {
    if (lua.typeOf(3) != .table) return null;
    defer lua.pop(1);
    const kind = lua.getField(3, "region");
    if (kind == .nil) return null;
    var mask: stroke.Regions = .empty;
    if (kind != .table) {
        mask.set(regionId(lua));
        return mask;
    }
    const list = lua.absIndex(-1);
    var count: usize = 0;
    var largest: i64 = 0;
    lua.pushNil();
    while (lua.next(list)) {
        const message = "zigame.fur: region needs a list with no gaps";
        if (!lua.isInteger(-2)) raise(lua, message, .{});
        const index = lua.toInteger(-2) catch raise(lua, message, .{});
        if (index < 1) raise(lua, message, .{});
        largest = @max(largest, index);
        count += 1;
        mask.set(regionId(lua));
        lua.pop(1);
    }
    if (largest != count) raise(lua, "zigame.fur: region needs a list with no gaps", .{});
    return mask;
}

/// The path of the picture a stroke is made with. Null for the round brush.
fn picture(lua: *Lua, buffer: []u8) ?[]const u8 {
    if (lua.typeOf(3) != .table) return null;
    defer lua.pop(1);
    const kind = lua.getField(3, "stencil");
    if (kind == .nil) return null;
    if (kind != .string) raise(lua, "zigame.fur: stencil must be the path of a picture, not a {s}", .{@tagName(kind)});
    const text = lua.toString(-1) catch unreachable;
    if (text.len > buffer.len) raise(lua, "zigame.fur: the path in stencil is longer than {d} letters", .{buffer.len});
    @memcpy(buffer[0..text.len], text);
    return buffer[0..text.len];
}

fn Apply(comptime tool: stroke.Tool) type {
    return struct {
        fn call(lua: *Lua) i32 {
            bindings.refuseReadOnly(lua, what);
            const owner = ScriptRuntime.fromState(lua);
            const entity = bindings.entityArg(lua, 1);
            const direction = required(lua, "direction");
            const normal = surface.unit(required(lua, "normal"));
            const point = required(lua, "point");
            const root = required(lua, "root");
            const ray = surface.Ray.init(vector(lua, 2, "origin") orelse point, direction);
            const hit = surface.Hit{ .point = point, .root = root, .normal = normal, .ray = ray, .uv = math.vec3_zero, .distance = surface.norm(point - ray.origin) };
            var options = stroke.Options{ .tool = tool, .regions = regions(lua), .radius = option(lua, "radius", 0.04), .guard = option(lua, "guard", 0.005), .fade = option(lua, "fade", 0), .strength = std.math.clamp(option(lua, "strength", 1), if (tool == .wet or tool == .dirt) @as(f32, -1) else 0, 1), .center = vector(lua, 3, "center"), .end = vector(lua, 3, "finish"), .color = vector(lua, 3, "color") orelse math.vec3_one, .direction = vector(lua, 3, "direction") orelse math.vec3_down };
            if (vector(lua, 3, "normal")) |axis| options.normal = surface.unit(axis);
            options.depth_near = option(lua, "depth_near", options.depth_near);
            options.depth_far = option(lua, "depth_far", options.depth_far);
            if (options.depth_near > options.depth_far) raise(lua, "zigame.fur: depth_near must not exceed depth_far", .{});
            if (tool == .cut and lua.typeOf(3) == .table) {
                defer lua.pop(1);
                if (lua.getField(3, "amount") != .nil) {
                    const amount = bindings.finiteNumberAt(lua, -1, -1, what);
                    if (amount < 0) raise(lua, "zigame.fur: amount must be finite and nonnegative", .{});
                    options.amount = amount;
                }
                lua.pop(1);
                if (lua.getField(3, "depth") != .nil) {
                    const depth = bindings.finiteNumberAt(lua, -1, 0, what);
                    if (depth < 0.00001 or depth > 1000 or options.center == null or options.end == null or surface.norm(options.end.? - options.center.?) < 1e-5)
                        raise(lua, "zigame.fur: depth needs center, finish and a length over zero", .{});
                    options.depth = @floatCast(depth);
                }
            }
            if (options.radius < 0.00001 or options.radius > 1000 or options.guard < 0 or options.fade < 0 or options.fade > 1000 or surface.norm(direction) < 1e-6 or surface.norm(options.normal orelse normal) < 0.5)
                raise(lua, "zigame.fur: check radius, guard, fade and normal", .{});
            var path: [256]u8 = undefined;
            const paints = tool == .dye or tool == .dirt or tool == .wet;
            const stencil = if (paints) picture(lua, &path) else null;
            if (stencil != null) options.turn = option(lua, "turn", 0);
            const animal = get(lua, owner, entity);
            const taken = owner.world.fur_edits.takes("zigame.fur." ++ @tagName(tool));
            const result: stroke.Result = if (!taken) .{} else run(owner, entity, animal, hit, &options, stencil) catch |err| raise(lua, "zigame.fur.{s}: {s}", .{ @tagName(tool), @errorName(err) });
            if (tool != .cut) {
                lua.pushInteger(result.changed);
                return 1;
            }
            lua.newTable();
            number(lua, "changed", @floatFromInt(result.changed));
            number(lua, "removed", result.removed);
            field(lua, "color", result.color);
            lua.newTable();
            for (result.samples[0..result.count], 1..) |pos, idx| {
                bindings.pushVec3(lua, pos);
                lua.setIndexRaw(-2, @intCast(idx));
            }
            lua.setField(-2, "points");
            return 1;
        }
        fn run(owner: *ScriptRuntime, entity: u32, animal: *surface.Animal, hit_context: surface.Hit, options: *stroke.Options, stencil: ?[]const u8) !stroke.Result {
            if (stencil) |path| options.stencil = try owner.fur_cache.stencils.get(owner.allocator, owner.animation_library.?.root, path);
            return stroke.apply(owner.world, entity, animal, hit_context, options.*);
        }
    };
}

const codec = @import("../fur/codec.zig");
fn snapshot(lua: *Lua) i32 {
    const owner = ScriptRuntime.fromState(lua);
    const entity = bindings.entityArg(lua, 1);
    const key = codec.layout(owner.world, entity) orelse raise(lua, "zigame.fur.snapshot needs a coat", .{});
    if (owner.world.fur_edits.get(entity, key)) |patch| {
        const data = codec.snapshot(owner.allocator, patch) catch raise(lua, "zigame.fur.snapshot: out of memory", .{});
        defer owner.allocator.free(data);
        _ = lua.pushString(data);
    } else _ = lua.pushString("");
    return 1;
}
fn restore(lua: *Lua) i32 {
    bindings.refuseReadOnly(lua, what);
    const world = ScriptRuntime.fromState(lua).world;
    const entity = bindings.entityArg(lua, 1);
    const key = codec.layout(world, entity) orelse raise(lua, "zigame.fur.restore needs a coat", .{});
    const data = lua.toString(2) catch raise(lua, "zigame.fur.restore needs a snapshot", .{});
    if (!world.fur_edits.takes("zigame.fur.restore")) {
        lua.pushBoolean(false);
        return 1;
    }
    if (data.len == 0) world.fur_edits.remove(world.allocator, entity) else {
        var patch = codec.parse(world.allocator, data, key) catch |err| raise(lua, "zigame.fur.restore: {s}", .{@errorName(err)});
        _ = world.fur_edits.put(world.allocator, entity, patch) catch {
            patch.deinit(world.allocator);
            raise(lua, "zigame.fur.restore: out of memory", .{});
        };
    }
    lua.pushBoolean(true);
    return 1;
}
