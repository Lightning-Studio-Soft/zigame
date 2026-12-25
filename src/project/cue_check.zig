//! **The cue files** for `zigame check` (docs/NETWORKING.md → "Cues"): one
//! that does not read, plays nothing, or names an effect or a sound that is not
//! in the project, an effect of too many entities, and one whose lamp nobody
//! would see. (A reaction row that names no cue there is `validate.zig`'s; at
//! run time each of these but the lamp is one line in the log.)
const std = @import("std");
const cue_file = @import("../cues/cue_file.zig");
const project_mod = @import("project.zig");
const serialization = @import("../scene/serialization.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const prefab = @import("../scene/prefab.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const asset_path = @import("../assets/asset_path.zig");
const asset_usage = @import("../assets/usage.zig");
const effect_library = @import("../effects/library.zig");
const effects_check = @import("effects_check.zig");

const Project = project_mod.Project;

/// A lamp nearer than this to the middle of its effect stands inside whoever
/// the cue is about, in metres.
const inside: f32 = 0.5;

/// Every `cues/**/*.cue.json`; the effects they name come out of `library`.
pub fn files(allocator: std.mem.Allocator, collector: anytype, project: *const Project, library: *prefab.Library) error{OutOfMemory}!void {
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    try asset_usage.listFiles(allocator, project, cue_file.folder, cue_file.extension, &names);
    std.mem.sort([]u8, names.items, {}, isBefore);
    for (names.items) |path| try one(allocator, collector, project, library, path);
}

fn isBefore(_: void, left: []u8, right: []u8) bool {
    return std.mem.lessThan(u8, left, right);
}

fn one(allocator: std.mem.Allocator, collector: anytype, project: *const Project, library: *prefab.Library, path: []const u8) error{OutOfMemory}!void {
    const text = project.readFile(allocator, path, cue_file.max_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return collector.add(.err, path, null, "larger than {d} bytes; no cue is played from it", .{cue_file.max_bytes}),
        else => return collector.add(.err, path, null, "cannot read the cue ({s})", .{@errorName(err)}),
    };
    defer allocator.free(text);
    var cue = cue_file.Cue{};
    var diag = serialization.Diag{};
    cue_file.parse(allocator, text, &cue, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return collector.add(.err, path, null, "{s}", .{diag.message()}),
    };
    if (cue.isEmpty()) return collector.add(.warn, path, null, "plays nothing: give it an effect, a sound, an animation or a trigger", .{});
    const effect = cue.getEffect();
    if (effect.len > 0) switch (cue_file.lookOf(effect)) {
        .neither => try collector.add(.err, path, lineOf(text, "effect"), "effect is a prefab (prefabs/<name>.json, or a package's) or an effect's name (explosion), not \"{s}\"", .{effect}),
        .prefab => if (!project.exists(effect)) {
            try collector.add(.err, path, lineOf(text, "effect"), "its effect \"{s}\" does not exist", .{effect});
        } else try effectOf(collector, library, path, effect, lineOf(text, "effect")),
        .effect => if (!effects_check.exists(project, effect)) {
            var buffer: [asset_path.max_path_len]u8 = undefined;
            try collector.add(.err, path, lineOf(text, "effect"), "its effect \"{s}\" is not there: no {s}, and no ready effect of that name", .{ effect, effect_library.pathOf(effect, &buffer) orelse effect });
        },
    };
    const sound = cue.getSound();
    if (sound.len > 0 and !project.exists(sound)) try collector.add(.err, path, lineOf(text, "sound"), "its sound \"{s}\" does not exist", .{sound});
    if (cue.animation_len == 0 and cue.layer_len > 0) try collector.add(.warn, path, lineOf(text, "layer"), "names the layer \"{s}\" and no animation to play on it", .{cue.getLayer()});
}

/// What is in a prefab that is there.
fn effectOf(collector: anytype, library: *prefab.Library, path: []const u8, effect: []const u8, line: ?u32) error{OutOfMemory}!void {
    var diag = serialization.Diag{};
    // A prefab that does not load is named by the prefabs' own check.
    const base = library.base(effect, &diag) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else {};
    const parts = base.world.entityCount();
    if (parts > cue_file.max_effect_parts) {
        return collector.add(.err, path, line, "its effect \"{s}\" has {d} entities, and an effect {d} at most: the cue is not played", .{ effect, parts, cue_file.max_effect_parts });
    }
    try hiddenLamp(collector, base, path, line);
}

/// **A lamp at the middle of an effect lights nothing.** That is the middle of
/// whoever the cue is about, and their own body stands all around it: every
/// one of its rays ends there while it casts shadows.
fn hiddenLamp(collector: anytype, base: *const prefab.Base, path: []const u8, line: ?u32) error{OutOfMemory}!void {
    const world = &base.world;
    const middle = hierarchy.worldTransform(world, base.root).position;
    for (world.entitiesWith(components.LightComponent)) |entity| {
        const light = world.getComponent(entity, components.LightComponent) orelse continue;
        if (light.kind == .directional or !light.cast_shadows) continue;
        if (math.length3(hierarchy.worldTransform(world, entity).position - middle)[0] >= inside) continue;
        return collector.add(.info, path, line, "the light \"{s}\" of its effect casts shadows from the middle of whoever the cue is about, so their own body hides it: set its cast_shadows to false, or raise it", .{world.getName(entity) orelse "?"});
    }
}

/// The line of a file `key` is written on.
fn lineOf(text: []const u8, comptime key: []const u8) ?u32 {
    const at = std.mem.indexOf(u8, text, "\"" ++ key ++ "\"") orelse return null;
    return @intCast(std.mem.countScalar(u8, text[0..at], '\n') + 1);
}

/// Whether a name plays something: a cue's file, a sound or a prefab that is
/// there.
pub fn exists(project: *const Project, name: []const u8) bool {
    var buffer: cue_file.PathBuffer = undefined;
    const path = switch (cue_file.kindOf(name)) {
        .file => cue_file.pathOf(&buffer, name) orelse return false,
        .sound, .prefab => name,
    };
    return project.exists(path);
}

test {
    _ = @import("cue_check_tests.zig");
}
