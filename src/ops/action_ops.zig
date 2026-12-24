//! **Predicted actions** (docs/NETWORKING.md → "Predicted actions"): the one
//! way a component, a script and a skill start something a player does — a
//! dash, a shot, a door, a coin.
//!
//! `start` runs the action's **handler** — an engine one (`engine_handlers`,
//! names that begin with `@`) or a script's (`zigame.net.on_action`) — with
//! everything it does written down (`action_undo.zig`), so a handler that says
//! no leaves nothing behind. Where it runs depends on whose match it is:
//!
//! - **alone** (no match, lockstep, rollback): here, at once; every machine
//!   does the same.
//! - **a state-sync client** (`net/client_actions.zig`): here, at once, as a
//!   prediction, and the host is asked. It confirms the action or refuses it,
//!   and a refusal takes back what this machine had shown.
//! - **the host** (`net/host_actions.zig`): its own player's at once; another
//!   player's when that player's machine asks for it, exactly once.
//!
//! With no action in flight a tick pays two null checks.
const std = @import("std");
const ops_mod = @import("ops.zig");
const core = @import("../core.zig");
const actions = @import("../net/actions.zig");
const reactions = @import("../components/reactions.zig");
const shot_log = @import("../net/shot_log.zig");
const player_slot = @import("../components/player_slot.zig");
const action_calls = @import("../scripting/action_calls.zig");
const action_undo = @import("action_undo.zig");
const client_actions = @import("../net/client_actions.zig");
const host_actions = @import("../net/host_actions.zig");
const action_handlers = @import("action_handlers.zig");
const EntityRef = @import("../ecs/entity_ref.zig").EntityRef;

const Entity = core.ecs.Entity;
const Session = ops_mod.Session;
const Undo = action_undo.Undo;
const Action = actions.Action;
const Verdict = actions.Verdict;
const log = @import("../util/log.zig").scoped(.net);

pub const Started = action_calls.Started;
pub const How = action_calls.How;

/// Player slots, and the world's (0).
pub const max_slots: usize = @import("../net/session.zig").max_peers + 1;
/// Actions the log keeps (`recent`).
pub const log_len: usize = 64;

/// An action the engine itself knows how to do.
pub const Handler = struct {
    /// Begins with `@`, which no script's action does.
    name: []const u8,
    run: *const fn (session: *Session, action: *const Action, how: How) Verdict,
};

/// The engine's own actions.
pub const engine_handlers = action_handlers.handlers;

/// Who decides.
pub const Side = union(enum) {
    /// This machine, for everyone in its world.
    alone,
    client: *client_actions.ClientActions,
    host: *host_actions.HostActions,
};

/// How an action ended, for the log.
pub const Outcome = enum { done, refused, predicted, confirmed, taken_back };

/// One line of the log: what a person or an agent reads to see who did what.
pub const Logged = struct {
    name: actions.Name = .{},
    slot: u8 = 0,
    number: u32 = 0,
    /// The tick it was started in, and the one this happened in.
    tick: u64 = 0,
    at: u64 = 0,
    outcome: Outcome = .done,
    reason: actions.Reason = .{},
};

