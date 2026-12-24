//! `zigame check` for the input actions a scene waits for: the one that works a
//! `Switch` somebody has to use, and the one that skips a `Timeline`. A project
//! with an `input` of its own has the actions it lists and none of the built-in
//! ones (docs/PROJECT_FORMAT.md → "Input map"), so a switch left on `interact`
//! there is one nobody can use, and the game does not say why.
//!
//! Called from `validate.zig`'s scene pass with its collector.
const std = @import("std");
const action_map = @import("../runtime/action_map.zig");
const components = @import("../components/mod.zig");
const labelOf = @import("layer_check.zig").labelOf;
const manifest_mod = @import("manifest.zig");
const Nearest = @import("../util/nearest_name.zig").Nearest;
const project_mod = @import("project.zig");
const world_mod = @import("../ecs/world.zig");

const ActionMap = action_map.ActionMap;
const Allocator = std.mem.Allocator;
const World = world_mod.World;

/// The most actions a message lists.
const max_listed = 8;

/// Ask the project's input map for every action `world` waits for. `collector` has
/// `add(severity, path, line, comptime fmt, args)`.
pub fn check(allocator: Allocator, collector: anytype, project: *const project_mod.Project, world: *const World, rel: []const u8) error{OutOfMemory}!void {
    const switches = world.entitiesWith(components.Switch);
    const films = world.entitiesWith(components.Timeline);
    if (switches.len + films.len == 0) return;
    const bytes = project.readFile(allocator, manifest_mod.file_name, 1 << 20) catch return;
    defer allocator.free(bytes);
    var map = action_map.fromManifestJson(allocator, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A manifest that is not JSON is told once, with the manifest.
        error.Malformed => return,
    };
    defer map.deinit();
    for (switches) |entity| {
        const found = world.getComponent(entity, components.Switch).?;
        if (found.trigger != .interact) continue;
        try ask(collector, &map, world, entity, rel, "Switch.action", found.getAction(), "use");
    }
    for (films) |entity| {
        const film = world.getComponent(entity, components.Timeline).?;
        if (film.skip == .no) continue;
        try ask(collector, &map, world, entity, rel, "Timeline.skip_action", film.getSkipAction(), "skip");
    }
}

fn ask(collector: anytype, map: *const ActionMap, world: *const World, entity: world_mod.Entity, rel: []const u8, comptime field: []const u8, action: []const u8, comptime verb: []const u8) error{OutOfMemory}!void {
    if (isThere(map, action)) return;
    var label_buffer: [96]u8 = undefined;
    var names_buffer: [320]u8 = undefined;
    try collector.add(.warn, rel, null, "{s}: " ++ field ++ " is \"{s}\", which is no action of the project's input map, so nobody can " ++ verb ++ " it{s}", .{
        labelOf(world, entity, &label_buffer), action, others(map, action, &names_buffer),
    });
}

/// Whether the map has `name`, or has it for a hand of the keyboard (`p1_interact`).
fn isThere(map: *const ActionMap, name: []const u8) bool {
    if (name.len == 0) return false;
    if (map.find(name) != null) return true;
    var buffer: [action_map.max_name_len * 2]u8 = undefined;
    for (0..map.hand_count) |hand| {
        const prefixed = std.fmt.bufPrint(&buffer, "{s}{s}", .{ map.handPrefix(hand), name }) catch continue;
        if (map.find(prefixed) != null) return true;
    }
    return false;
}

/// The action that was probably meant, or the first there are to choose from.
fn others(map: *const ActionMap, name: []const u8, buffer: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    var nearest: Nearest = .init(name);
    for (map.slice()) |*action| if (!isMenus(action.getName())) nearest.consider(action.getName());
    if (nearest.best) |best| {
        writer.print(" (did you mean \"{s}\"?)", .{best}) catch {};
        return writer.buffered();
    }
    var listed: usize = 0;
    for (map.slice()) |*action| {
        if (isMenus(action.getName())) continue;
        if (listed == max_listed) {
            writer.writeAll(", …") catch {};
            break;
        }
        const before = writer.end;
        writer.print("{s}{s}", .{ if (listed == 0) "; it has " else ", ", action.getName() }) catch {
            writer.end = before;
            break;
        };
        listed += 1;
    }
    return writer.buffered();
}

/// One of the menus' own: every project has them, and nothing in a scene is for them.
fn isMenus(name: []const u8) bool {
    return std.mem.startsWith(u8, name, action_map.defaults.ui_prefix);
}

test {
    _ = @import("action_check_tests.zig");
}
