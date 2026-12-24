//! `zigame check` for what an action does beyond being pressed
//! (docs/PROJECT_FORMAT.md -> "Input map"): its trigger and time, its combo,
//! its chords, the shape of its stick, and the contexts it belongs to. Called
//! from `validate.zig` with its collector: `actions` once for the map,
//! `contextRow` and `contextNames` from the scene pass.
const std = @import("std");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const project_mod = @import("project.zig");
const action_map = @import("../runtime/action_map.zig");
const action_context = @import("../runtime/action_context.zig");
const action_extras = @import("../runtime/action_extras.zig");
const player_settings = @import("../runtime/player_settings.zig");
const trigger_feel = @import("../runtime/trigger_feel.zig");
const action_shape = @import("../runtime/action_shape.zig");
const asset_usage = @import("../assets/usage.zig");

const ActionMap = action_map.ActionMap;
const Action = action_map.Action;

/// Everything the map's actions and contexts can have wrong with them.
pub fn actions(collector: anytype, path: []const u8, map: *const ActionMap) error{OutOfMemory}!void {
    if (map.contexts.invalid) {
        try collector.add(.err, path, null, "input.contexts is up to {d} contexts, each a name of one word once, or {{\"name\": \"driving\", \"priority\": 1, \"on\": false, \"alone\": false, \"menus\": false}} with a priority of -{d} to {d}", .{ action_context.max_contexts, action_context.max_priority, action_context.max_priority });
    }
    try map.pads.check(collector, path);
    if (map.controls.invalid) {
        try collector.add(.err, path, null, "input.controls is the list of the actions a player has, up to {d} names: [\"Horizontal\", \"jump\"]", .{action_map.max_controls});
    }
    if (map.controls.unknown.len > 0) {
        try collector.add(.warn, path, null, "input.controls names \"{s}\", but no action is called that, so the player's page cannot list it", .{map.controls.unknown.slice()});
    }
    for (map.slice()) |*action| {
        if (action.getName().len == 0) continue;
        try refused(collector, path, map, action);
        try trigger(collector, path, map, action);
        try chords(collector, path, action);
        try hands(collector, path, action);
    }
    for (map.contexts.slice(), 0..) |*context, index| {
        if (context.alone) continue;
        const mark = action_context.bit(index);
        for (map.slice()) |*action| {
            if (action.contexts & mark != 0) break;
        } else try collector.add(.warn, path, null, "input.contexts \"{s}\": no action belongs to it, so turning it on changes nothing", .{context.name.slice()});
    }
}

/// The fields the file gave a value that cannot be.
fn refused(collector: anytype, path: []const u8, map: *const ActionMap, action: *const Action) error{OutOfMemory}!void {
    const name = action.getName();
    const trouble = action.trouble;
    if (trouble.trigger) try collector.add(.err, path, null, "input \"{s}\": trigger is press, tap, hold, double_tap, repeat, toggle or combo", .{name});
    if (trouble.time) try collector.add(.err, path, null, "input \"{s}\": seconds and delay are 0 to {d} (0 is the trigger's own time)", .{ name, action_map.max_seconds });
    if (trouble.combo) try collector.add(.err, path, null, "input \"{s}\": combo is 2 to {d} action names in order, {d} letters in all: [\"down\", \"right\", \"punch\"]", .{ name, action_map.max_combo, action_map.max_combo_len });
    if (trouble.shape) try collector.add(.err, path, null, "input \"{s}\": reach is {d} to 1, curve and mouse_curve {d} to {d}, mouse_scale 0 to {d}, round true or false", .{ name, action_shape.min_reach, action_shape.min_curve, action_shape.max_curve, action_shape.max_mouse_scale });
    if (trouble.label) try collector.add(.err, path, null, "input \"{s}\": label is text of up to {d} letters (or an @key of strings.json), and player is true or false", .{ name, action_map.max_name_len });
    if (trouble.feel) try collector.add(.err, path, null, "input \"{s}\": {s}", .{ name, trigger_feel.what_it_is });
    if (trouble.context) {
        var buffer: [512]u8 = undefined;
        try collector.add(.err, path, null, "input \"{s}\": contexts names one that input.contexts does not have ({s})", .{ name, contextNames(&map.contexts, &buffer) });
    }
}

