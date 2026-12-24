//! **Quests** — how far each of the game's quests is (docs/STORY.md →
//! "Quests"). What a quest is, and what its steps wait for, is in its file,
//! `quests/<name>.quest.json`; this is what a save, a rollback and a player who
//! joins late need of it.
//!
//! One a scene, on the entity called `Game` beside its `Variables`; a scene
//! without one gets it with the first quest that is started, on an entity of its
//! own. The lowest id counts when there are two.
//!
//! A quest has a row here once the scene lists it or somebody started it. Only
//! `story/quest_runner.zig` takes one on or ends it: a script, a reaction row or
//! a line of a conversation leaves a `wish`, and the runner grants it at the start
//! of the next step. So what a quest does is done in one place, once, and not
//! again because a save was loaded.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const world_mod = @import("../ecs/world.zig");
const ui_common = @import("ui_common.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;
pub const World = world_mod.World;
pub const Entity = world_mod.Entity;

/// How many quests one scene may hold, those that are over included.
pub const capacity: usize = 64;
/// Longest quest name (its file's).
pub const max_name_len: usize = 31;
/// Most steps one quest has.
pub const max_steps: usize = 32;

pub const State = enum(u8) {
    /// Not started. One whose file says when it starts by itself waits for that.
    off = 0,
    on = 1,
    done = 2,
    failed = 3,
};

/// What somebody asked of a quest, until the next step grants it.
pub const Wish = enum(u8) {
    none = 0,
    /// Start it, unless it is on or over; one that `repeats` starts again.
    start = 1,
    /// Start it from its first step, whatever it is now.
    again = 2,
    done = 3,
    fail = 4,
};

/// A step is one byte: how often its event was heard, up to `max_times`, or one
/// of these.
pub const max_times: u8 = 250;
pub const asked_to_fail: u8 = 252;
pub const asked_to_end: u8 = 253;
pub const step_failed: u8 = 254;
pub const step_done: u8 = 255;

/// One quest, and how far it is.
pub const Quest = struct {
    name: [max_name_len + 1]u8 = @splat(0),
    name_len: u8 = 0,
    state: State = .off,
    /// Two hex digits a step, in the file's order; missing ones are 00.
    steps: [max_steps * 2 + 1]u8 = @splat(0),
    steps_len: u8 = 0,
    wish: Wish = .none,

    pub fn getName(self: *const Quest) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn setName(self: *Quest, text: []const u8) void {
        ui_common.setString(&self.name, &self.name_len, text);
    }

    /// What step `index` is at. A text somebody edited says less, and breaks
    /// nothing.
    pub fn step(self: *const Quest, index: usize) u8 {
        const at = index * 2;
        if (at + 2 > self.steps_len) return 0;
        return std.fmt.parseInt(u8, self.steps[at..][0..2], 16) catch 0;
    }

    pub fn setStep(self: *Quest, index: usize, code: u8) void {
        if (index >= max_steps) return;
        const end = index * 2 + 2;
        while (self.steps_len < end) : (self.steps_len += 1) self.steps[self.steps_len] = '0';
        _ = std.fmt.bufPrint(self.steps[end - 2 .. end], "{x:0>2}", .{code}) catch unreachable;
    }

    /// Back to where no step was taken.
    pub fn forgetSteps(self: *Quest) void {
        self.steps = @splat(0);
        self.steps_len = 0;
    }

    /// As if it had never been started.
    pub fn reset(self: *Quest) void {
        self.forgetSteps();
        self.state = .off;
        self.wish = .none;
    }

    pub fn isOver(self: *const Quest) bool {
        return self.state == .done or self.state == .failed;
    }
};

pub const Quests = struct {
    quests: [capacity]Quest = @splat(.{}),
    quest_count: u8 = 0,
    /// The one the tracker shows.
    tracked: [max_name_len + 1]u8 = @splat(0),
    tracked_len: u8 = 0,
    /// The engine's own tracker shows it, unless the game has a screen called
    /// `tracker`.
    tracker: bool = true,

    /// Every quest there is a row for.
    pub fn all(self: *const Quests) []const Quest {
        return self.quests[0..@min(self.quest_count, capacity)];
    }

    /// The row of the quest called `name`, or null.
    pub fn find(self: *const Quests, name: []const u8) ?usize {
        for (self.all(), 0..) |*quest, index| {
            if (std.mem.eql(u8, quest.getName(), name)) return index;
        }
        return null;
    }

    /// The row of the quest called `name`, a new one when it has none; null when
    /// there is no room, or no such name.
    pub fn take(self: *Quests, name: []const u8) ?usize {
        if (name.len == 0 or name.len > max_name_len) return null;
        if (self.find(name)) |index| return index;
        if (self.quest_count >= capacity) return null;
        const index = self.quest_count;
        self.quests[index] = .{};
        self.quests[index].setName(name);
        self.quest_count += 1;
        return index;
    }

    pub fn getTracked(self: *const Quests) []const u8 {
        return self.tracked[0..self.tracked_len];
    }

    pub fn setTracked(self: *Quests, name: []const u8) void {
        ui_common.setString(&self.tracked, &self.tracked_len, name);
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "tracked", .display_name = "Tracked", .field_type = .string, .len_field = "tracked_len", .omit_default = true, .tooltip = "The quest the tracker shows: the one that was started last, unless the game says otherwise." },
    .{ .name = "tracker", .display_name = "Tracker", .field_type = .bool, .presentation = true, .omit_default = true, .tooltip = "Show the tracked quest and its steps on the engine's own screen. A game with a screen called tracker gets that one filled instead." },
};

const quest_fields = [_]FieldDescriptor{
    .{ .name = "name", .display_name = "Name", .field_type = .string, .len_field = "name_len", .tooltip = "The quest: quests/<name>.quest.json." },
    .{ .name = "state", .display_name = "State", .field_type = .enum_field, .omit_default = true, .tooltip = "off waits for what starts it; on in a scene starts it with the game; done and failed are over." },
    .{ .name = "steps", .display_name = "Steps", .field_type = .string, .len_field = "steps_len", .omit_default = true, .tooltip = "How far each step is, two hex digits each: how often its event was heard, fe failed, ff done. Set by the engine." },
    .{ .name = "wish", .display_name = "Wish", .field_type = .enum_field, .omit_default = true, .tooltip = "What was asked of it, granted in the next step. Set by the engine." },
};

pub const rows = [_]RowsDescriptor{
    .{
        .name = "quests",
        .display_name = "Quests",
        .row_name = "Quest",
        .count_field = "quest_count",
        .fields = &quest_fields,
        .tooltip = "The quests of this scene. One whose file says when it starts by itself has to be listed; any other gets its row when it is started.",
    },
};

pub const meta = component_meta.describeWithRows(Quests, .{
    .name = "Quests",
    .also = "mission objective goal task tracker journal story",
    .category = "Game",
    .description = "How far each quest is: quests/<name>.quest.json says what its steps wait for. One per scene; saved with the game, and on the screen by itself.",
}, &fields, &rows);

// ─── Finding them ────────────────────────────────────────────────────────────

/// The entity with the scene's `Quests`, or null: always the lowest id.
pub fn owner(world: *const World) ?Entity {
    var found: ?Entity = null;
    for (world.entitiesWith(Quests)) |entity| {
        if (found == null or entity < found.?) found = entity;
    }
    return found;
}

/// The scene's quests, or null when it has none.
pub fn table(world: *const World) ?*const Quests {
    return world.getComponent(owner(world) orelse return null, Quests);
}

pub fn tableMut(world: *World) ?*Quests {
    return world.getComponentMut(owner(world) orelse return null, Quests);
}

/// The scene's quests; one without any gets them on an entity of their own, as a
/// time line does that is started by its name: that one a match can send to its
/// guests (docs/NETWORKING.md → "Stories in a match").
pub fn tableOrMake(world: *World) error{OutOfMemory}!*Quests {
    if (tableMut(world)) |quests| return quests;
    const entity = world.createNamedEntity("Quests") catch return error.OutOfMemory;
    world.setComponent(entity, Quests, .{}) catch return error.OutOfMemory;
    return world.getComponentMut(entity, Quests) orelse error.OutOfMemory;
}

test {
    _ = @import("quests_tests.zig");
}
