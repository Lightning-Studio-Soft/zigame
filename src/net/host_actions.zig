//! **The host's side of predicted actions** (docs/NETWORKING.md → "Predicted
//! actions"; `ops/action_ops.zig` runs the handlers).
//!
//! Every client in the match has an `Inbox` here (`actions.zig`), and what a
//! client's player starts runs only out of it: once for each number, in number
//! order, in the tick and the phase the client started it in — the host runs
//! its tick `t` on every client's frame `t`, so in time it is the same moment
//! of the game. The host's own copy of that player's script starts the same
//! action at the same place; that call finds the client's at the front of the
//! inbox and runs it right there. What nothing here asked for runs when the
//! scripts are done, what a component started before the behaviours are.
//!
//! **A late one still counts.** An action whose message was lost comes again
//! some ticks later, and runs then. It says which tick it was started in
//! (`Action.tick`, `Action.late`), so its handler can judge a cooldown by the
//! moment the player pressed the key, and lag-compensated queries in it look
//! back that much further (held to `Options.rewind_max_ms`).
//!
//! **What the engine's rules do for a client's player by themselves**, from
//! the frames of their machine, they do on the host as ever: a gun a rule
//! handed out fires for a player whose machine never heard of it. `once`
//! keeps the two apart, so that a shot both know of is one (`done_once.zig`).
//!
//! **A client is not believed**, only heard: a claimed tick is never before
//! the one of its last action nor more than `max_late` ticks old, so no
//! message makes a cooldown shorter than the game's own time. What it is about
//! is what that client was told of (`Incoming.who`), nothing else. And no
//! client has more than its share of the host's time (`actions_a_tick`).
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const action_handlers = @import("../ops/action_handlers.zig");
const action_ops = @import("../ops/action_ops.zig");
const action_undo = @import("../ops/action_undo.zig");
const components = @import("../components/mod.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const quantize = @import("quantize.zig");
const actions = @import("actions.zig");
const done_once = @import("done_once.zig");
const lag_comp = @import("lag_comp.zig");
const EntityRef = @import("../ecs/entity_ref.zig").EntityRef;

const log = @import("../util/log.zig").scoped(.net);

const Allocator = std.mem.Allocator;
const Entity = sparse_set.Entity;
const Session = ops_mod.Session;
const World = @import("../ecs/world.zig").World;
const Action = actions.Action;
const Incoming = actions.Incoming;

/// Player slots.
pub const max_players: usize = @import("session.zig").max_peers;
/// The furthest in the past an action may have been started, ticks: half a
/// second, what a lag-compensated query looks back at most.
pub const max_late: u64 = 30;
/// Entities remembered as made by an action, until their spawn is sent.
pub const made_len: usize = 256;
/// **One client's share of the host**: actions a tick, and at once when it
/// asked for fewer before. Whatever they are, each costs the host a handler and
/// a copy of what the scripts remember, so a flood of them would hold the match
/// up for everybody. The ones over it wait for the next ticks.
pub const actions_a_tick: u32 = 4;
pub const actions_at_once: u32 = 32;

const not_asked = "its player has not asked for it";
const target_gone = "its target is gone";

/// A client's action as it came, for whoever writes the match down.
pub const Offered = struct {
    slot: u8,
    action: Incoming,
    /// What its client meant: births differ from one run to the next.
    whom: enum { nobody, one_there, one_gone },
};

/// What the host keeps of one client.
const Client = struct {
    inbox: actions.Inbox = .{},
    /// The tick its last action was started in, as far as that is believed.
    last_tick: u64 = 0,
    /// Actions it may have run now.
    allowance: u32 = actions_at_once,
    /// How far back its last action's player may have seen, quarter ticks.
    view_most: u8 = std.math.maxInt(u8),
    /// It was said in the log that some had to wait.
    warned: bool = false,
};

/// Which action made an entity: what a spawn message tells the client whose
/// machine has already made its own.
pub const Made = struct {
    entity: Entity = sparse_set.null_entity,
    /// Its birth, which tells it from a later entity on its id.
    born: u64 = 0,
    slot: u8 = 0,
    number: u32 = 0,
    /// Its place among the replicated entities the action made.
    ordinal: u8 = 0,
    /// Ticks later than on its player's screen it was made: the action came
    /// late.
    late: u8 = 0,
};

pub const HostActions = struct {
    allocator: Allocator,
    /// The host's own player.
    slot: u8,
    /// The clients in the match, by slot from 1.
    clients: [max_players]?*Client = @splat(null),
    /// The host's tick, and the furthest back a query looks, quarter ticks.
    tick: u64 = 0,
    rewind_cap: u8 = 0,
    /// The pose history the running step rewinds with.
    history: ?*lag_comp.History = null,
    /// New actions since the caller last cleared it, when `write_down` is on.
    offered: std.ArrayList(Offered) = .empty,
    write_down: bool = false,
    made: [made_len]Made = @splat(.{}),
    made_count: usize = 0,
    /// What the host's rules and the clients' actions both do.
    once: done_once.DoneOnce,

    pub fn init(allocator: Allocator, slot: u8) HostActions {
        return .{ .allocator = allocator, .slot = slot, .once = .init(allocator) };
    }

    pub fn deinit(self: *HostActions) void {
        for (&self.clients) |*client| {
            if (client.*) |found| self.allocator.destroy(found);
            client.* = null;
        }
        self.offered.deinit(self.allocator);
        self.once.deinit();
    }

    /// A client plays `slot` from now on: its numbers start at 1.
    pub fn join(self: *HostActions, slot: u8) error{OutOfMemory}!void {
        if (slot == 0 or slot > max_players) return;
        const place = &self.clients[slot - 1];
        if (place.* == null) place.* = try self.allocator.create(Client);
        place.*.?.* = .{};
        self.once.forget(slot);
    }

    pub fn leave(self: *HostActions, slot: u8) void {
        const client = self.clientOf(slot) orelse return;
        self.allocator.destroy(client);
        self.clients[slot - 1] = null;
        self.once.forget(slot);
    }

    fn clientOf(self: *const HostActions, slot: u8) ?*Client {
        if (slot == 0 or slot > max_players) return null;
        return self.clients[slot - 1];
    }

    /// Whether another machine plays `slot`: what it does starts there.
    pub fn isClient(self: *const HostActions, slot: u8) bool {
        return self.clientOf(slot) != null;
    }

    // ─── What arrives ───────────────────────────────────────────────────

    /// Whether `slot`'s client asks for this one for the first time.
    pub fn isNew(self: *const HostActions, slot: u8, action: *const Incoming) bool {
        const client = self.clientOf(slot) orelse return false;
        return client.inbox.isNew(action, self.tick);
    }

    /// One action of `slot`'s client, new or not, with the host's word on it
    /// (`Incoming.who`).
    pub fn offer(self: *HostActions, world: *const World, slot: u8, action: Incoming) error{OutOfMemory}!void {
        const client = self.clientOf(slot) orelse return;
        if (!client.inbox.offer(action, self.tick) or !self.write_down) return;
        const who = action.who orelse return self.offered.append(self.allocator, .{ .slot = slot, .action = action, .whom = .nobody });
        try self.offered.append(self.allocator, .{ .slot = slot, .action = action, .whom = if (who.isAlive(world)) .one_there else .one_gone });
    }

    /// What was written down, in a run of the same match.
    pub fn offerAgain(self: *HostActions, world: *const World, one: *const Offered) error{OutOfMemory}!void {
        var action = one.action;
        action.who = switch (one.whom) {
            .nobody => null,
            .one_there => .of(world, action.target.?),
            .one_gone => self.once.gone(world, one.slot, action.target.?) orelse .none,
        };
        try self.offer(world, one.slot, action);
    }

    // ─── Running them ───────────────────────────────────────────────────

    /// The tick begins: its frames are there, nothing has run.
    pub fn begin(self: *HostActions, session: *Session) void {
        self.once.begin(self.tick, .{ .ctx = session, .call = action_handlers.isPulling });
        for (self.clients) |found| {
            const client = found orelse continue;
            client.allowance = @min(client.allowance + actions_a_tick, actions_at_once);
        }
    }

    /// The next action of `slot`'s client that is due and within its share.
    fn dueOf(self: *const HostActions, slot: usize, client: *Client, phase: actions.Phase) ?*const Incoming {
        const front = client.inbox.front(self.tick, phase) orelse return null;
        if (client.allowance > 0) return front;
        if (!client.warned) log.warn("net: the machine of slot {d} asks for more than {d} actions a tick: the rest wait", .{ slot, actions_a_tick });
        client.warned = true;
        return null;
    }

    /// `zigame.net.act` and the engine's own, on the host.
    pub fn start(self: *HostActions, session: *Session, action: *Action) action_ops.Started {
        const client = self.clientOf(action.slot) orelse return action_ops.startHere(session, action);
        // What its own machine did not start does not happen here either.
        const waiting = self.dueOf(action.slot, client, action.phase) orelse return action_ops.Started.refuse(not_asked);
        if (waiting.name != actions.nameHash(action.name.slice())) return action_ops.Started.refuse(not_asked);
        const number = waiting.number;
        return switch (self.decide(session, action.slot, client)) {
            .done => .{ .number = number },
            .refused => |reason| .{ .refused = reason },
        };
    }

    /// Whatever of `phase` still waits.
    pub fn runDue(self: *HostActions, session: *Session, phase: actions.Phase) void {
        for (self.clients, 1..) |found, slot| {
            const client = found orelse continue;
            while (self.dueOf(slot, client, phase) != null) _ = self.decide(session, @intCast(slot), client);
        }
    }

    /// Run the action at the front of `slot`'s inbox.
    fn decide(self: *HostActions, session: *Session, slot: u8, client: *Client) actions.Verdict {
        const inbox = &client.inbox;
        const asked = inbox.front(self.tick, .scripts).?.*;
        client.allowance -= 1;
        client.view_most = asked.view_most;
        const last = &client.last_tick;
        last.* = @max(asked.tick, last.*, self.tick -| max_late);
        var action = Action{
            .slot = slot,
            .number = asked.number,
            .tick = last.*,
            .phase = asked.phase,
            .target = asked.target,
            .data = asked.data,
            .late = @intCast(self.tick - last.*),
            .luck = action_ops.luckOf(session),
        };
        var undo = action_undo.Undo.init(self.allocator);
        defer undo.deinit(session);
        const verdict = self.judge(session, &action, asked, &undo);
        const state = &session.actions;
        state.stats.late += @intFromBool(action.late > 0);
        state.stats.late_max = @max(state.stats.late_max, action.late);
        switch (verdict) {
            .done => {
                inbox.decide(null);
                state.stats.confirmed += 1;
                state.note(&action, self.tick, .done, null);
                self.noteMade(session, &undo, &action);
            },
            .refused => |reason| {
                inbox.decide(reason);
                state.stats.refused += 1;
                state.note(&action, self.tick, .refused, &reason);
            },
        }
        return verdict;
    }

    fn judge(self: *HostActions, session: *Session, action: *Action, asked: Incoming, undo: *action_undo.Undo) actions.Verdict {
        const name = action_ops.nameOf(session, asked.name) orelse return actions.Verdict.refuse("nothing there handles it");
        action.name = actions.Name.of(name);
        if (action.target != null) {
            // Another one may have its id by now, and what this client was not
            // told of is as good as gone: it hears no other answer.
            const who = asked.who orelse return actions.Verdict.refuse(target_gone);
            if (action_handlers.claim(session, self, action, who)) return .done;
            if (!who.isAlive(&session.world)) return actions.Verdict.refuse(target_gone);
        }
        // What the player saw when they started it, not what they see now.
        const before = self.lagFor(action.slot, self.lagOf(action.slot, asked.view_lag, action.late));
        defer _ = self.lagFor(action.slot, before);
        return action_ops.attempt(session, action, .{}, undo) orelse actions.Verdict.refuse("nothing there handles it");
    }

    /// Rewind `slot`'s queries by `ticks` more than this step does, for what an
    /// action made that came so late; answers what it was, for `lagFor`.
    pub fn lookBackMore(self: *HostActions, slot: u8, ticks: u8) u8 {
        const history = self.history orelse return 0;
        return self.lagFor(slot, self.lagOf(slot, history.lagOf(slot), ticks));
    }

    /// `lag` and `late` ticks more, as far as anybody is let look back and that
    /// client's ping can explain: it says itself how late it is.
    fn lagOf(self: *const HostActions, slot: u8, lag: u8, late: u32) u8 {
        const most = if (self.clientOf(slot)) |client| client.view_most else std.math.maxInt(u8);
        const seen = @as(u64, lag) + @as(u64, late) * @as(u64, lag_comp.lag_steps_per_tick);
        return @intCast(@min(seen, self.rewind_cap, most));
    }

    /// Rewind `slot`'s queries by `lag`; answers what it was.
    pub fn lagFor(self: *HostActions, slot: u8, lag: u8) u8 {
        const history = self.history orelse return 0;
        if (slot == 0 or slot > history.lags.len) return 0;
        const was = history.lags[slot - 1];
        history.lags[slot - 1] = lag;
        return was;
    }

    // ─── What an action made ────────────────────────────────────────────

    fn noteMade(self: *HostActions, session: *Session, undo: *const action_undo.Undo, action: *const Action) void {
        var index: usize = 0;
        var ordinal: u8 = 0;
        while (undo.journal.spawned(index)) |who| : (index += 1) {
            const entity = who.get(&session.world) orelse continue;
            if (session.world.getComponent(entity, components.Replicated) == null) continue;
            self.remember(who, action, ordinal, action.late);
            if (ordinal == std.math.maxInt(u8)) return;
            ordinal += 1;
        }
    }

    /// `bullet`, which a rule of the host's fired in tick `at`, is what
    /// `action` was started for.
    pub fn madeByRule(self: *HostActions, world: *const World, bullet: EntityRef, at: u64, action: *const Action) void {
        const entity = bullet.get(world) orelse return;
        if (world.getComponent(entity, components.Replicated) != null) self.remember(bullet, action, 0, at -| action.tick);
    }

    fn remember(self: *HostActions, made: EntityRef, action: *const Action, ordinal: u8, late: u64) void {
        self.made[self.made_count % made_len] = .{
            .entity = made.entity,
            .born = made.born,
            .slot = action.slot,
            .number = action.number,
            .ordinal = ordinal,
            .late = @intCast(@min(late, std.math.maxInt(u8))),
        };
        self.made_count += 1;
    }

    /// The action that made `entity`, if a client's did lately. (Alive or just
    /// gone: a bullet's last cue is about where it hit.)
    pub fn madeBy(self: *const HostActions, world: *const World, entity: Entity) ?Made {
        const born = world.entity_table.birth(entity);
        var back: usize = 0;
        while (back < @min(self.made_count, made_len)) : (back += 1) {
            const one = self.made[(self.made_count - 1 - back) % made_len];
            if (one.entity == entity) return if (one.born == born) one else null;
        }
        return null;
    }

    // ─── What the snapshots tell ────────────────────────────────────────

    /// What `slot`'s next snapshot says of its actions (`Inbox.writeAnswers`).
    pub fn writeAnswers(self: *HostActions, slot: u8, writer: *quantize.BitWriter, seq: u32, entries: u32) void {
        const client = self.clientOf(slot) orelse return writer.flag(false);
        client.inbox.writeAnswers(writer, seq, entries);
    }

    /// `slot`'s client read snapshot `seq` whole.
    pub fn acknowledged(self: *HostActions, slot: u8, seq: u32) void {
        const client = self.clientOf(slot) orelse return;
        client.inbox.acknowledged(seq);
    }
};

test {
    _ = @import("host_actions_tests.zig");
    _ = @import("handed_out_tests.zig");
}