/// What a Session knows of its actions.
pub const State = struct {
    side: Side = .alone,
    /// The tick being run, as every machine of the match counts it. Null
    /// outside a match: the session's own frame.
    tick: ?u64 = null,
    /// The number the next action of each slot takes, 0 the world's.
    next: [max_slots]u32 = @splat(1),
    /// What the match's rolls are made of, drawn by its host and told to all
    /// (`Action.seed`). Null outside a match: the project's `seed`.
    luck: ?u32 = null,
    /// What a client's player does with a `Shooter`, a `Switch` and a
    /// `Collectible` starts as an action (`behaviour`: `clients_act_at_once`).
    /// Without it those three do on every machine what they did before there
    /// were actions, and only a script starts one.
    from_components: bool = true,
    /// The action whose handler is running: one never starts inside another.
    running: ?Action = null,
    /// The tick's own behaviour context while a tick runs: what an engine
    /// handler works with, and where a reaction row leaves its requests.
    context: ?*reactions.Context = null,
    stats: actions.Stats = .{},
    /// The last of them, oldest first from `logged % log_len`.
    recent: [log_len]Logged = @splat(.{}),
    logged: u64 = 0,
    /// The players' blows this host judged where they saw their targets
    /// (docs/NETWORKING.md -> "Fair hits").
    shots: shot_log.Log = .{},

    /// Write one line of the log.
    pub fn note(self: *State, action: *const Action, at: u64, outcome: Outcome, reason: ?*const actions.Reason) void {
        self.recent[@intCast(self.logged % log_len)] = .{
            .name = action.name,
            .slot = action.slot,
            .number = action.number,
            .tick = action.tick,
            .at = at,
            .outcome = outcome,
            .reason = if (reason) |why| why.* else .{},
        };
        self.logged += 1;
    }

    /// An action nobody else hears of: refused before it began.
    pub fn turnDown(self: *State, reason: []const u8) Started {
        self.stats.turned_down += 1;
        return Started.refuse(reason);
    }

    /// A rollback went back to before `tick`: what was started since has not
    /// happened yet, and is counted when it does.
    pub fn wentBack(self: *State, tick: u64) void {
        for (0..@intCast(@min(self.logged, log_len))) |_| {
            const last = &self.recent[@intCast((self.logged - 1) % log_len)];
            if (last.tick < tick) return;
            switch (last.outcome) {
                .done => self.stats.started -|= 1,
                .refused => self.stats.turned_down -|= 1,
                .predicted, .confirmed, .taken_back => {},
            }
            self.logged -= 1;
        }
    }

    /// Back to the start of a run: no action was ever started. (`side`, `tick`
    /// and `luck` are the match's, `from_components` the project's.)
    pub fn reset(self: *State) void {
        self.next = @splat(1);
        self.running = null;
        self.stats = .{};
        self.logged = 0;
        self.shots = .{};
    }
};

/// The tick an action started now belongs to.
pub fn tickOf(self: *const Session) u64 {
    return self.actions.tick orelse self.frame;
}

/// What an action started now rolls with (`Action.luck`).
pub fn luckOf(self: *const Session) u32 {
    return self.actions.luck orelse @truncate(self.seed);
}

/// What to start.
pub const Request = struct {
    name: []const u8,
    /// The player it is of; 0 the world's.
    slot: u8 = 0,
    /// The entity it is about.
    target: ?Entity = null,
    /// What else its handler needs, as JSON.
    data: []const u8 = "",
    phase: actions.Phase = .scripts,
};

/// **Start an action**: its number, or why not. Refused, nothing happened.
pub fn start(self: *Session, request: Request) Started {
    const state = &self.actions;
    if (request.name.len == 0 or request.name.len > actions.max_name_len) return state.turnDown("a name is 1 to 31 bytes");
    if (request.data.len > actions.max_data_len) return state.turnDown("its data is over 160 bytes");
    if (request.slot >= max_slots) return state.turnDown("no such player");
    if (state.running != null) return state.turnDown("inside another action");
    if (request.target) |target| {
        if (!self.world.isAlive(target)) return state.turnDown("its target is gone");
    }
    var action = Action{
        .name = actions.Name.of(request.name),
        .slot = request.slot,
        .tick = tickOf(self),
        .phase = request.phase,
        .target = request.target,
        .data = actions.Data.of(request.data),
        .luck = luckOf(self),
    };
    return switch (state.side) {
        .alone => startHere(self, &action),
        .client => |client| client.start(self, &action),
        .host => |host| host.start(self, &action),
    };
}

