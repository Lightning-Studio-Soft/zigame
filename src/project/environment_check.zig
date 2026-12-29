//! `zigame check` for a scene's `Environment` (docs/RENDERING.md →
//! "Environment"): one per scene, an HDRI that is really there and really a
//! Radiance file, and fog whose end is past its start. The ranges of single
//! numbers are the registry's (`FieldDescriptor.min`/`max`, refused on load);
//! what is here is what no one field can say about itself.
//!
//! Called from `validate.zig`'s scene pass with its collector, so every
//! finding is an ordinary `path: severity: message` diagnostic naming the
//! entity.
const std = @import("std");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const asset_path = @import("../assets/asset_path.zig");
const hdr = @import("../image/hdr.zig");
const air = @import("../environment/air.zig");
const lamp_count = @import("../gpu/lamp_count.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const project_mod = @import("project.zig");
const Severity = @import("../ops/api.zig").Severity;

const World = world_mod.World;
const Entity = world_mod.Entity;
const Environment = components.Environment;

/// The widest an HDRI is decoded to while checking it: every scanline is still
/// read (a broken one is still found), the output stays a few kilobytes.
const check_decode_width: u32 = 64;

/// Check every `Environment` in `world`. `collector` has
/// `add(severity, path, line, comptime fmt, args) error{OutOfMemory}!void`.
pub fn check(
    allocator: std.mem.Allocator,
    collector: anytype,
    project: *const project_mod.Project,
    world: *const World,
    rel: []const u8,
) error{OutOfMemory}!void {
    const count = components.environment_mod.count(world);
    if (count == 0) return;
    const owner = components.environment_mod.owner(world).?;
    var label_buffer: [96]u8 = undefined;
    if (count > 1) {
        // Every one of them by name, so the person knows which to remove.
        var names_buffer: [480]u8 = undefined;
        var names = std.Io.Writer.fixed(&names_buffer);
        var listed: usize = 0;
        var iter = world.entityIterator();
        while (iter.next()) |entity| {
            if (world.getComponent(entity, Environment) == null) continue;
            var one_buffer: [96]u8 = undefined;
            names.print("{s}{s}", .{ if (listed == 0) "" else ", ", labelOf(world, entity, &one_buffer) }) catch break;
            listed += 1;
        }
        try collector.add(.warn, rel, null, "this scene has {d} Environment components ({s}); only one draws the sky (the first, {s}) — remove the others", .{ count, names.buffered(), labelOf(world, owner, &label_buffer) });
    }

    for (world.entitiesWith(Environment)) |entity| {
        const environment = world.getComponent(entity, Environment) orelse continue;
        const label = labelOf(world, entity, &label_buffer);
        const hdri = environment.getHdri();
        if (environment.sky == .hdri and hdri.len == 0) {
            try collector.add(.err, rel, null, "{s}: Environment.sky is hdri but hdri names no file (a .hdr panorama under assets/)", .{label});
        } else if (hdri.len > 0) {
            // A path that is set while the sky is something else is not used
            // today, but it will be the moment someone switches: say so gently.
            const severity: Severity = if (environment.sky == .hdri) .err else .warn;
            try checkHdri(allocator, collector, project, rel, label, hdri, severity);
        }
        if (environment.fog == .linear and !(environment.fog_end > environment.fog_start)) {
            try collector.add(.err, rel, null, "{s}: Environment.fog_end ({d}) must be past fog_start ({d}) for linear fog", .{ label, environment.fog_end, environment.fog_start });
        }
        if (environment.fog == .exponential and environment.fog_density == 0) {
            try collector.add(.warn, rel, null, "{s}: Environment.fog is exponential with fog_density 0, so there is no fog", .{label});
        }
    }
    // A scene with volumes and no Environment is a level one streams into a
    // world that has its own.
    const volumes = world.entitiesWith(components.FogVolume);
    const drawn = world.getComponent(owner, Environment) orelse return;
    if (volumes.len > 0 and !drawn.air) {
        try collector.add(.warn, rel, null, "{s}: FogVolume shows nothing while Environment.air is off; turn air on (air_density 0 keeps the rest of the scene clear)", .{labelOf(world, volumes[0], &label_buffer)});
    }
    if (drawn.atmosphere_model == .full and drawn.sky != .atmosphere) {
        try collector.add(.warn, rel, null, "{s}: Environment.atmosphere_model full changes nothing while sky is {s}; set sky to atmosphere", .{ labelOf(world, owner, &label_buffer), @tagName(drawn.sky) });
    }
    try checkVolumes(collector, world, rel, volumes, drawn);
    if (drawn.bounced_light != .off) try checkLamps(collector, world, rel);
}

/// More lamps and spot lights whose light meets in one place than have a shadow at once, where
/// light bounces (docs/RENDERING.md → "More lights with shadows"). Lamps along a road are none
/// of them: those near the viewer have theirs.
fn checkLamps(collector: anytype, world: *const World, rel: []const u8) error{OutOfMemory}!void {
    const most = @min(lamp_count.Asked.of(world, 0).lamps, lamp_count.most);
    if (most == 0 or lamp_count.Held.of(world).all() <= most) return;
    const lights = world.entitiesWith(components.LightComponent);
    var crowd: usize = 0;
    var at: Entity = 0;
    var places: usize = 0;
    for (lights) |entity| {
        const light = lamp_count.casting(world, entity) orelse continue;
        if (places == max_places) break;
        places += 1;
        const here: [4]f32 = world_matrices.positionOf(world, entity);
        var near: usize = 0;
        for (lights) |other| {
            const its = lamp_count.casting(world, other) orelse continue;
            const there: [4]f32 = world_matrices.positionOf(world, other);
            var squared: f32 = 0;
            for (here[0..3], there[0..3]) |a, b| squared += (a - b) * (a - b);
            const reach = light.range + its.range;
            near += @intFromBool(squared < reach * reach);
        }
        if (near > crowd) {
            crowd = near;
            at = entity;
        }
    }
    if (crowd <= most) return;
    var buffer: [96]u8 = undefined;
    try collector.add(.warn, rel, null, "{s}: the light of {d} lamps and spot lights that cast shadows meets around here, but only {d} have a shadow at once: the others shine through walls, and which ones do changes as the camera moves; set Environment.shadow_lights to {d}{s}, or turn cast_shadows off on those that need none", .{ labelOf(world, at, &buffer), crowd, most, @min(crowd, lamp_count.most), if (crowd > lamp_count.most) " (the most there is)" else "" });
}

/// A `FogVolume` that has no size, and more of them in one place than a frame
/// draws.
fn checkVolumes(collector: anytype, world: *const World, rel: []const u8, volumes: []const Entity, drawn: *const Environment) error{OutOfMemory}!void {
    var label_buffer: [96]u8 = undefined;
    for (volumes) |entity| {
        var volume = (world.getComponent(entity, components.FogVolume) orelse continue).*;
        // Whatever its density, which 0 leaves out of a frame as well.
        volume.density = 1;
        if (air.packVolume(&volume, world_matrices.worldOf(world, entity)) != null) continue;
        try collector.add(.warn, rel, null, "{s}: FogVolume shows nothing: its size or its Transform's scale (or a parent's) is 0 along an axis", .{labelOf(world, entity, &label_buffer)});
    }
    if (volumes.len <= air.max_volumes) return;
    // From where one of them stands, how many are as near as the air reaches.
    const reach = @max(drawn.air_distance, 1);
    var most: usize = 0;
    var at: Entity = volumes[0];
    for (volumes[0..@min(volumes.len, max_places)]) |entity| {
        const here: [4]f32 = world_matrices.positionOf(world, entity);
        var near: usize = 0;
        for (volumes) |other| {
            const there: [4]f32 = world_matrices.positionOf(world, other);
            var squared: f32 = 0;
            for (here[0..3], there[0..3]) |a, b| squared += (a - b) * (a - b);
            near += @intFromBool(squared <= reach * reach);
        }
        if (near > most) {
            most = near;
            at = entity;
        }
    }
    if (most <= air.max_volumes) return;
    try collector.add(.warn, rel, null, "{s}: {d} FogVolumes lie within air_distance ({d} m) of this one; a frame draws the {d} nearest the camera, so some can come and go in view", .{ labelOf(world, at, &label_buffer), most, reach, air.max_volumes });
}

/// Volumes, or lamps, a crowded place is looked for around.
const max_places = 512;

/// The HDRI must stay in the project, exist, and decode.
fn checkHdri(
    allocator: std.mem.Allocator,
    collector: anytype,
    project: *const project_mod.Project,
    rel: []const u8,
    label: []const u8,
    name: []const u8,
    severity: Severity,
) error{OutOfMemory}!void {
    var buffer: [asset_path.max_path_len]u8 = undefined;
    const path = asset_path.normalize(&buffer, name) orelse {
        return collector.add(severity, rel, null, "{s}: Environment.hdri \"{s}\" is not a valid asset path", .{ label, name });
    };
    if (asset_path.escapesProject(path)) {
        return collector.add(severity, rel, null, "{s}: Environment.hdri \"{s}\" leaves the project (..)", .{ label, name });
    }
    if (!std.ascii.endsWithIgnoreCase(path, ".hdr")) {
        return collector.add(severity, rel, null, "{s}: Environment.hdri \"{s}\" is not a .hdr file (a Radiance RGBE panorama)", .{ label, name });
    }
    if (!project.exists(path)) {
        return collector.add(severity, rel, null, "{s}: Environment.hdri \"{s}\" does not exist ({s})", .{ label, name, path });
    }
    const bytes = project.readFile(allocator, path, hdr.max_file_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return collector.add(severity, rel, null, "{s}: Environment.hdri \"{s}\" is larger than {d} MiB", .{ label, name, hdr.max_file_bytes >> 20 }),
        else => return collector.add(severity, rel, null, "{s}: Environment.hdri \"{s}\": cannot read {s} ({s})", .{ label, name, path, @errorName(err) }),
    };
    defer allocator.free(bytes);
    var image = hdr.decode(allocator, bytes, .{ .max_output_width = check_decode_width }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return collector.add(severity, rel, null, "{s}: Environment.hdri \"{s}\" is not a Radiance file this engine can read ({s})", .{ label, name, describe(err) }),
    };
    defer image.deinit(allocator);
    const header = hdr.parseHeader(bytes) catch unreachable;
    // An equirectangular panorama is twice as wide as it is tall; anything
    // else is stretched onto the sky and almost always a mistake.
    if (header.width != header.height * 2) {
        try collector.add(.warn, rel, null, "{s}: Environment.hdri \"{s}\" is {d}x{d}; a sky panorama is twice as wide as it is tall (it will be stretched)", .{ label, name, header.width, header.height });
    }
}

/// What each decoder error means to the person reading `check`.
fn describe(err: hdr.Error) []const u8 {
    return switch (err) {
        error.NotRadiance => "it does not start with #?RADIANCE",
        error.UnsupportedFormat => "its FORMAT is not 32-bit_rle_rgbe",
        error.UnsupportedOrientation => "it is rotated or mirrored; only -Y h +X w and +Y h +X w are read",
        error.BadResolution => "its resolution line is not -Y <height> +X <width>",
        error.TooLarge => "it is larger than 16384 x 8192",
        error.Truncated => "the file ends too early",
        error.Malformed => "a scanline contradicts itself",
        error.OutOfMemory => "out of memory",
    };
}

fn labelOf(world: *const World, entity: Entity, buffer: []u8) []const u8 {
    if (world.getName(entity)) |name| {
        return std.fmt.bufPrint(buffer, "\"{s}\" (id {d})", .{ name, entity }) catch "entity";
    }
    return std.fmt.bufPrint(buffer, "entity {d}", .{entity}) catch "entity";
}

test {
    _ = @import("environment_check_tests.zig");
}
