//! **A key's field, found and set** (docs/STORY.md → "Keys"): `Light.intensity`,
//! `AnimationLayers.layers.wave.weight`, `Script.speed` — any field a scene can
//! give a component, named the way the scene names it, and the value a time line
//! has for it.
//!
//! A field of a row table is `Component.table.row.field`, where the row is its
//! number from 0 or what its first text field says (a layer's name). What a
//! script declares with `zigame.fields` is `Script.<field>`.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const field_access = @import("../ecs/field_access.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const world_mod = @import("../ecs/world.zig");
const euler = @import("../math/euler.zig");
const Nearest = @import("../util/nearest_name.zig").Nearest;
const file_mod = @import("timeline_file.zig");

const FieldDescriptor = component_meta.FieldDescriptor;
const RowsDescriptor = component_meta.RowsDescriptor;
const ComponentMeta = component_meta.ComponentMeta;
const Entity = world_mod.Entity;
pub const KeyValue = file_mod.KeyValue;
pub const Diag = file_mod.Diag;

/// Where a key's field is, as far as its name says.
pub const Place = struct {
    meta: *const ComponentMeta,
    /// The field, when every entity with the component has it: not a script's own.
    field: ?*const FieldDescriptor = null,
    name: []const u8,
    /// Set for a field of a row.
    table: ?*const RowsDescriptor = null,
    row: []const u8 = "",

    /// Whether the value is a rotation: keys may give it in degrees.
    pub fn isRotation(self: Place) bool {
        const field = self.field orelse return false;
        return field.quaternion;
    }
};

/// What no key sets, and what does it instead: a track holds its field, and what
/// is held on begins again as soon as it is over.
const never_keyed = [_]struct { component: []const u8, instead: []const u8 }{
    .{ .component = "Timeline", .instead = "a row in \"timelines\" plays one inside this one" },
    .{ .component = "Talk", .instead = "a row in \"talks\" starts a conversation" },
    .{ .component = "Quests", .instead = "an event starts a quest, by the quest's own \"on\" or a start_quest row" },
};

/// The place `component` and `field` name, or null with `diag` saying what is
/// wrong, and what it was probably meant to be.
pub fn find(registry: *const ComponentRegistry, component: []const u8, field: []const u8, diag: ?*Diag) ?Place {
    var buffer: [96]u8 = undefined;
    for (never_keyed) |each| {
        if (!std.mem.eql(u8, each.component, component)) continue;
        if (diag) |out| out.set("no key sets a {s}, which would be held and begin again and again: {s}", .{ component, each.instead });
        return null;
    }
    const meta = registry.getMetaByName(component) orelse {
        if (diag) |out| {
            var nearest = Nearest.init(component);
            for (registry.allMetas()) |*each| nearest.consider(each.name);
            out.set("there is no component called \"{s}\"{s}", .{ component, hint(&buffer, nearest.best) });
        }
        return null;
    };
    const first = std.mem.findScalar(u8, field, '.') orelse {
        if (meta.field(field)) |descriptor| return .{ .meta = meta, .field = descriptor, .name = field };
        // A script's own fields are known only beside its file.
        if (std.mem.eql(u8, component, "Script")) return .{ .meta = meta, .name = field };
        if (diag) |out| {
            if (meta.rowTable(field) != null) {
                out.set("{s}.{s} is a list; a key sets one field of one row: {s}.{s}.0.<field>, or the row's name for the 0", .{ component, field, component, field });
            } else out.set("{s} has no field \"{s}\"{s}", .{ component, field, hint(&buffer, nearestField(meta, field)) });
        }
        return null;
    };
    const last = std.mem.lastIndexOfScalar(u8, field, '.').?;
    const table = meta.rowTable(field[0..first]) orelse {
        if (diag) |out| {
            const named = field[0..first];
            if (meta.field(named) != null) {
                out.set("{s}.{s} is set as a whole: leave out \"{s}\" and give all of it", .{ component, named, field[first..] });
            } else out.set("{s} has no list \"{s}\"{s}", .{ component, named, hint(&buffer, nearestField(meta, named)) });
        }
        return null;
    };
    if (last == first) {
        if (diag) |out| out.set("{s}.{s} names no field; it is {s}.{s}.<row>.<field>", .{ component, field, component, table.name });
        return null;
    }
    for (table.fields) |*descriptor| {
        if (std.mem.eql(u8, descriptor.name, field[last + 1 ..])) {
            return .{ .meta = meta, .field = descriptor, .name = field[last + 1 ..], .table = table, .row = field[first + 1 .. last] };
        }
    }
    if (diag) |out| {
        var nearest = Nearest.init(field[last + 1 ..]);
        for (table.fields) |*descriptor| nearest.consider(descriptor.name);
        out.set("a row of {s}.{s} has no field \"{s}\"{s}", .{ component, table.name, field[last + 1 ..], hint(&buffer, nearest.best) });
    }
    return null;
}

