//! **What the quests do, step by step** (docs/STORY.md → "Quests"):
//!
//!   - `advance`, first of a step's stories: grants what was asked for, starts
//!     what starts by itself, and finishes the steps whose conditions hold;
//!   - `hear`, as a step's events are told: counts the ones a step waits for. What
//!     follows from it is `advance`'s, in the next step.
//!
//! How far each quest is stands in the `Quests`, in the world. Conditions are asked
//! every step rather than when something says that a variable changed, so it makes
//! no difference who writes one, or how.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const event_bus = @import("../components/event_bus.zig");
const control = @import("quest_control.zig");
const facts_mod = @import("facts.zig");
const file_mod = @import("quest_file.zig");
const log = @import("../util/log.zig").scoped(.story);

const World = world_mod.World;
const Entity = world_mod.Entity;
const quests_mod = components.quests_mod;
const Quest = quests_mod.Quest;
const Quests = quests_mod.Quests;
const Plan = file_mod.Plan;
const Deed = @import("deed.zig").Deed;
const Condition = @import("condition.zig").Condition;

/// The events a quest tells about itself, about the entity with the `Quests`:
/// `number` is the quest's, counted from 1 in its rows.
pub const start_event = "quest_start";
/// A step was done, or failed.
pub const step_event = "quest_step";
pub const done_event = "quest_done";
pub const fail_event = "quest_fail";

/// The world one step is about.
pub const Frame = struct {
    cache: *control.Cache,
    world: *World,
    bus: *event_bus.Bus,
    /// This machine is a guest in a match its host decides.
    guest: bool = false,

    fn known(self: *const Frame) facts_mod.Known {
        return .{ .world = self.world, .quests = self.cache };
    }

    /// The entity with the quests, when they are this machine's to run.
    fn mine(self: *const Frame) ?Entity {
        const entity = quests_mod.owner(self.world) orelse return null;
        return if (self.guest and self.world.hasComponent(entity, components.Replicated)) null else entity;
    }
};

pub fn isUsed(world: *const World) bool {
    return world.entitiesWith(Quests).len > 0;
}

/// **Before the conversations and the time lines**, the bus open.
pub fn advance(frame: *const Frame) void {
    const entity = frame.mine() orelse return;
    var index: usize = 0;
    // One of them may start another: it gets a row behind this one.
    while (rowOf(frame.world, entity, index) != null) : (index += 1) {
        const run: Run = .{ .frame = frame, .entity = entity, .index = index };
        run.step();
    }
}

fn rowOf(world: *const World, entity: Entity, index: usize) ?*const Quest {
    const quests = world.getComponent(entity, Quests) orelse return null;
    return if (index < quests.all().len) &quests.quests[index] else null;
}

