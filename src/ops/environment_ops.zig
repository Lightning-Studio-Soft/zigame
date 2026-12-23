//! The `get_environment` / `set_environment` ops (docs/PROJECT_FORMAT.md →
//! "Environment"): the scene's `Environment` read as one JSON
//! answer, and patched — by a sun preset, by fields, or both — creating it
//! when the scene has none. `Session` wires them into the vtable; the CLI
//! (`zigame environment`), the MCP tools and the drawer's preset buttons are
//! all one of these two calls.
//!
//! The component is also editable like any other (`set_component`, the
//! drawer, Lua). These ops add what those cannot: finding the one Environment
//! without knowing its id, making it when it is missing, and a preset —
//! which writes the scene's first directional `Light` too
//! (`environment/presets.zig`), so it is never a hidden mode.
const std = @import("std");
const api = @import("api.zig");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const serialization = @import("../scene/serialization.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const presets = @import("../environment/presets.zig");
const weather_part = @import("weather_part.zig");
const log = @import("../util/log.zig").scoped(.ops);

const World = world_mod.World;
const Entity = world_mod.Entity;
const ComponentRegistry = registry_mod.ComponentRegistry;
const Environment = components.Environment;
const Stringify = std.json.Stringify;

/// What the scene's environment is, as `get_environment` answers it:
///
/// ```json
/// {"entity": 7, "name": "Environment", "count": 1,
///  "environment": {"sky": "gradient", ...every field...},
///  "sun": {"entity": 1, "name": "Sun", "direction": [x, y, z], "color": [r, g, b], "intensity": 3},
///  "weather": {"entity": 9, "name": "Weather", "count": 1, "weather": {"kind": "rain", ...}},
///  "presets": ["noon", "sunset", "night"]}
/// ```
///
/// `entity`/`environment` are null when the scene has none, `sun` when it
/// has no directional light. Caller frees.
pub fn describe(allocator: std.mem.Allocator, world: *const World, registry: *const ComponentRegistry) api.Error![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    writeDescription(&writer.writer, world, registry) catch return error.OutOfMemory;
    return writer.toOwnedSlice() catch error.OutOfMemory;
}

fn writeDescription(writer: *std.Io.Writer, world: *const World, registry: *const ComponentRegistry) Stringify.Error!void {
    var json: Stringify = .{ .writer = writer };
    try json.beginObject();
    const owner = components.environment_mod.owner(world);
    try json.objectField("entity");
    if (owner) |entity| try json.write(entity) else try json.write(null);
    try json.objectField("name");
    if (owner) |entity| try json.write(world.getName(entity)) else try json.write(null);
    try json.objectField("count");
    try json.write(components.environment_mod.count(world));
    try json.objectField("environment");
    if (owner) |entity| {
        const meta = registry.getMetaByName(components.environment_mod.meta.name).?;
        const ptr = world.getComponentByMeta(entity, meta).?;
        try serialization.writeComponent(&json, meta, ptr);
    } else try json.write(null);

    try json.objectField("sun");
    if (presets.firstDirectional(world)) |sun| {
        const light = world.getComponent(sun, components.LightComponent).?;
        const direction: [4]f32 = world_matrices.transformOf(world, sun).forward();
        const color: [4]f32 = light.color;
        try json.beginObject();
        try json.objectField("entity");
        try json.write(sun);
        try json.objectField("name");
        try json.write(world.getName(sun));
        try json.objectField("direction");
        try writeFloats(&json, direction[0..3]);
        try json.objectField("color");
        try writeFloats(&json, color[0..3]);
        try json.objectField("intensity");
        try writeFloats(&json, &.{light.intensity});
        try json.endObject();
    } else try json.write(null);

    try json.objectField("weather");
    try weather_part.describe(&json, world, registry);

    try json.objectField("presets");
    try json.write(presets.names);
    try json.endObject();
}

/// `f32`s at their shortest round-trip decimal (`0.96`, not `0.9599999785…`),
/// the way the scene file writes them: one number alone, several as an array.
/// A non-finite value is written as 0, which JSON can spell.
fn writeFloats(json: *Stringify, values: []const f32) Stringify.Error!void {
    try json.beginWriteRaw();
    if (values.len > 1) try json.writer.writeByte('[');
    for (values, 0..) |value, index| {
        if (index != 0) try json.writer.writeByte(',');
        try json.writer.print("{d}", .{if (std.math.isFinite(value)) value else 0});
    }
    if (values.len > 1) try json.writer.writeByte(']');
    json.endWriteRaw();
}

/// What `apply` changed, for the caller's log line or caption.
pub const Applied = struct {
    /// Null when only the weather was asked for, in a scene with no `Environment`.
    environment: ?Entity,
    preset: ?presets.Preset,
    created: bool,
};

/// `set_environment`: `json` is an object with `preset` (`noon`, `sunset`,
/// `night`) and/or `environment` (an object of `Environment` fields, the same
/// shape a scene file holds) and/or `weather` (the same of the `Weather`'s, for
/// what a scene may say of it). The preset is applied first, then the fields,
/// so `{"preset":"sunset","environment":{"fog":"linear"}}` is a sunset with
/// fog. Everything is validated before anything is written: a bad field
/// leaves the scene exactly as it was, preset included.
pub fn apply(allocator: std.mem.Allocator, world: *World, registry: *const ComponentRegistry, json: []const u8) api.Error!Applied {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail("set_environment: request JSON", @errorName(err), error.InvalidJson),
    };
    defer parsed.deinit();
    if (parsed.value != .object) return fail("set_environment", "expected an object with preset, environment and/or weather", error.InvalidJson);
    const object = parsed.value.object;

    var preset: ?presets.Preset = null;
    var fields: ?std.json.Value = null;
    var weather: ?std.json.Value = null;
    var keys = object.iterator();
    while (keys.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "preset")) {
            const value = entry.value_ptr.*;
            if (value == .null) continue;
            if (value != .string) return fail("set_environment", "preset is a name: noon, sunset or night", error.InvalidField);
            preset = presets.Preset.fromName(value.string) orelse
                return fail("set_environment: unknown preset (noon, sunset, night)", value.string, error.InvalidField);
        } else if (std.mem.eql(u8, key, "environment")) {
            const value = entry.value_ptr.*;
            if (value == .null) continue;
            if (value != .object) return fail("set_environment", "environment is an object of Environment fields", error.InvalidField);
            fields = value;
        } else if (std.mem.eql(u8, key, "weather")) {
            const value = entry.value_ptr.*;
            if (value == .null) continue;
            if (value != .object) return fail("set_environment", "weather is an object of Weather fields, {\"kind\":\"rain\"}", error.InvalidField);
            if (weather_part.engineField(registry, &value.object)) |name| {
                return fail("set_environment: this field of the weather is the engine's to write; set kind and blend_seconds", name, error.InvalidField);
            }
            weather = value;
        } else {
            return fail("set_environment: unknown key (preset, environment, weather)", key, error.InvalidField);
        }
    }
    if (preset == null and fields == null and weather == null) return fail("set_environment", "nothing to set: give preset, environment and/or weather", error.InvalidField);

    const meta = registry.getMetaByName(components.environment_mod.meta.name) orelse return error.InvalidComponent;
    // Validate the fields against a scratch copy before the world changes.
    if (fields) |value| {
        var scratch: Environment = if (components.environment_mod.active(world)) |current| current.* else .{};
        var diag = serialization.Diag{};
        serialization.applyComponentJsonDiag(meta, std.mem.asBytes(&scratch), value, &diag) catch |err| return mapLoadError(err, &diag);
    }
    if (weather) |value| {
        var diag = serialization.Diag{};
        weather_part.validate(world, registry, value, &diag) catch |err| return mapLoadError(err, &diag);
        weather_part.write(world, registry, value, &diag) catch |err| return mapLoadError(err, &diag);
        // The weather alone makes no sky: a scene without one keeps its look.
        if (preset == null and fields == null) {
            log.info("weather set", .{});
            return .{ .environment = components.environment_mod.owner(world), .preset = null, .created = false };
        }
    }

    var created = false;
    if (preset) |chosen| {
        const applied = presets.apply(world, chosen) catch return error.OutOfMemory;
        created = applied.created_environment;
    }
    const entity = components.environment_mod.owner(world) orelse blk: {
        const made = world.createNamedEntity("Environment") catch return error.OutOfMemory;
        world.setComponent(made, Environment, .{}) catch return error.OutOfMemory;
        created = true;
        break :blk made;
    };
    if (fields) |value| {
        const ptr = world.getComponentByMetaMut(entity, meta).?;
        var diag = serialization.Diag{};
        serialization.applyComponentJsonDiag(meta, ptr, value, &diag) catch |err| return mapLoadError(err, &diag);
    }
    log.info("environment {d}: {s}{s}{s}", .{
        entity,
        if (preset) |chosen| @tagName(chosen) else "",
        if (preset != null and fields != null) " + " else "",
        if (fields != null) "fields" else "",
    });
    return .{ .environment = entity, .preset = preset, .created = created };
}

fn fail(comptime what: []const u8, detail: anytype, mapped: api.Error) api.Error {
    log.err(what ++ ": {s}", .{detail});
    return mapped;
}

fn mapLoadError(err: serialization.LoadError, diag: *const serialization.Diag) api.Error {
    const detail = if (diag.message().len > 0) diag.message() else @errorName(err);
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.UnknownField, error.InvalidValue => fail("set_environment: invalid field", detail, error.InvalidField),
        else => fail("set_environment: invalid JSON", detail, error.InvalidJson),
    };
}

test {
    _ = @import("environment_ops_tests.zig");
    // A `.hdr` imported (or dropped) as the scene's sky goes through `apply`.
    _ = @import("hdri_import_tests.zig");
}