/// ` (did you mean "…"?)`, or nothing when nothing is close.
fn hint(buffer: []u8, nearest: ?[]const u8) []const u8 {
    return std.fmt.bufPrint(buffer, " (did you mean \"{s}\"?)", .{nearest orelse return ""}) catch "";
}

fn nearestField(meta: *const ComponentMeta, wanted: []const u8) ?[]const u8 {
    var nearest = Nearest.init(wanted);
    for (meta.fields) |*each| nearest.consider(each.name);
    for (meta.rows) |*each| nearest.consider(each.name);
    return nearest.best;
}

/// The nearest there is, in this component's bytes, to a row or a script's
/// field `slotOf` did not find.
pub fn nearestIn(registry: *const ComponentRegistry, place: Place, bytes: [*]const u8) ?[]const u8 {
    const table = place.table orelse {
        var nearest = Nearest.init(place.name);
        for (registry.extraFields(place.meta, bytes)) |*field| nearest.consider(field.name);
        return nearest.best;
    };
    var nearest = Nearest.init(place.row);
    for (0..field_access.rowCount(bytes, table)) |index| nearest.consider(rowName(bytes, table, index));
    return nearest.best;
}

/// The bytes a field is in, and its description.
pub const Slot = struct { ptr: [*]const u8, field: *const FieldDescriptor };

/// The field in this component's bytes, or null: no such row, or a script
/// that declares no such field.
pub fn slotOf(registry: *const ComponentRegistry, place: Place, bytes: [*]const u8) ?Slot {
    const table = place.table orelse {
        if (place.field) |field| return .{ .ptr = bytes, .field = field };
        for (registry.extraFields(place.meta, bytes)) |*field| {
            if (std.mem.eql(u8, field.name, place.name)) return .{ .ptr = bytes, .field = field };
        }
        return null;
    };
    const count = field_access.rowCount(bytes, table);
    const index = std.fmt.parseInt(usize, place.row, 10) catch named: {
        for (0..count) |index| {
            if (std.mem.eql(u8, rowName(bytes, table, index), place.row)) break :named index;
        }
        return null;
    };
    if (index >= count) return null;
    return .{ .ptr = field_access.rowPtr(bytes, table, index), .field = place.field.? };
}

/// What a row is called: its first text field.
fn rowName(bytes: [*]const u8, table: *const RowsDescriptor, index: usize) []const u8 {
    for (table.fields) |*field| {
        if (field.field_type == .string) return field_access.readString(field_access.rowPtr(bytes, table, index), field);
    }
    return "";
}

/// Who a name in a value means.
pub const Who = struct {
    ctx: *const anyopaque,
    find: *const fn (ctx: *const anyopaque, name: []const u8) ?Entity,
};