/// This machine decides: run it now, and count it only when it was done.
pub fn startHere(self: *Session, action: *Action) Started {
    const state = &self.actions;
    action.number = state.next[action.slot];
    var undo = Undo.init(self.allocator);
    defer undo.deinit(self);
    const verdict = attempt(self, action, .{}, &undo) orelse return state.turnDown("nothing here handles it");
    switch (verdict) {
        .done => {
            state.next[action.slot] +%= 1;
            state.stats.started += 1;
            state.note(action, action.tick, .done, null);
            return .{ .number = action.number };
        },
        .refused => |reason| {
            state.note(action, action.tick, .refused, &reason);
            return state.turnDown(reason.slice());
        },
    }
}

/// The handler of one of the engine's own. A game whose clients do not act at
/// once has none: there the rules alone decide, whatever a changed client asks
/// for.
fn engineHandler(self: *const Session, name: []const u8) ?*const Handler {
    if (!self.actions.from_components or name.len == 0 or name[0] != '@') return null;
    for (&engine_handlers) |*handler| {
        if (std.mem.eql(u8, handler.name, name)) return handler;
    }
    return null;
}

/// Whether something here handles `name` for `slot`.
pub fn handles(self: *const Session, name: []const u8, slot: u8) bool {
    if (engineHandler(self, name) != null) return true;
    const scripts = self.scripts orelse return false;
    return action_calls.handles(scripts, name, slot);
}

/// The name behind a hash from the wire, or null when nothing here has it.
pub fn nameOf(self: *const Session, hash: u32) ?[]const u8 {
    for (&engine_handlers) |*handler| {
        if (actions.nameHash(handler.name) == hash) return handler.name;
    }
    const scripts = self.scripts orelse return null;
    return action_calls.nameOf(scripts, hash);
}

/// **Run `action`'s handler with everything it does written down in `undo`**.
/// Refused, it is taken back already. Null: nothing here handles it.
pub fn attempt(self: *Session, action: *const Action, how: How, undo: *Undo) ?Verdict {
    const state = &self.actions;
    const engine = engineHandler(self, action.name.slice());
    if (engine == null and !handles(self, action.name.slice(), action.slot)) return null;
    state.running = action.*;
    defer state.running = null;
    undo.open(self);
    const verdict = if (engine) |handler| handler.run(self, action, how) else blk: {
        const outcome = action_calls.run(self.scripts.?, action, how) orelse break :blk Verdict.refuse("nothing here handles it");
        undo.memory = outcome.memory;
        break :blk outcome.verdict;
    };
    if (verdict == .done) {
        if (state.context) |ctx| reactions.answerSaid(ctx, undo.queued_next);
    }
    undo.shut(self);
    if (verdict == .refused) undo.takeBackNow(self) else undo.grant(self);
    return verdict;
}

// ─── The tick ───────────────────────────────────────────────────────────

/// Before the behaviours: the host does what its clients' players started in
/// theirs, so the rules that follow find it done.
pub fn beforeBehaviours(self: *Session) void {
    switch (self.actions.side) {
        .host => |host| {
            host.begin(self);
            host.runDue(self, .behaviours);
        },
        .alone, .client => {},
    }
}

/// After them: a client asks for what its player touched.
pub fn afterBehaviours(self: *Session) void {
    if (!self.actions.from_components) return;
    switch (self.actions.side) {
        .client => |client| client.touch(self),
        .alone, .host => {},
    }
}

/// After the scripts: what a client's player started and the host's copy of
/// its script did not.
pub fn afterScripts(self: *Session) void {
    switch (self.actions.side) {
        .host => |host| host.runDue(self, .scripts),
        .alone, .client => {},
    }
}

/// What the behaviours are told of a state-sync match; null anywhere else,
/// where they do everything themselves.
pub fn behaviourHook(self: *Session) ?reactions.Context.Actions {
    if (self.actions.side == .alone) return null;
    return .{ .ctx = self, .decides = self.actions.side == .host, .shows = shows, .asks = asks, .start = startFor, .is_to_do = isToDo, .did = did, .lands = lands };
}

