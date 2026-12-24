//! **What a story knows of the game, and what it does to it** (docs/STORY.md →
//! "Conditions", "What a line does"): the names of `condition.zig` read from a
//! running world, and the deeds of `deed.zig` done in one. Conversations and
//! quests both go through here, so a word means the same in either.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const event_bus = @import("../components/event_bus.zig");
const condition = @import("condition.zig");
const deed_mod = @import("deed.zig");
const quest_control = @import("quest_control.zig");
const timeline_control = @import("timeline_control.zig");
const log = @import("../util/log.zig").scoped(.story);

const variables = components.variables_mod;
const quests_mod = components.quests_mod;
const World = world_mod.World;
const Entity = world_mod.Entity;
const Fact = condition.Fact;

/// What a condition's name begins with when it asks about a quest.
pub const quest_word = "quest.";

/// The game as a condition asks about it.
pub const Known = struct {
    world: *const World,
    /// The quests' files, which know the steps by name.
    quests: *quest_control.Cache,

    pub fn facts(self: *const Known) condition.Facts {
        return .{ .ctx = self, .lookup = lookup };
    }

    fn lookup(ctx: *const anyopaque, name: []const u8) ?Fact {
        const self: *const Known = @ptrCast(@alignCast(ctx));
        if (std.mem.startsWith(u8, name, quest_word)) return self.quest(name[quest_word.len..]);
        const table = variables.tableConst(self.world) orelse return null;
        const row = table.get(name) orelse return null;
        return switch (row.kind) {
            .number => .{ .number = row.number },
            .flag => .{ .flag = row.flag },
            .text => .{ .text = row.getText() },
        };
    }

    /// `harbour` is what that quest is, `harbour.key` whether that step of it is
    /// done. One that nobody started is off, once there is a file of it.
    fn quest(self: *const Known, asked: []const u8) ?Fact {
        const dot = std.mem.findScalar(u8, asked, '.');
        const name = asked[0 .. dot orelse asked.len];
        const row = if (quests_mod.table(self.world)) |quests| (if (quests.find(name)) |index| &quests.quests[index] else null) else null;
        const plan = quest_control.planOf(self.quests, name) orelse return null;
        const step = dot orelse return .{ .state = if (row) |found| @tagName(quest_control.stateOf(found)) else "off" };
        const index = plan.find(asked[step + 1 ..]) orelse return null;
        return .{ .flag = if (row) |found| plan.stateOf(found, index) == .done else false };
    }
};

/// Whose doing it is.
pub const Doer = struct {
    world: *World,
    /// Open: the deeds of a step are heard in that step.
    bus: *event_bus.Bus,
    quests: *quest_control.Cache,
    /// Who the events are about.
    entity: Entity,
    /// The file that says so, for a warning.
    file: []const u8,

    /// Do what a line, an answer or a quest says, in order.
    pub fn perform(self: *const Doer, deeds: []const deed_mod.Deed) void {
        for (deeds) |*deed| self.one(deed);
    }

    fn one(self: *const Doer, deed: *const deed_mod.Deed) void {
        const world = self.world;
        switch (deed.*) {
            .set => |set| self.noted(set.name, switch (set.value) {
                .number => |number| variables.setNumber(world, set.name, number),
                .flag => |flag| variables.setFlag(world, set.name, flag),
                .text, .state => |text| variables.setText(world, set.name, text),
            }),
            .add => |add| self.noted(add.name, variables.addNumber(world, add.name, add.amount)),
            .emit => |emit| self.bus.emitNamed(.custom, emit.name, self.entity, emit.number),
            .play => |name| {
                const film = timeline_control.findOrMake(world, name) catch return self.refuse("can't play", name);
                timeline_control.play(world, film, .{});
            },
            .stop => |name| timeline_control.stop(world, timeline_control.find(world, name) orelse return),
            .skip => |name| timeline_control.skip(world, timeline_control.find(world, name) orelse return),
            .start => |name| {
                const quest = quest_control.nameOf(name);
                if (quest_control.planOf(self.quests, quest) == null) return self.refuse("no quest is called", quest);
                quest_control.start(world, quest, false) catch |err| self.refuse(@errorName(err), quest);
            },
            .done => |name| self.endQuest(name, .done),
            .fail => |name| self.endQuest(name, .fail),
        }
    }

    /// `harbour`, or one step of it: `harbour.key`.
    fn endQuest(self: *const Doer, asked: []const u8, comptime how: enum { done, fail }) void {
        const whole = quest_control.nameOf(asked);
        const dot = std.mem.findScalar(u8, whole, '.');
        const name = whole[0 .. dot orelse whole.len];
        const plan = quest_control.planOf(self.quests, name) orelse return self.refuse("no quest is called", name);
        const at = dot orelse {
            // One that is over stays what it is.
            _ = quest_control.end(self.world, name, if (how == .done) .done else .fail) catch |err| return self.refuse(@errorName(err), name);
            return;
        };
        const step = plan.find(whole[at + 1 ..]) orelse return self.refuse("no such step of a quest", whole);
        // One of a quest that is not on is not to be done.
        _ = quest_control.endStep(self.world, name, step, if (how == .done) .done else .fail);
    }

    /// A variable was written: whoever listens for it hears so.
    fn noted(self: *const Doer, name: []const u8, change: ?variables.Change) void {
        const written = change orelse return self.refuse("Variables has none called", name);
        self.bus.emitNamed(.variable, name, written.entity, written.number);
    }

    fn refuse(self: *const Doer, why: []const u8, name: []const u8) void {
        log.warn("{s}: {s} \"{s}\"", .{ self.file, why, name });
    }
};

test {
    _ = @import("facts_tests.zig");
}