/// What the field holds now, as a key would say it (degrees for a turn), or null
/// for an entity that has no name. A text lives where the component does.
pub fn read(slot: Slot, world: *const world_mod.World) ?KeyValue {
    const field = slot.field;
    switch (field.field_type) {
        .float => return .{ .number = field_access.readFloat(slot.ptr, field) },
        .int => return .{ .number = @floatFromInt(field_access.readInt(slot.ptr, field)) },
        .bool => return .{ .flag = field_access.readBool(slot.ptr, field) },
        .vec2, .vec3, .vec4, .color => {
            const held = field_access.readLanes(slot.ptr, field);
            if (!field.quaternion) return .{ .lanes = .{ .values = held, .count = @intCast(laneCount(field)) } };
            const degrees = euler.degreesFromQuat(held);
            return .{ .lanes = .{ .values = .{ degrees[0], degrees[1], degrees[2], 0 }, .count = 3 } };
        },
        .string => return .{ .text = field_access.readString(slot.ptr, field) },
        .enum_field => return .{ .text = field_access.readEnumName(slot.ptr, field) orelse return null },
        .entity => {
            const entity = field_access.readEntity(slot.ptr, field);
            return .{ .text = if (entity == world_mod.null_entity) "" else world.getName(entity) orelse return null };
        },
    }
}

/// Whether the field holds something else than `value` now. What is asked
/// before a component is opened for writing, so a value that stands still
/// disturbs nobody who watches the world for changes.
pub fn differs(slot: Slot, value: KeyValue, who: ?Who) bool {
    const field = slot.field;
    switch (field.field_type) {
        .float => {
            const wanted = numberFor(field, value) orelse return false;
            const held = field_access.readFloat(slot.ptr, field);
            return if (field.size == 4) @as(f32, @floatCast(held)) != @as(f32, @floatCast(wanted)) else held != wanted;
        },
        .int => return field_access.readInt(slot.ptr, field) != (wholeFor(field, value) orelse return false),
        .bool => return field_access.readBool(slot.ptr, field) != (flagFor(value) orelse return false),
        .vec2, .vec3, .vec4, .color => {
            const wanted = lanesFor(field, value) orelse return false;
            const held = field_access.readLanes(slot.ptr, field);
            for (held[0..laneCount(field)], wanted[0..laneCount(field)]) |have, want| if (have != want) return true;
            return false;
        },
        .string => return value == .text and !std.mem.eql(u8, field_access.readString(slot.ptr, field), value.text),
        .enum_field => {
            const held = field_access.readEnumName(slot.ptr, field) orelse return value == .text;
            return value == .text and !std.mem.eql(u8, held, value.text);
        },
        .entity => return field_access.readEntity(slot.ptr, field) != (entityFor(value, who) orelse return false),
    }
}

/// Set the field. A value of the wrong kind, or a text that is not one of its
/// choices, sets nothing (`zigame check` says so before it plays).
pub fn write(ptr: [*]u8, field: *const FieldDescriptor, value: KeyValue, who: ?Who) void {
    switch (field.field_type) {
        .float => if (numberFor(field, value)) |number| field_access.writeFloat(ptr, field, number),
        .int => if (wholeFor(field, value)) |whole| field_access.writeInt(ptr, field, whole) catch {},
        .bool => if (flagFor(value)) |flag| field_access.writeBool(ptr, field, flag),
        .vec2, .vec3, .vec4, .color => if (lanesFor(field, value)) |lanes| field_access.writeLanes(ptr, field, lanes),
        .string => if (value == .text) field_access.writeString(ptr, field, value.text) catch {},
        .enum_field => if (value == .text) field_access.writeEnumName(ptr, field, value.text) catch {},
        .entity => if (entityFor(value, who)) |entity| field_access.writeEntity(ptr, field, entity),
    }
}

/// Whether `write` would set the field, be it to what it is.
pub fn isTaken(field: *const FieldDescriptor, value: KeyValue, who: ?Who) bool {
    switch (field.field_type) {
        .float => return numberFor(field, value) != null,
        .int => {
            const whole = wholeFor(field, value) orelse return false;
            // A field without a range of its own holds what its bytes do.
            var scratch: [8]u8 = undefined;
            var alone = field.*;
            alone.offset = 0;
            field_access.writeInt(&scratch, &alone, whole) catch return false;
            return true;
        },
        .bool => return flagFor(value) != null,
        .vec2, .vec3, .vec4, .color => return lanesFor(field, value) != null,
        .string => return value == .text and value.text.len < field.capacity,
        .enum_field => {
            if (value != .text) return false;
            for (field.enum_names) |name| if (std.mem.eql(u8, name, value.text)) return true;
            return false;
        },
        .entity => return entityFor(value, who) != null,
    }
}

