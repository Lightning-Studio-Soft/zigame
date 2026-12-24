//! **Starting, finishing and failing a quest from the game** (docs/STORY.md →
//! "Quests"): what a script, a reaction row, a line of a conversation and another
//! quest all call. Each only leaves a wish in the `Quests`; the runner grants it
//! in the next step.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const file_mod = @import("quest_file.zig");
const story_cache = @import("story_cache.zig");

const World = world_mod.World;
const quests_mod = components.quests_mod;
const Quest = quests_mod.Quest;
const State = quests_mod.State;
const Plan = file_mod.Plan;
const StepState = file_mod.StepState;

pub const Cache = story_cache.Cache(Plan, file_mod);

/// Longest path of a quest's file.
pub const path_capacity: usize = file_mod.folder.len + 1 + quests_mod.max_name_len + file_mod.extension.len;

pub const Error = error{
    OutOfMemory,
    /// A quest has no name, or a longer one than a row keeps.
    BadName,
    /// The scene has as many quests as it can hold.
    Full,
};

/// `harbour`, also for `quests/harbour.quest.json`.
pub fn nameOf(text: []const u8) []const u8 {
    if (!std.mem.endsWith(u8, text, file_mod.extension)) return text;
    const first = if (std.mem.findScalarLast(u8, text, '/')) |slash| slash + 1 else 0;
    return text[first .. text.len - file_mod.extension.len];
}

/// Where the quest called `name` is written; null for one too long to have a row.
pub fn pathOf(buffer: *[path_capacity]u8, name: []const u8) ?[]const u8 {
    if (name.len == 0 or name.len > quests_mod.max_name_len) return null;
    return std.fmt.bufPrint(buffer, "{s}/{s}{s}", .{ file_mod.folder, name, file_mod.extension }) catch unreachable;
}

/// The file of the quest called `name`; null when it will not read.
pub fn planOf(cache: *Cache, name: []const u8) ?*const Plan {
    var buffer: [path_capacity]u8 = undefined;
    return cache.get(pathOf(&buffer, name) orelse return null);
}

/// Start it. One that is on goes on as it is, and one that is over stays so,
/// unless its file says `repeats`; `again` starts it from its first step whatever
/// it is.
pub fn start(world: *World, name: []const u8, again: bool) Error!void {
    if (name.len == 0 or name.len > quests_mod.max_name_len) return error.BadName;
    const quests = try quests_mod.tableOrMake(world);
    const index = quests.take(name) orelse return error.Full;
    const quest = &quests.quests[index];
    if (again) return anew(quest);
    // Its end was asked for and is still to come, with what it gives: it is over.
    if (quest.wish == .done or quest.wish == .fail) return;
    if (quest.wish != .again) quest.wish = .start;
}

/// From its first step, whatever it is.
pub fn anew(quest: *Quest) void {
    quest.wish = .again;
    // Forgotten here rather than when it begins: a step may be finished before.
    quest.forgetSteps();
}

pub const End = enum { done, fail };

/// Finish it, or fail it, whatever its steps say; false for one that is over: what
/// it gives is given once.
pub fn end(world: *World, name: []const u8, how: End) Error!bool {
    if (name.len == 0 or name.len > quests_mod.max_name_len) return error.BadName;
    const quests = try quests_mod.tableOrMake(world);
    const index = quests.take(name) orelse return error.Full;
    return endRow(&quests.quests[index], how);
}

/// `end`, for whoever has its row.
pub fn endRow(quest: *Quest, how: End) bool {
    switch (stateOf(quest)) {
        .done, .failed => return false,
        .off, .on => {},
    }
    // It was to begin again: the end that is asked for is the new one's.
    if (quest.isOver()) quest.reset();
    quest.wish = switch (how) {
        .done => .done,
        .fail => .fail,
    };
    return true;
}

/// Finish step `step` of it, or fail it: false when the quest is not on, or that
/// step is over already. A step that is still to come counts as done when the
/// quest gets there.
pub fn endStep(world: *World, name: []const u8, step: usize, how: enum { done, fail }) bool {
    const seen = quests_mod.table(world) orelse return false;
    const index = seen.find(name) orelse return false;
    const quest = &seen.quests[index];
    if (!isStarted(quest) or quest.step(step) >= quests_mod.asked_to_fail) return false;
    quests_mod.tableMut(world).?.quests[index].setStep(step, switch (how) {
        .done => quests_mod.asked_to_end,
        .fail => quests_mod.asked_to_fail,
    });
    return true;
}

/// Show it in the tracker; an empty name shows none.
pub fn track(world: *World, name: []const u8) void {
    const seen = quests_mod.table(world) orelse return;
    if (std.mem.eql(u8, seen.getTracked(), name)) return;
    quests_mod.tableMut(world).?.setTracked(name);
}

/// What the quest is, with what was asked of it counted as done: a script that
/// starts one finds it on at once.
pub fn stateOf(quest: *const Quest) State {
    return switch (quest.wish) {
        .none => quest.state,
        .start => if (quest.state == .off) .on else quest.state,
        .again => .on,
        .done => .done,
        .fail => .failed,
    };
}

fn isStarted(quest: *const Quest) bool {
    return stateOf(quest) == .on;
}

test {
    _ = @import("quest_control_tests.zig");
}