/// One quest, in one step.
const Run = struct {
    frame: *const Frame,
    entity: Entity,
    index: usize,

    fn seen(self: *const Run) *const Quest {
        return rowOf(self.frame.world, self.entity, self.index).?;
    }

    fn row(self: *const Run) *Quest {
        return &self.frame.world.getComponentMut(self.entity, Quests).?.quests[self.index];
    }

    /// Whether there is such a condition, and it holds.
    fn holds(self: *const Run, condition: *const Condition) bool {
        if (condition.isEmpty()) return false;
        const known = self.frame.known();
        return condition.holds(known.facts());
    }

    /// Whether what happens now counts: always, when nothing is asked besides.
    fn counts(self: *const Run, condition: *const Condition) bool {
        return condition.isEmpty() or self.holds(condition);
    }

    fn tell(self: *const Run, event: []const u8) void {
        self.frame.bus.emitNamed(.custom, event, self.entity, @floatFromInt(self.index + 1));
    }

    fn perform(self: *const Run, deeds: []const Deed) void {
        if (deeds.len == 0) return;
        var buffer: [control.path_capacity]u8 = undefined;
        const doer: facts_mod.Doer = .{
            .world = self.frame.world,
            .bus = self.frame.bus,
            .quests = self.frame.cache,
            .entity = self.entity,
            .file = control.pathOf(&buffer, self.seen().getName()) orelse "",
        };
        doer.perform(deeds);
    }

    fn step(self: *const Run) void {
        const quest = self.seen();
        if (quest.wish == .none and quest.isOver()) return;
        const plan = control.planOf(self.frame.cache, quest.getName()) orelse {
            if (quest.wish != .none) self.row().wish = .none;
            return;
        };
        switch (quest.wish) {
            .none => {},
            .start => if (quest.state == .off or (quest.isOver() and plan.file.repeats)) self.begin() else self.grant(),
            .again => self.begin(),
            // What it gives is given once.
            .done, .fail => return if (quest.isOver()) self.grant() else self.finish(plan, if (quest.wish == .done) .done else .failed),
        }
        // By itself, once: what holds may go on holding for ever.
        if (self.seen().state == .off and plan.file.on.isEmpty() and self.holds(&plan.file.when)) self.begin();
        if (self.seen().state == .on) self.progress(plan);
    }

    fn grant(self: *const Run) void {
        self.row().wish = .none;
    }

    fn begin(self: *const Run) void {
        const quests = self.frame.world.getComponentMut(self.entity, Quests).?;
        const quest = &quests.quests[self.index];
        // What was done the last time; steps of a new one may be done already.
        if (quest.isOver() and quest.wish != .again) quest.forgetSteps();
        quest.wish = .none;
        quest.state = .on;
        quests.setTracked(quest.getName());
        self.tell(start_event);
    }

    /// Everything that is done or failed by now, one thing after the other: what
    /// one step does may be what the next waits for.
    fn progress(self: *const Run, plan: *const Plan) void {
        for (0..plan.file.steps.len + 1) |_| {
            if (self.holds(&plan.file.fail)) return self.finish(plan, .failed);
            var moved = false;
            for (plan.file.steps, 0..) |*wanted, index| {
                switch (self.judge(plan, wanted, index)) {
                    .stays => continue,
                    .done => {
                        self.row().setStep(index, quests_mod.step_done);
                        self.tell(step_event);
                        self.perform(wanted.do.list);
                    },
                    .failed => {
                        self.row().setStep(index, quests_mod.step_failed);
                        self.tell(step_event);
                        if (!wanted.optional) return self.finish(plan, .failed);
                    },
                }
                moved = true;
                // What it did may have ended or started this very quest.
                if (self.seen().wish != .none) return;
            }
            if (!moved) break;
        }
        if (plan.isFinished(self.seen())) self.finish(plan, .done);
    }

    const Verdict = enum { stays, done, failed };

    fn judge(self: *const Run, plan: *const Plan, wanted: *const file_mod.Step, index: usize) Verdict {
        const quest = self.seen();
        const code = quest.step(index);
        if (code == quests_mod.asked_to_end) return .done;
        if (code == quests_mod.asked_to_fail) return .failed;
        return if (plan.stateOf(quest, index) == .on) self.outcome(wanted, code) else .stays;
    }

    /// What becomes of a step that is there to do and has counted `code`.
    fn outcome(self: *const Run, wanted: *const file_mod.Step, code: u8) Verdict {
        if (self.holds(&wanted.fail)) return .failed;
        if (!wanted.isAsked()) return .stays;
        if (!wanted.on.isEmpty()) return if (code >= wanted.times) .done else .stays;
        if (!wanted.when.isEmpty() and !self.holds(&wanted.when)) return .stays;
        if (wanted.count.len > 0 and !self.hasReached(wanted)) return .stays;
        return .done;
    }

    fn hasReached(self: *const Run, wanted: *const file_mod.Step) bool {
        const number = components.variables_mod.getNumber(self.frame.world, wanted.count) orelse return false;
        return number >= wanted.to.?;
    }

    fn finish(self: *const Run, plan: *const Plan, how: quests_mod.State) void {
        {
            const quests = self.frame.world.getComponentMut(self.entity, Quests).?;
            const quest = &quests.quests[self.index];
            // What was promised was kept; what could have been done besides no
            // longer can.
            for (plan.file.steps, 0..) |*wanted, index| {
                if (plan.stateOf(quest, index) != .on) continue;
                const kept = how == .done and (wanted.isPromise() or !wanted.optional);
                quest.setStep(index, if (kept) quests_mod.step_done else quests_mod.step_failed);
            }
            quest.state = how;
            quest.wish = .none;
            // The tracker goes on to one that is still on: the last that was started.
            if (std.mem.eql(u8, quests.getTracked(), quest.getName())) {
                var other = quests.all().len;
                while (other > 0) {
                    other -= 1;
                    if (quests.quests[other].state != .on) continue;
                    quests.setTracked(quests.quests[other].getName());
                    break;
                }
            }
        }
        self.tell(if (how == .done) done_event else fail_event);
        if (how == .done) self.perform(plan.file.do.list);
    }

    // ─── What it hears ───────────────────────────────────────────────────────
    //
    // Everything that happens in one step of the game is told before the quests are
    // gone through again, and is one thing after the other all the same: what starts a
    // quest, what its first step waits for and what the second waits for may all come
    // at one moment. So a quest that was asked to begin counts as on, and a step that
    // had all it waits for as done.

    fn hear(self: *const Run, plan: *const Plan, event: *const event_bus.Event) void {
        const world = self.frame.world;
        if (!self.isOnFor(plan, event)) return;
        if (isIt(world, event, &plan.file.fail_on)) {
            _ = control.endRow(self.row(), .fail);
            return;
        }
        var there: ?Steps = null;
        for (plan.file.steps, 0..) |*wanted, index| {
            const loses = isIt(world, event, &wanted.fail_on);
            if (!loses and !isIt(world, event, &wanted.on)) continue;
            // Looked up before the first of them counts it: one thing that happens does
            // not finish two steps that come one after the other.
            if (there == null) there = self.stepsThere(plan);
            if (!there.?.isSet(index)) continue;
            if (loses) {
                self.row().setStep(index, quests_mod.asked_to_fail);
            } else if (self.counts(&wanted.when)) {
                self.row().setStep(index, @min(self.seen().step(index) + 1, quests_mod.max_times));
            }
        }
    }

    /// Whether the quest is on for what is told now. One that this very event starts is
    /// on from the next one.
    fn isOnFor(self: *const Run, plan: *const Plan, event: *const event_bus.Event) bool {
        const quest = self.seen();
        if (control.stateOf(quest) == .on) return true;
        const again = quest.isOver() and plan.file.repeats;
        if (quest.isOver() and !again) return false;
        switch (quest.wish) {
            // Over, and asked to start again: what comes now is the new one's.
            .start => {
                control.anew(self.row());
                return true;
            },
            .none => {},
            .again, .done, .fail => return false,
        }
        if (isIt(self.frame.world, event, &plan.file.on) and self.counts(&plan.file.when)) {
            if (again) control.anew(self.row()) else self.row().wish = .start;
        }
        return false;
    }

    const Steps = std.StaticBitSet(file_mod.max_steps);

    /// The steps that what happens now counts for.
    fn stepsThere(self: *const Run, plan: *const Plan) Steps {
        const quest = self.seen();
        var there: Steps = .empty;
        // Whether all the quest waits for before this step is done, or as good as.
        var reached = true;
        for (plan.file.steps, 0..) |*wanted, index| {
            const code = quest.step(index);
            const is_open = code <= quests_mod.max_times;
            there.setValue(index, is_open and (reached or plan.file.any_order or wanted.isPromise()));
            if (!reached or !wanted.isNeeded()) continue;
            reached = if (is_open) self.outcome(wanted, code) == .done else code == quests_mod.step_done or code == quests_mod.asked_to_end;
        }
        return there;
    }
};

