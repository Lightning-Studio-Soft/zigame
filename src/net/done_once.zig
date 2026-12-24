//! **Done once** (docs/NETWORKING.md → "Predicted actions"). The host's own
//! rules work a client's gun, plate, lever and coin from that client's keys
//! and from where its player stands, as they do for everybody. That client's
//! machine asks for the same shot, pull or coin with an action, so that its
//! player sees it at once. Whichever of the two comes first does it, and this
//! is how the other knows that it is done.
//!
//! So a gun a rule of the host's handed out works for a player whose machine
//! was never told of it, and one that both know of fires in the tick its key
//! went down, once.
//!
//! It knows no Session: `HostActions` holds it, the behaviours ask it through
//! `Context.Actions`, the engine's handlers (`ops/action_handlers.zig`) too.
const std = @import("std");
const reactions = @import("../components/reactions.zig");
const EntityRef = @import("../ecs/entity_ref.zig").EntityRef;
const World = @import("../ecs/world.zig").World;

const Allocator = std.mem.Allocator;
const Entity = @import("../ecs/sparse_set.zig").Entity;
pub const What = reactions.Context.Actions.What;

/// Ticks a rule leaves the next shot of a gun to a player whose machine asked
/// for the last one: it may be ready there a tick later, or its word be late.
pub const patience: u8 = 8;
/// Ticks after an action about a plate in which whoever arrives on it is the
/// one the action told of.
pub const arrival_ticks: u64 = 30;
/// Ticks after a rule saw somebody arrive in which an action still tells of
/// that arrival and not of the next.
const word_ticks: u64 = 8;
/// Ticks what was done is remembered, at least.
const kept_ticks: u64 = 120;

/// Who did it.
const By = enum {
    /// The host's rule, and no action has been for it yet.
    rule,
    /// An action, and no rule has seen it yet.
    action,
    /// One did it and the other came to it.
    both,
};

const Doing = struct {
    what: What,
    slot: u8,
    thing: EntityRef,
    /// The tick it was done in, by either, and until which it is remembered.
    at: u64,
    until: u64,
    by: By,
    /// (a shot) Ticks the rule has left the next one to an action.
    waited: u8 = 0,
    /// (a pull) The first tick since in which they pulled no longer: the next
    /// pull is of a later one.
    let_go: ?u64 = null,
    /// What the rule made: a bullet.
    made: ?EntityRef = null,
};

