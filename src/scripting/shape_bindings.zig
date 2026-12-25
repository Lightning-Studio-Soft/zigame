//! `zigame.animation`'s shapes (docs/SCRIPTING.md → "Animation"): wear a face's
//! blend shapes by name, one or a hundred in a call, and ask which there are.
//!
//! What `set_shape` and `set_shapes` wear is part of the game (`BlendShapes`): in
//! the digest, a save and a match. `set_view_shape` and `set_view_shapes` wear it for the
//! picture this machine draws and nothing else (`animation/shown_shapes.zig`),
//! which is where a correction that follows the camera belongs.
const std = @import("std");
const zlua = @import("zlua");
const core = @import("../core.zig");
const bindings = @import("bindings.zig");
const ScriptRuntime = @import("runtime.zig").ScriptRuntime;

const Lua = zlua.Lua;
const Entity = core.ecs.Entity;
const BlendShapes = core.components.BlendShapes;
const blend_shapes = core.components.blend_shapes_mod;
const ShownShapes = core.animation.shown_shapes.ShownShapes;
const Model = core.assets.gltf.Model;

const raise = bindings.raise;

/// Whose shapes a call sets.
const Whose = enum { game, picture };

/// Put the functions on the table at the top of the stack.
pub fn install(lua: *Lua) void {
    bindings.setFn(lua, "set_shape", setShape);
    bindings.setFn(lua, "set_shapes", setShapes);
    bindings.setFn(lua, "set_view_shape", setViewShape);
    bindings.setFn(lua, "set_view_shapes", setViewShapes);
    bindings.setFn(lua, "shape", shapeWorn);
    bindings.setFn(lua, "shapes", shapesOf);
}

fn modelArg(self: *ScriptRuntime, lua: *Lua, entity: Entity, what: []const u8) *const Model {
    const entry = bindings.animationModelOf(self, entity) orelse
        raise(lua, "{s}: entity {d} draws no model file (call it on the entity with the MeshRenderer)", .{ what, entity });
    return &entry.model;
}

/// The shape at `index`, as its row calls it: a name the model has, or a number
/// counted from 0, which `buffer` holds.
fn shapeArg(lua: *Lua, index: i32, model: *const Model, buffer: *[16]u8, what: []const u8) []const u8 {
    switch (lua.typeOf(index)) {
        .number => {
            const number = lua.toInteger(index) catch raise(lua, "{s}: a shape's number is a whole one, counted from 0", .{what});
            const most = mostShapes(model);
            if (number < 0 or number >= most) raise(lua, "{s}: no shape {d}: the most a part of the model has is {d}, counted from 0", .{ what, number, most });
            return std.fmt.bufPrint(buffer, "{d}", .{number}) catch unreachable;
        },
        .string => {},
        else => raise(lua, "{s}: expected a shape's name, got {s}", .{ what, lua.typeNameIndex(index) }),
    }
    const name = lua.toString(index) catch unreachable;
    if (model.shapes.find(name) != null) return name;
    if (blend_shapes.numberOf(name)) |number| if (number < mostShapes(model)) return name;
    if (model.shapes.list.len == 0) raise(lua, "{s}: the model {s}", .{ what, if (mostShapes(model) == 0) "has no shapes" else "names none of its shapes: say a shape's number, counted from 0" });
    const near = core.animation.layer_names.nearestShape(model, name) orelse raise(lua, "{s}: the model has no shape called \"{s}\"", .{ what, name });
    raise(lua, "{s}: the model has no shape called \"{s}\" (did you mean \"{s}\"?)", .{ what, name, near });
}

/// How many shapes the part with the most of them has.
fn mostShapes(model: *const Model) usize {
    var most: usize = 0;
    for (model.primitives) |*primitive| if (primitive.morph) |*morph| {
        most = @max(most, morph.targets.len);
    };
    return most;
}

/// What `entity` wears already, or nothing.
fn wornNow(self: *ScriptRuntime, entity: Entity, whose: Whose) BlendShapes {
    return switch (whose) {
        .game => if (self.world.getComponent(entity, BlendShapes)) |there| there.* else .{},
        .picture => if (core.animation.shown_shapes.of(self.world, entity)) |there| there.* else .{},
    };
}

fn commit(self: *ScriptRuntime, lua: *Lua, entity: Entity, whose: Whose, worn: *const BlendShapes) void {
    (switch (whose) {
        .game => self.world.setComponent(entity, BlendShapes, worn.*),
        .picture => self.world.setComponent(entity, ShownShapes, .{ .worn = worn.* }),
    }) catch |err| raise(lua, "cannot set the shapes of entity {d}: {s}", .{ entity, @errorName(err) });
}

/// `zigame.animation.set_shape(entity, shape, weight)`: wear `weight` of one shape,
/// 0 for none of it. The shape is a name of the model's or its number from 0.
fn setShape(lua: *Lua) i32 {
    return one(lua, "zigame.animation.set_shape", .game);
}

/// `zigame.animation.set_view_shape(entity, shape, weight)`: the same for the picture of
/// this machine alone, on top of what the game has it wear.
fn setViewShape(lua: *Lua) i32 {
    return one(lua, "zigame.animation.set_view_shape", .picture);
}