/// **An event is told**: every quest that waits for it has it.
pub fn hear(frame: *const Frame, event: *const event_bus.Event) void {
    const entity = frame.mine() orelse return;
    var index: usize = 0;
    while (rowOf(frame.world, entity, index)) |quest| : (index += 1) {
        const plan = control.planOf(frame.cache, quest.getName()) orelse continue;
        if (!plan.hears) continue;
        const run: Run = .{ .frame = frame, .entity = entity, .index = index };
        run.hear(plan, event);
    }
}

/// Whether `event` is the one: its name, and whose it is when that matters. A variable
/// that changes is none: a quest asks what it holds, and a script that counts its waves
/// in a variable called `wave` and tells `wave` as well is heard once.
fn isIt(world: *const World, event: *const event_bus.Event, wanted: *const file_mod.Heard) bool {
    if (wanted.isEmpty() or event.kind == .variable or !std.mem.eql(u8, event.topic(), wanted.name)) return false;
    if (wanted.whose.len == 0) return true;
    if (!world.isAlive(event.source)) return false;
    if (world.getName(event.source)) |name| if (std.mem.eql(u8, name, wanted.whose)) return true;
    return components.volume.matchesTag(world, event.source, wanted.whose);
}

test {
    _ = @import("quest_runner_tests.zig");
}