fn shows(ctx: *anyopaque, entity: Entity, component: []const u8) bool {
    const self: *Session = @ptrCast(@alignCast(ctx));
    if (!self.actions.from_components) return false;
    return switch (self.actions.side) {
        .client => |client| client.isPicture(self, entity, component),
        .alone, .host => false,
    };
}

fn lands(ctx: *anyopaque, entity: Entity) bool {
    const self: *Session = @ptrCast(@alignCast(ctx));
    return switch (self.actions.side) {
        .client => |client| client.landsOn(self, entity),
        .alone, .host => false,
    };
}

fn asks(ctx: *anyopaque, entity: Entity) bool {
    const self: *Session = @ptrCast(@alignCast(ctx));
    if (!self.actions.from_components) return false;
    return switch (self.actions.side) {
        .client => |client| player_slot.ownerOf(&self.world, entity) == client.slot,
        .alone, .host => false,
    };
}

fn startFor(ctx: *anyopaque, name: []const u8, entity: Entity, target: Entity, data: []const u8) void {
    const self: *Session = @ptrCast(@alignCast(ctx));
    _ = start(self, .{ .name = name, .slot = player_slot.ownerOf(&self.world, entity), .target = target, .data = data, .phase = .behaviours });
}

/// The client whose player `entity` is, when this is the host and that machine
/// starts actions for what they do.
fn clientOf(self: *Session, entity: Entity) ?struct { host: *host_actions.HostActions, slot: u8 } {
    if (!self.actions.from_components) return null;
    const host = switch (self.actions.side) {
        .host => |host| host,
        .alone, .client => return null,
    };
    const slot = player_slot.ownerOf(&self.world, entity);
    return if (host.isClient(slot)) .{ .host = host, .slot = slot } else null;
}

fn isToDo(ctx: *anyopaque, what: reactions.Context.Actions.What, entity: Entity, thing: Entity) bool {
    const self: *Session = @ptrCast(@alignCast(ctx));
    const client = clientOf(self, entity) orelse return true;
    return client.host.once.isToDo(what, client.slot, .of(&self.world, thing), client.host.tick);
}

fn did(ctx: *anyopaque, what: reactions.Context.Actions.What, entity: Entity, thing: Entity, made: ?Entity) void {
    const self: *Session = @ptrCast(@alignCast(ctx));
    const client = clientOf(self, entity) orelse return;
    const period = if (self.world.getComponent(thing, core.components.Shooter)) |shooter| action_handlers.periodOf(shooter) else 0;
    const what_came: ?EntityRef = if (made) |new| .of(&self.world, new) else null;
    client.host.once.byRule(what, client.slot, .of(&self.world, thing), client.host.tick, period, what_came);
}

/// What `zigame.net.act` calls: the action is its script's player's. A script
/// no player owns speaks for this machine's player in a state-sync match, and
/// for the world (slot 0) anywhere else.
pub fn scriptStart(ctx: *anyopaque, entity: Entity, name: []const u8, target: ?Entity, data: []const u8) Started {
    const self: *Session = @ptrCast(@alignCast(ctx));
    if (name.len > 0 and name[0] == '@') return Started.refuse("a name with @ is the engine's");
    const owner = player_slot.ownerOf(&self.world, entity);
    const slot = if (owner != 0) owner else switch (self.actions.side) {
        .alone => 0,
        .client => |client| client.slot,
        .host => |host| host.slot,
    };
    return start(self, .{ .name = name, .slot = slot, .target = target, .data = data, .phase = .scripts });
}

/// `zigame.net.tick()`: what a handler reads as `action.tick`, now.
pub fn scriptTick(ctx: *anyopaque) u64 {
    const self: *const Session = @ptrCast(@alignCast(ctx));
    return tickOf(self);
}

test {
    _ = @import("action_ops_tests.zig");
}