fn one(lua: *Lua, comptime what: []const u8, whose: Whose) i32 {
    const self = ScriptRuntime.fromState(lua);
    bindings.refuseReadOnly(lua, what);
    const entity = bindings.entityArg(lua, 1);
    var buffer: [16]u8 = undefined;
    const shape = shapeArg(lua, 2, modelArg(self, lua, entity, what), &buffer, what);
    const weight: f32 = @floatCast(lua.checkNumber(3));
    // Where there is one it is changed in its place: a script may set a hundred by
    // themselves, and the component is 16 KB.
    const there: ?*BlendShapes = switch (whose) {
        .game => self.world.getComponentMut(entity, BlendShapes),
        .picture => if (self.world.getComponentMut(entity, ShownShapes)) |shown| &shown.worn else null,
    };
    if (there) |worn| {
        worn.set(shape, weight) catch |err| refuse(lua, what, shape, err);
    } else {
        var worn = BlendShapes{};
        worn.set(shape, weight) catch |err| refuse(lua, what, shape, err);
        commit(self, lua, entity, whose, &worn);
    }
    return 0;
}

fn refuse(lua: *Lua, comptime what: []const u8, shape: []const u8, err: blend_shapes.SetError) noreturn {
    raise(lua, what ++ ": \"{s}\": {s}", .{ shape, blend_shapes.whyNot(err) });
}

/// `zigame.animation.set_shapes(entity, { Smile = 0.4, JawOpen = 0.1 } [, { only =, replace = }])`:
/// wear so much of each; with `only` nothing but these, with `replace` nothing the
/// clips and the file wear either. An error changes nothing.
fn setShapes(lua: *Lua) i32 {
    return many(lua, "zigame.animation.set_shapes", .game);
}

/// `zigame.animation.set_view_shapes(entity, shapes [, { only =, replace = }])`: the same for
/// the picture of this machine alone.
fn setViewShapes(lua: *Lua) i32 {
    return many(lua, "zigame.animation.set_view_shapes", .picture);
}

fn many(lua: *Lua, comptime what: []const u8, whose: Whose) i32 {
    const self = ScriptRuntime.fromState(lua);
    bindings.refuseReadOnly(lua, what);
    const entity = bindings.entityArg(lua, 1);
    if (lua.typeOf(2) != .table) raise(lua, what ++ ": expected a table like {{ Smile = 0.4, JawOpen = 0.1 }}, got {s}", .{lua.typeNameIndex(2)});
    const model = modelArg(self, lua, entity, what);
    var worn = wornNow(self, entity, whose);
    if (!lua.isNoneOrNil(3)) {
        if (lua.typeOf(3) != .table) raise(lua, what ++ ": the options are a table like {{ only = true }}", .{});
        lua.pushNil();
        while (lua.next(3)) {
            const key = if (lua.typeOf(-2) == .string) lua.toString(-2) catch unreachable else raise(lua, what ++ ": option names must be strings", .{});
            const on = lua.toBoolean(-1);
            if (std.mem.eql(u8, key, "only")) {
                if (on) worn.clear();
            } else if (std.mem.eql(u8, key, "replace")) {
                worn.replace = on;
            } else raise(lua, what ++ " has only and replace, and no \"{s}\"", .{key});
            lua.pop(1);
        }
    }
    worn.tidy();
    // What is taken off first makes room for what comes, whatever order the table is in.
    for ([_]bool{ true, false }) |off| {
        lua.pushNil();
        while (lua.next(2)) {
            var buffer: [16]u8 = undefined;
            const shape = shapeArg(lua, -2, model, &buffer, what);
            if (lua.typeOf(-1) != .number) raise(lua, what ++ ": the weight of \"{s}\" must be a number, got {s}", .{ shape, lua.typeNameIndex(-1) });
            const weight: f32 = @floatCast(lua.toNumber(-1) catch unreachable);
            if ((weight == 0) == off) worn.setTidy(shape, weight) catch |err| refuse(lua, what, shape, err);
            lua.pop(1);
        }
    }
    commit(self, lua, entity, whose, &worn);
    return 0;
}

/// `zigame.animation.shape(entity, shape)` -> how much of it `set_shape` has it wear: 0
/// for one that was never set. What clips and the file add is not in it, nor what is
/// worn for the picture alone.
fn shapeWorn(lua: *Lua) i32 {
    const what = "zigame.animation.shape";
    const self = ScriptRuntime.fromState(lua);
    const entity = bindings.entityArg(lua, 1);
    var buffer: [16]u8 = undefined;
    const shape = shapeArg(lua, 2, modelArg(self, lua, entity, what), &buffer, what);
    const stored = self.world.getComponent(entity, BlendShapes);
    lua.pushNumber(if (stored) |worn| worn.weight(shape) else 0);
    return 1;
}

/// `zigame.animation.shapes(entity)` -> the names of every shape its model has, each once,
/// in the order of the letters.
fn shapesOf(lua: *Lua) i32 {
    const self = ScriptRuntime.fromState(lua);
    const model = modelArg(self, lua, bindings.entityArg(lua, 1), "zigame.animation.shapes");
    lua.createTable(@intCast(model.shapes.list.len), 0);
    for (model.shapes.list, 1..) |name, index| {
        _ = lua.pushString(name);
        lua.setIndexRaw(-2, @intCast(index));
    }
    return 1;
}

test {
    _ = @import("shape_bindings_tests.zig");
}