/// Why `value` can't go into the field, or null when it can: `zigame check`.
pub fn problem(buffer: []u8, field: *const FieldDescriptor, value: KeyValue) ?[]const u8 {
    const fits = switch (field.field_type) {
        .float, .int => value == .number,
        .bool => value == .flag,
        .vec2 => value == .lanes and value.lanes.count == 2,
        .vec3 => value == .lanes and value.lanes.count == 3,
        .vec4 => value == .lanes and (value.lanes.count == 4 or (field.quaternion and value.lanes.count == 3)),
        .color => value == .lanes and value.lanes.count >= 3,
        .string, .enum_field, .entity => value == .text,
    };
    if (!fits) return std.fmt.bufPrint(buffer, "takes {s}", .{switch (field.field_type) {
        .float, .int => "a number",
        .bool => "true or false",
        .vec2 => "two numbers",
        .vec3 => "three numbers",
        .vec4 => if (field.quaternion) "three degrees or four numbers" else "four numbers",
        .color => "three or four numbers",
        .string => "text",
        .enum_field => "one of its choices, as text",
        .entity => "an entity's name",
    }}) catch "takes something else";
    switch (field.field_type) {
        // A number may be hundreds of digits long.
        .float, .int => if (value.number < field.min or value.number > field.max)
            return std.fmt.bufPrint(buffer, "must be between {d} and {d} (got {d})", .{ field.min, field.max, value.number }) catch
                std.fmt.bufPrint(buffer, "must be between {d} and {d}", .{ field.min, field.max }) catch "is out of its range",
        .enum_field => {
            for (field.enum_names) |name| if (std.mem.eql(u8, name, value.text)) return null;
            var writer: std.Io.Writer = .fixed(buffer);
            writer.print("has no \"{s}\"; it is", .{value.text}) catch {};
            for (field.enum_names, 0..) |name, index| writer.print("{s} {s}", .{ if (index == 0) "" else ",", name }) catch {};
            return writer.buffered();
        },
        else => {},
    }
    return null;
}

/// An ease may pass the ends of a field's range on its way; the field does not.
fn numberFor(field: *const FieldDescriptor, value: KeyValue) ?f64 {
    if (value != .number or std.math.isNan(value.number)) return null;
    return std.math.clamp(value.number, field.min, field.max);
}

fn wholeFor(field: *const FieldDescriptor, value: KeyValue) ?i64 {
    const number = numberFor(field, value) orelse return null;
    return @intFromFloat(std.math.clamp(@round(number), -9.0e15, 9.0e15));
}

fn flagFor(value: KeyValue) ?bool {
    return switch (value) {
        .flag => |flag| flag,
        .number => |number| number != 0,
        else => null,
    };
}

fn lanesFor(field: *const FieldDescriptor, value: KeyValue) ?[4]f32 {
    if (value != .lanes) return null;
    var lanes = value.lanes.values;
    for (lanes[0..value.lanes.count]) |lane| if (!std.math.isFinite(lane)) return null;
    if (field.quaternion and value.lanes.count == 3) return euler.quatFromDegrees(.{ lanes[0], lanes[1], lanes[2] });
    // A colour of three numbers is all there.
    if (field.field_type == .color and value.lanes.count == 3) lanes[3] = 1;
    return lanes;
}

fn laneCount(field: *const FieldDescriptor) usize {
    return switch (field.field_type) {
        .vec2 => 2,
        .vec3 => 3,
        else => 4,
    };
}

fn entityFor(value: KeyValue, who: ?Who) ?Entity {
    if (value != .text) return null;
    if (value.text.len == 0) return world_mod.null_entity;
    const looked = who orelse return null;
    return looked.find(looked.ctx, value.text);
}

test {
    _ = @import("field_key_tests.zig");
}
