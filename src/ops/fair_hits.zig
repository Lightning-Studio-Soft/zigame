//! **A player's shots and blades, judged as that player saw the others**
//! (docs/NETWORKING.md → "Fair hits", the project's `net.fair_hits`): the hook
//! `Projectile` and `Hitbox` ask on a state-sync host (`reactions.Context.meet`)
//! and the `net/judge.zig` that answers. A query of a script asks the same
//! judge by itself (`as_seen_by`).
//!
//! A blow is a player's when an action of theirs made it (a shot, the prefab a
//! cast spawned), when who fired it is under their `PlayerSlot`, or when it is
//! itself. An action a lost packet held up fires later on the host than on its
//! player's screen, so for what it made the host looks back by that much more.
const std = @import("std");
const ops_mod = @import("ops.zig");
const reactions = @import("../components/reactions.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const host_actions = @import("../net/host_actions.zig");
const lag_comp = @import("../net/lag_comp.zig");
const Judge = @import("../net/judge.zig").Judge;

const Session = ops_mod.Session;
const Entity = sparse_set.Entity;
const Blow = reactions.Context.Blow;

/// Parents looked at for whose a thing is.
const max_depth: usize = 16;

/// The hook, on a host whose project judges this way; else null.
pub fn behaviourHook(self: *Session) ?reactions.Context.Judges {
    const host = hostOf(self) orelse return null;
    if (host.history.?.fair == null) return null;
    return .{ .ctx = self, .meet = meet };
}

/// What decides about the clients' actions while a host steps.
fn hostOf(self: *Session) ?*host_actions.HostActions {
    return switch (self.actions.side) {
        .host => |host| if (host.history != null) host else null,
        .alone, .client => null,
    };
}

fn meet(ctx: *anyopaque, blow: *const Blow, out: []Entity) ?usize {
    const self: *Session = @ptrCast(@alignCast(ctx));
    const host = hostOf(self) orelse return null;
    const made = madeBy(host, self, blow.entity);
    const slot = if (made) |one| one.slot else @max(lag_comp.slotOf(&self.world, blow.striker), lag_comp.slotOf(&self.world, blow.entity));
    if (slot == 0) return null;
    const before = host.lookBackMore(slot, if (made) |one| one.late else 0);
    defer _ = host.lagFor(slot, before);
    // Out of memory for the past: the present is the next best answer.
    var judge = (Judge.open(host.history, &self.world, self.physics, slot) catch return null) orelse return null;
    return judge.standing(if (blow.flies) .projectile else .hitbox, blow.box, blow.tag, blow.from, blow.entity, out);
}

/// The action that made `entity`, or what it is under.
fn madeBy(host: *const host_actions.HostActions, self: *const Session, entity: Entity) ?host_actions.Made {
    var current: ?Entity = entity;
    for (0..max_depth) |_| {
        const here = current orelse return null;
        if (host.madeBy(&self.world, here)) |made| return made;
        current = self.world.getParent(here);
    }
    return null;
}

test {
    _ = @import("fair_hits_tests.zig");
}