pub const DoneOnce = struct {
    allocator: Allocator,
    doings: std.ArrayList(Doing) = .empty,

    pub fn init(allocator: Allocator) DoneOnce {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *DoneOnce) void {
        self.doings.deinit(self.allocator);
    }

    fn find(self: *DoneOnce, what: What, slot: u8, thing: EntityRef) ?*Doing {
        for (self.doings.items) |*doing| {
            if (doing.what == what and doing.slot == slot and doing.thing.eql(thing)) return doing;
        }
        return null;
    }

    fn put(self: *DoneOnce, doing: Doing) void {
        if (self.find(doing.what, doing.slot, doing.thing)) |found| {
            found.* = doing;
        } else self.doings.append(self.allocator, doing) catch {};
    }

    // ─── The host's rules ───────────────────────────────────────────────

    /// Whether a rule is to do it in tick `now` for `slot`'s player: not when
    /// an action has done the same, or is about to.
    pub fn isToDo(self: *DoneOnce, what: What, slot: u8, thing: EntityRef, now: u64) bool {
        const doing = self.find(what, slot, thing) orelse return true;
        switch (what) {
            .take => return true,
            .shot => {
                if (doing.by == .rule) return true;
                doing.waited += 1;
                if (doing.waited <= patience) return false;
                // Their machine asks no more: it no longer has the gun, or
                // not as the host has it.
                doing.by = .rule;
                return true;
            },
            .pull => {
                if (doing.let_go != null) return true;
                doing.by = .both;
                return false;
            },
            .step => {
                if (doing.by != .action or now -| doing.at > arrival_ticks) return true;
                doing.by = .both;
                return false;
            },
        }
    }

    /// A rule did it in tick `now`, and `made` came of it. `period`: ticks
    /// from one shot of a gun to the next.
    pub fn byRule(self: *DoneOnce, what: What, slot: u8, thing: EntityRef, now: u64, period: u64, made: ?EntityRef) void {
        self.put(.{ .what = what, .slot = slot, .thing = thing, .at = now, .until = now + @max(kept_ticks, period), .by = .rule, .made = made });
    }

    // ─── The actions ────────────────────────────────────────────────────

    /// What of a rule's an action turned out to be: what it made, and when.
    pub const Claimed = struct { made: ?EntityRef, at: u64 };

    /// **An action started in tick `tick` asks for it**: null when it is not
    /// done yet, else it is this action's as well from now on.
    pub fn claim(self: *DoneOnce, what: What, slot: u8, thing: EntityRef, tick: u64, period: u64) ?Claimed {
        const doing = self.find(what, slot, thing) orelse return null;
        const done = switch (what) {
            .take => true,
            .shot => doing.by == .rule and @max(tick, doing.at) - @min(tick, doing.at) < period,
            .pull => if (doing.let_go) |let_go| tick <= let_go else true,
            .step => switch (doing.by) {
                .rule => tick <= doing.at + word_ticks,
                .action => tick <= doing.at + arrival_ticks,
                .both => false,
            },
        };
        if (!done) return null;
        const claimed = Claimed{ .made = doing.made, .at = doing.at };
        doing.made = null;
        if (doing.by == .rule) doing.by = .both;
        if (what == .shot) {
            // The gun keeps their machine's time from here on.
            doing.at = tick;
            doing.until = tick + @max(kept_ticks, period);
            doing.waited = 0;
        }
        return claimed;
    }

    /// Whether the gun may be fired again in tick `tick`.
    pub fn isReady(self: *DoneOnce, slot: u8, gun: EntityRef, tick: u64, period: u64) bool {
        const last = self.find(.shot, slot, gun) orelse return true;
        return tick >= last.at + period;
    }

    /// An action started in tick `tick` did it.
    pub fn byAction(self: *DoneOnce, what: What, slot: u8, thing: EntityRef, tick: u64, period: u64) void {
        self.put(.{ .what = what, .slot = slot, .thing = thing, .at = tick, .until = tick + @max(kept_ticks, period), .by = .action });
    }

    /// What `slot`'s player did last with a thing of id `id` that has gone
    /// since. What the match's own host knew by its birth, a run of the match
    /// anew asks by this: a birth is another number there.
    pub fn gone(self: *const DoneOnce, world: *const World, slot: u8, id: Entity) ?EntityRef {
        var index = self.doings.items.len;
        while (index > 0) {
            index -= 1;
            const doing = &self.doings.items[index];
            if (doing.slot == slot and doing.thing.entity == id and !doing.thing.isAlive(world)) return doing.thing;
        }
        return null;
    }

    // ─── From tick to tick ──────────────────────────────────────────────

    /// Whether `slot`'s player still has the key of `lever` down, and with
    /// `inside` stands in its box.
    pub const Pulling = struct {
        ctx: *anyopaque,
        call: *const fn (ctx: *anyopaque, slot: u8, lever: EntityRef, inside: bool) bool,
    };

    /// Tick `now` begins.
    pub fn begin(self: *DoneOnce, now: u64, pulling: Pulling) void {
        var index: usize = 0;
        while (index < self.doings.items.len) {
            const doing = &self.doings.items[index];
            // Who an action told of may not stand there yet, as the host has it.
            if (doing.what == .pull and doing.let_go == null and !pulling.call(pulling.ctx, doing.slot, doing.thing, doing.by != .action)) doing.let_go = now;
            if (now <= doing.until) index += 1 else _ = self.doings.orderedRemove(index);
        }
    }

    /// `slot` is somebody else's from now on, or nobody's.
    pub fn forget(self: *DoneOnce, slot: u8) void {
        var index: usize = 0;
        while (index < self.doings.items.len) {
            if (self.doings.items[index].slot != slot) index += 1 else _ = self.doings.orderedRemove(index);
        }
    }
};

test {
    _ = @import("done_once_tests.zig");
}