/// What a controller feels and is felt doing, on an action that has none of it.
fn hands(collector: anytype, path: []const u8, action: *const Action) error{OutOfMemory}!void {
    const name = action.getName();
    var on_trigger = false;
    var tilted = false;
    for (action.slice()) |*binding| {
        if (binding.source != .axis or binding.isChord()) continue;
        on_trigger = on_trigger or player_settings.isTrigger(binding.main());
        tilted = tilted or action_shape.isMotion(binding.main());
    }
    if (!action.feel.isNone() and !on_trigger) {
        try collector.add(.warn, path, null, "input \"{s}\": feel is how a trigger pushes back, and this action has none: give it \"axes\": [\"righttrigger\"], or nobody feels it", .{name});
    }
    if (tilted and player_settings.isLook(action)) {
        try collector.add(.warn, path, null, "input \"{s}\": looking by turning the controller is each player's own choice (gyro.aim, docs/CONTROLS.md), and one bound here cannot be turned off: leave gyrox and gyroy out", .{name});
    }
}

/// A trigger that cannot do what it was given for.
fn trigger(collector: anytype, path: []const u8, map: *const ActionMap, action: *const Action) error{OutOfMemory}!void {
    const name = action.getName();
    if (action.kind == .axis and action.trigger != .press) {
        return collector.add(.err, path, null, "input \"{s}\": {s} is for a button, and this is an axis: give the action \"kind\": \"digital\", or another action the trigger", .{ name, @tagName(action.trigger) });
    }
    if (action.kind == .digital) {
        const shaped = action.round or action.curve != 1 or action.mouse_curve != 1 or action.mouse_scale != 1;
        if (shaped) try collector.add(.warn, path, null, "input \"{s}\": curve, round, mouse_scale and mouse_curve shape an axis, and this action is a button: they do nothing", .{name});
    }
    switch (action.trigger) {
        .press, .toggle => if (action.seconds != 0) try collector.add(.warn, path, null, "input \"{s}\": {s} has no time, so seconds does nothing", .{ name, @tagName(action.trigger) }),
        .combo => try comboSteps(collector, path, map, action),
        .tap, .hold, .double_tap, .repeat => {},
    }
    if (action.trigger != .repeat and action.delay != 0) try collector.add(.warn, path, null, "input \"{s}\": delay is for repeat, so it does nothing here", .{name});
    if (action.trigger != .press and action_map.isMenuAction(name)) {
        try collector.add(.warn, path, null, "input \"{s}\": a screen reads it as it is pressed; with {s} the menus answer late", .{ name, @tagName(action.trigger) });
    }
}

/// Every step of a combo is an action of this map.
fn comboSteps(collector: anytype, path: []const u8, map: *const ActionMap, action: *const Action) error{OutOfMemory}!void {
    const name = action.getName();
    if (action.combo.len == 0) {
        return collector.add(.err, path, null, "input \"{s}\": a combo needs its actions in order: \"combo\": [\"down\", \"right\", \"punch\"]", .{name});
    }
    if (action.binding_count != 0) try collector.add(.warn, path, null, "input \"{s}\": a combo is made of other actions, so its own keys and buttons do nothing", .{name});
    var steps = action_extras.comboSteps(action);
    while (steps.next()) |step| {
        var parts = std.mem.tokenizeScalar(u8, step, '+');
        while (parts.next()) |part| {
            const written = std.mem.trim(u8, part, " ");
            const wanted = if (written.len > 1 and written[0] == '-') written[1..] else written;
            const found = map.find(wanted) orelse {
                try collector.add(.err, path, null, "input \"{s}\": its combo names \"{s}\", and no action is called that", .{ name, wanted });
                continue;
            };
            if (found.trigger == .combo) {
                try collector.add(.err, path, null, "input \"{s}\": its combo names \"{s}\", which is a combo itself", .{ name, wanted });
            } else if (written.len != wanted.len and found.kind != .axis) {
                try collector.add(.err, path, null, "input \"{s}\": its combo names \"{s}\", the other end of an action that is a button and has one", .{ name, written });
            }
        }
    }
}

