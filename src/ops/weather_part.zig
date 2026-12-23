//! The `weather` of `get_environment` and `set_environment`: the scene's
//! `Weather`, read and patched (docs/RENDERING.md → "Weather"). Every door asks
//! for a change in the same words: a kind, and the seconds it takes.
const std = @import("std");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const serialization = @import("../scene/serialization.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Weather = components.Weather;

/// What a person types: a kind, or an object of `Weather` fields, and with
/// `seconds` how long the change takes. The value for the request's `weather`.
pub fn wanted(arena: Allocator, word: []const u8, seconds: ?f64) error{ OutOfMemory, InvalidJson }!Value {
    var fields: std.json.ObjectMap = .empty;
    if (word.len > 0 and word[0] == '{') {
        const parsed = std.json.parseFromSliceLeaky(Value, arena, word, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidJson,
        };
        if (parsed != .object) return error.InvalidJson;
        fields = parsed.object;
    } else {
        try fields.put(arena, "kind", .{ .string = word });
    }
    if (seconds) |given| try fields.put(arena, "blend_seconds", .{ .float = given });
    return .{ .object = fields };
}

/// The field of `fields` that is the engine's own to write, if there is one:
/// a change goes wrong when half of where it stands is somebody else's.
/// `wetness` and `snow_depth` are the scene's too, a street that begins wet.
pub fn engineField(registry: *const ComponentRegistry, fields: *const std.json.ObjectMap) ?[]const u8 {
    const meta = registry.getMetaByName(components.weather_mod.meta.name) orelse return null;
    for (meta.fields) |field| {
        if (field.section.len == 0 or fields.get(field.name) == null) continue;
        if (std.mem.eql(u8, field.name, "wetness") or std.mem.eql(u8, field.name, "snow_depth")) continue;
        return field.name;
    }
    return null;
}

/// Whether `value` fits a `Weather`, the scene's or a new one, writing neither.
pub fn validate(world: *const World, registry: *const ComponentRegistry, value: Value, diag: *serialization.Diag) !void {
    const meta = registry.getMetaByName(components.weather_mod.meta.name) orelse return error.InvalidValue;
    var scratch: Weather = if (components.weather_mod.active(world)) |current| current.* else .{};
    try serialization.applyComponentJsonDiag(meta, std.mem.asBytes(&scratch), value, diag);
}

/// Write `value`, which `validate` let through, on the scene's `Weather`: made
/// on an entity of its own when there is none.
pub fn write(world: *World, registry: *const ComponentRegistry, value: Value, diag: *serialization.Diag) !void {
    const meta = registry.getMetaByName(components.weather_mod.meta.name) orelse return error.InvalidValue;
    const entity = components.weather_mod.owner(world) orelse made: {
        const entity = world.createNamedEntity("Weather") catch return error.OutOfMemory;
        world.setComponent(entity, Weather, .{}) catch return error.OutOfMemory;
        break :made entity;
    };
    try serialization.applyComponentJsonDiag(meta, world.getComponentByMetaMut(entity, meta).?, value, diag);
}

/// The scene's weather as `get_environment` tells it, or null.
pub fn describe(json: *std.json.Stringify, world: *const World, registry: *const ComponentRegistry) std.json.Stringify.Error!void {
    const entity = components.weather_mod.owner(world) orelse return json.write(null);
    const meta = registry.getMetaByName(components.weather_mod.meta.name).?;
    try json.beginObject();
    try json.objectField("entity");
    try json.write(entity);
    try json.objectField("name");
    try json.write(world.getName(entity));
    try json.objectField("count");
    try json.write(components.weather_mod.count(world));
    try json.objectField("weather");
    try serialization.writeComponent(json, meta, world.getComponentByMeta(entity, meta).?);
    try json.endObject();
}
