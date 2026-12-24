//! **Starting and stopping a conversation from the game** (docs/STORY.md →
//! "Talk"): what a reaction row, a script, a time line and the engine's own
//! doors all call. Each only writes the `Talk`; the runner does the rest in the
//! next step.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const file_mod = @import("talk_file.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const Talk = components.Talk;

const by_name = @import("by_name.zig").ByName(Talk, file_mod);
pub const Error = @import("by_name.zig").Error;
pub const pathOf = by_name.pathOf;
pub const find = by_name.find;
pub const findOrMake = by_name.findOrMake;

/// The conversation `name` for whoever asks for it: the one the scene has of
/// that name or that file, else `asker` itself, given a `Talk`. One that speaks
/// something else now is left to it, and a new entity made.
pub fn findOrGive(world: *World, asker: Entity, name: []const u8) Error!Entity {
    if (find(world, name)) |entity| return entity;
    if (world.getComponent(asker, Talk)) |own| if (own.state != .off) return findOrMake(world, name);
    var buffer: [@import("by_name.zig").path_capacity]u8 = undefined;
    const path = pathOf(&buffer, name) orelse return error.NameTooLong;
    var talk: Talk = .{};
    talk.setFile(path);
    world.setComponent(asker, Talk, talk) catch return error.OutOfMemory;
    return asker;
}

/// Speak it from the top, or from line `first` on. One that is spoken now goes
/// on as it is, unless `first` says where.
pub fn start(world: *World, entity: Entity, first: ?usize) void {
    const talk = world.getComponentMut(entity, Talk) orelse return;
    if (talk.state == .on and first == null) return;
    talk.state = .on;
    talk.line = -1 - @as(i32, @intCast(@min(first orelse 0, file_mod.max_lines)));
    talk.time = 0;
    talk.hurried = false;
    talk.forgetHurry();
}

/// End it where it is: nothing more is said, and the picture is the player's.
pub fn stop(world: *World, entity: Entity) void {
    const talk = world.getComponentMut(entity, Talk) orelse return;
    talk.state = .off;
}

/// On to the next answer to give, or to its end, everything on the way done.
pub fn hurry(world: *World, entity: Entity) void {
    const talk = world.getComponentMut(entity, Talk) orelse return;
    if (talk.state == .on) talk.hurried = true;
}

/// Give player `player` (from 0) their answer, or say that they are done with a
/// line that has none. False when it is not on, or that answer is not offered.
pub fn answer(world: *World, entity: Entity, player: usize, choice: ?u8) bool {
    const talk = world.getComponentMut(entity, Talk) orelse return false;
    if (talk.current() == null or player >= components.talk_mod.max_players) return false;
    if (talk.offered != 0) {
        const picked = choice orelse return false;
        if (!talk.isOffered(picked)) return false;
        talk.setFocus(player, picked);
        talk.picked[player] = picked;
    } else if (choice != null) return false;
    talk.ready |= @as(i32, 1) << @intCast(player);
    return true;
}

/// Whether the conversation `name` is on.
pub fn isOn(world: *const World, name: []const u8) bool {
    const talk = world.getComponent(find(world, name) orelse return false, Talk) orelse return false;
    return talk.state == .on;
}

test {
    _ = @import("talk_control_tests.zig");
}