/// The inputs a chord holds are inputs there are.
fn chords(collector: anytype, path: []const u8, action: *const Action) error{OutOfMemory}!void {
    const name = action.getName();
    for (action.slice()) |*binding| {
        for (0..binding.cut_count) |index| {
            const held = binding.held(index);
            const known = switch (binding.source) {
                .key => true,
                .mouse, .button, .axis => action_map.isKnownMouse(held) or action_map.isKnownButton(held) or action_map.isKnownAxis(held),
            };
            if (!known) try collector.add(.err, path, null, "input \"{s}\": \"{s}\" holds \"{s}\", which is no button, stick or mouse button", .{ name, binding.getName(), held });
        }
    }
}

/// The contexts of an `InputContext` in a scene.
pub fn component(collector: anytype, rel: []const u8, label: []const u8, contexts: *const action_context.Contexts, found: *const components.InputContext) error{OutOfMemory}!void {
    inline for (.{ .{ "on", found.getOn() }, .{ "off", found.getOff() } }) |entry| {
        var names = std.mem.tokenizeAny(u8, entry[1], ", ");
        while (names.next()) |name| {
            if (contexts.find(name) == null) try collector.add(.err, rel, null, "{s}: InputContext.{s} names \"{s}\", which input.contexts in project.json does not have", .{ label, entry[0], name });
        }
    }
}

/// **Contexts nothing ever turns on.** One is turned on by its own `on` or
/// `menus`, an `InputContext`, an `enter_context` row or a script; when no file
/// of the project so much as names it, its actions never answer.
pub fn unreached(allocator: std.mem.Allocator, collector: anytype, path: []const u8, project: *const project_mod.Project, contexts: *const action_context.Contexts) error{OutOfMemory}!void {
    var missing: action_context.Set = 0;
    for (contexts.slice(), 0..) |*context, index| {
        if (!context.on and !context.menus) missing |= action_context.bit(index);
    }
    if (missing == 0) return;
    inline for (.{ .{ "scenes", ".json" }, .{ "prefabs", ".json" }, .{ "ui", ".json" }, .{ "scripts", ".lua" }, .{ "src", ".zig" } }) |place| {
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |name| allocator.free(name);
            names.deinit(allocator);
        }
        try asset_usage.listFiles(allocator, project, place[0], place[1], &names);
        for (names.items) |file| {
            const bytes = project.readFile(allocator, file, max_file_bytes) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            defer allocator.free(bytes);
            for (contexts.slice(), 0..) |*context, index| {
                if (std.ascii.findIgnoreCase(bytes, context.name.slice()) != null) missing &= ~action_context.bit(index);
            }
            if (missing == 0) return;
        }
    }
    for (contexts.slice(), 0..) |*context, index| {
        if (missing & action_context.bit(index) == 0) continue;
        try collector.add(.warn, path, null, "input.contexts \"{s}\": nothing turns it on (\"on\": true, an InputContext, an enter_context reaction or zigame.input.enter_context), so its actions never answer", .{context.name.slice()});
    }
}

/// Longest file read looking for a context's name.
const max_file_bytes: usize = 4 << 20;

/// The contexts there are, for a message.
fn contextNames(contexts: *const action_context.Contexts, buffer: []u8) []const u8 {
    if (contexts.count == 0) return "it names none";
    var writer: std.Io.Writer = .fixed(buffer);
    for (contexts.slice(), 0..) |*context, index| {
        writer.print("{s}{s}", .{ if (index == 0) "" else ", ", context.name.slice() }) catch break;
    }
    return writer.buffered();
}

test {
    _ = @import("input_check_tests.zig");
}
