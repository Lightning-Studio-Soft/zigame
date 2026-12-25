//! **A client's side of predicted actions** (docs/NETWORKING.md → "Predicted
//! actions"; `ops/action_ops.zig` runs the handlers).
//!
//! What this machine's player starts runs here at once and goes to the host
//! with its number. Until the host's answer comes back in a snapshot, and the
//! snapshots drawn are from after it, the two have to be shown as one world:
//!
//! - **A field the snapshots send** is the host's value with the action's
//!   change on top (`overlay`), every frame anew, until the record drawn is
//!   from after the host decided. A counter the action raised by one never
//!   reads two, nor falls back for a moment.
//! - **A thing the action set in motion** — a door, whatever it moved — is
//!   *held*: this machine moves it, and the snapshots get it back once they
//!   say the same (`handBack`).
//! - **A thing the action took away** leaves a *ghost*: nothing is drawn, and
//!   it goes for good when the host's does. If the host never takes it away, it comes
//!   back whole, and so does a thing it broke here that the host left alone (`mend`).
//! - **A thing the action made** is *adopted*: the host's spawn says which
//!   action made it (`description.Extra`), so the client keeps the one it
//!   already shows instead of making a second. It runs here until the two are
//!   one, but for what makes and gives things (`host_works`); then it is like
//!   everything else the host tells of (`release`).
//! - **A thing the host runs** goes on being run there, whatever the action
//!   gave it or switched on in it (`leaveToHost`).
//!
//! **Refused**, all of it goes back: fields by what the action added to them,
//! what it made is removed, what it took returns, its sounds stop, its script
//! reads as before (`ops/action_undo.zig`), and the correction of the own
//! player that follows is paid in a few frames rather than crept
//! (`Client.hurry`).
//!
//! The host's half of every entity, which a client does not tick, is on the
//! `Shelf` (`shelf.zig`): there while a handler runs, off again after it.
//!
//! **A gun, a lever or a coin the host has otherwise** (one of its rules
//! changed it) is not this machine's to show: once the host has said so,
//! what the player does with it is asked for now and then and comes with the
//! snapshots, until the host confirms one (`unshown`).
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const procgen_ops = @import("../ops/procgen_ops.zig");
const action_handlers = @import("../ops/action_handlers.zig");
const action_ops = @import("../ops/action_ops.zig");
const action_undo = @import("../ops/action_undo.zig");
const action_calls = @import("../scripting/action_calls.zig");
const components = @import("../components/mod.zig");
const component_meta = @import("../ecs/component_meta.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const channel_mod = @import("channel.zig");
const replication = @import("replication.zig");
const actions = @import("actions.zig");
const client_mod = @import("state_sync_client.zig");
const description = @import("description.zig");
const relevance = @import("relevance.zig");
const sync = @import("state_sync.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const Shelf = @import("shelf.zig").Shelf;

const Allocator = std.mem.Allocator;
const Entity = sparse_set.Entity;
const EntityRef = @import("../ecs/entity_ref.zig").EntityRef;
const WorldJournal = @import("../ecs/world_journal.zig").WorldJournal;
const Gone = @import("../ecs/world_journal.zig").Gone;
const Session = ops_mod.Session;
const World = @import("../ecs/world.zig").World;
const Client = client_mod.Client;
const Action = actions.Action;
const ComponentMeta = component_meta.ComponentMeta;

/// Ticks the render clock runs past a decision before what is left of the
/// action's own picture goes: by then every snapshot drawn is from after it.
pub const settle_ticks: u64 = 30;
/// Ticks after a decision by which what a handler set going shows in the
/// host's state: a door starts to move, or vanishes, in the tick after.
pub const begun_ticks: u64 = 4;
/// Ticks a held entity and its snapshots both stand still, in two places,
/// before the snapshots win; and the longest it is held after the decision.
pub const still_ticks: u32 = 30;
pub const held_max_ticks: u64 = 300;
/// As near as this the snapshots say the same: metres, and the dot product of
/// two rotations (about two degrees).
const same_place: f32 = 0.02;
const same_turn: f32 = 0.99985;
/// Ticks a pick-up or a switch is left alone after the host refused it.
pub const blocked_ticks: u64 = 120;
/// Ticks from one question about a thing the host has otherwise to the next.
pub const ask_again_ticks: u64 = 60;

/// An entity an action made here that the host makes too.
const Made = struct {
    who: EntityRef,
    ordinal: u8,
    adopted: bool = false,
};

/// What an action took away here: an empty entity keeps its id until the
/// host's word on it.
const Ghost = struct {
    /// The empty one.
    who: EntityRef,
    /// Its id on the host, null for what the match does not send.
    host: ?Entity,
    /// The host has it still, and it is here again.
    back: bool = false,
};

/// A piece of what an action broke here. Nobody is told of it.
const Piece = struct { who: EntityRef, of: EntityRef };

/// An action this machine has shown and the host has not yet settled.
const Prediction = struct {
    action: Action,
    target: ?EntityRef,
    undo: action_undo.Undo,
    /// The host tick of the earliest snapshot read that says it was decided:
    /// what that snapshot and every later one says has it in it.
    decided: ?u64 = null,
    /// The entries of the roster told by then: what the host's action made or
    /// took away is among them.
    entries: u32 = 0,
    /// Ticks this client has run since it heard.
    age: u64 = 0,
    made: std.ArrayList(Made) = .empty,
    ghosts: std.ArrayList(Ghost) = .empty,
    pieces: std.ArrayList(Piece) = .empty,

    fn deinit(self: *Prediction, allocator: Allocator, session: *Session) void {
        self.undo.deinit(session);
        self.freeLists(allocator);
    }

    fn freeLists(self: *Prediction, allocator: Allocator) void {
        self.made.deinit(allocator);
        self.ghosts.deinit(allocator);
        self.pieces.deinit(allocator);
    }
};

/// Entities of the own player that touch things.
const max_own: usize = 64;

/// **What of a thing an action made works at the host alone** from the start,
/// when the host tells of the thing and it is not the own player's: the host
/// tells of the shot and the copy too, takes the player to the other scene,
/// and says whose the coin is.
const host_works = [_][]const u8{ "Shooter", "Spawner", "SceneLoader", "SaveTrigger", "Switch", "Collectible" };

/// A component written on top of the snapshots this frame.
const Written = struct { entity: Entity, type_id: u64 };

pub const ClientActions = struct {
    allocator: Allocator,
    /// This machine's player.
    slot: u8,
    /// The number the next action takes: the host counts with it from the
    /// first of the match.
    next: u32 = 1,
    outbox: actions.Outbox = .{},
    /// Oldest first.
    under_way: std.ArrayList(*Prediction) = .empty,
    /// What its actions made lately, for `madeBy`.
    makers: [128]Maker = @splat(.{}),
    maker_count: usize = 0,
    shelf: Shelf,
    /// The entities both sides loaded with the scene, one id here and there,
    /// each with its birth: a later one on the id is nobody the host knows.
    shared: std.AutoHashMapUnmanaged(Entity, u64) = .empty,
    /// What the host runs and this machine only shows (`strip`), each with its
    /// birth.
    theirs: std.AutoHashMapUnmanaged(Entity, u64) = .empty,
    /// Pick-ups and switches the host refused, and until when they are left.
    blocked: std.AutoHashMapUnmanaged(Entity, Blocked) = .empty,
    /// What the host has otherwise than this machine.
    unshown: std.AutoHashMapUnmanaged(Entity, Unshown) = .empty,
    written: std.ArrayList(Written) = .empty,
    scratch: std.ArrayListAligned(u8, .@"16") = .empty,

    const Unshown = struct { who: EntityRef, ask_at: u64 };
    const Blocked = struct { who: EntityRef, until: u64 };

    pub fn init(allocator: Allocator, slot: u8) ClientActions {
        return .{ .allocator = allocator, .slot = slot, .shelf = Shelf.init(allocator) };
    }

    /// The match is over. Predictions still open are left as they are shown.
    /// `session` null: it is gone already, and its scripts with it.
    pub fn deinit(self: *ClientActions, session: ?*Session) void {
        for (self.under_way.items) |prediction| if (session) |open| self.drop(open, prediction) else self.letGo(prediction);
        self.under_way.deinit(self.allocator);
        self.shelf.deinit();
        self.shared.deinit(self.allocator);
        self.theirs.deinit(self.allocator);
        self.blocked.deinit(self.allocator);
        self.unshown.deinit(self.allocator);
        self.written.deinit(self.allocator);
        self.scratch.deinit(self.allocator);
    }

    /// **This machine's game went to another scene**: what was under way was
    /// about the one before, and the scripts that started it are gone with it.
    /// The host decides on it all the same, and its answer finds nothing here.
    pub fn startAgain(self: *ClientActions) void {
        for (self.under_way.items) |prediction| self.letGo(prediction);
        self.under_way.clearRetainingCapacity();
        self.shelf.deinit();
        self.shelf = .init(self.allocator);
        self.shared.clearRetainingCapacity();
        self.theirs.clearRetainingCapacity();
        self.blocked.clearRetainingCapacity();
        self.unshown.clearRetainingCapacity();
        self.written.clearRetainingCapacity();
        self.maker_count = 0;
    }

    /// Free what `prediction` keeps, of a world that is gone.
    fn letGo(self: *ClientActions, prediction: *Prediction) void {
        prediction.undo.freeBodies(self.allocator);
        prediction.undo.journal.deinit();
        prediction.freeLists(self.allocator);
        self.allocator.destroy(prediction);
    }

    fn owner(self: *ClientActions) *Client {
        return @alignCast(@fieldParentPtr("actions", self));
    }

    /// The scene is loaded, nothing is put away yet: write down which entities
    /// the host knows by the same id, and where the scene has its doors shut.
    pub fn begin(self: *ClientActions, session: *Session) error{OutOfMemory}!void {
        const world = &session.world;
        var entities = world.entityIterator();
        while (entities.next()) |entity| try self.shared.put(self.allocator, entity, world.entity_table.birth(entity));
        for (world.entitiesWith(components.Door)) |entity| components.door_mod.capture(world, entity);
    }

    // ─── Starting one ───────────────────────────────────────────────────

    /// `zigame.net.act` and the engine's own, on a client.
    pub fn start(self: *ClientActions, session: *Session, action: *Action) action_ops.Started {
        const state = &session.actions;
        if (action.slot != self.slot) return state.turnDown("another player's");
        if (self.outbox.isFull()) return state.turnDown("too many at once");
        const named: ?Named = if (action.target) |target|
            self.nameOf(&session.world, target) orelse return state.turnDown("its target is not in the match yet")
        else
            null;
        const unshown = if (action.target) |target| self.unshownOf(session, action, target) else null;
        if (unshown) |one| {
            if (action.tick < one.ask_at) return state.turnDown(action_handlers.has_it_otherwise);
            one.ask_at = action.tick + ask_again_ticks;
        }
        if (action.target) |target| {
            if (self.settingsOf(session, action, target)) |key| action.data = action_handlers.keyData(key);
        }
        action.number = self.next;
        const prediction = self.allocator.create(Prediction) catch return state.turnDown("out of memory");
        prediction.* = .{
            .action = action.*,
            .target = if (action.target) |target| .of(&session.world, target) else null,
            .undo = action_undo.Undo.init(self.allocator),
        };
        self.under_way.ensureUnusedCapacity(self.allocator, 1) catch {
            self.drop(session, prediction);
            return state.turnDown("out of memory");
        };

        // No handler here is no reason to stop: the host may have one.
        if (if (unshown == null) self.predict(session, prediction) else null) |verdict| switch (verdict) {
            .done => {},
            .refused => |reason| {
                state.note(action, action.tick, .refused, &reason);
                self.drop(session, prediction);
                return state.turnDown(reason.slice());
            },
        };
        self.next +%= 1;
        state.stats.started += 1;
        state.note(action, action.tick, .predicted, null);
        self.under_way.appendAssumeCapacity(prediction);
        self.outbox.add(.{
            .number = action.number,
            .tick = action.tick,
            .phase = action.phase,
            .name = actions.nameHash(action.name.slice()),
            .target = if (named) |name| name.id else null,
            .told = if (named) |name| name.told else 0,
            .data = action.data,
        });
        return .{ .number = action.number };
    }

    fn drop(self: *ClientActions, session: *Session, prediction: *Prediction) void {
        prediction.deinit(self.allocator, session);
        self.allocator.destroy(prediction);
    }

    /// What an entity is called to the host: its id there, and the entry of the
    /// roster that told of it (0: it came with the scene). The id alone may be
    /// somebody else's by the time it is read.
    const Named = struct { id: Entity, told: u32 };

    /// Null: the host has no such entity.
    fn nameOf(self: *ClientActions, world: *const World, local: Entity) ?Named {
        const client = self.owner();
        if (self.remoteOf(local)) |remote| return .{ .id = client.hostOf(local), .told = remote.number };
        if (client.roster.partOf(client, world, local)) |part| return .{ .id = client.hostOf(local), .told = part.number };
        const born = self.shared.get(local) orelse return null;
        if (!(EntityRef{ .entity = local, .born = born }).isAlive(world)) return null;
        return .{ .id = local, .told = 0 };
    }

    /// What an engine's action is about, when the host has that otherwise.
    fn unshownOf(self: *ClientActions, session: *const Session, action: *const Action, target: Entity) ?*Unshown {
        if (action_handlers.componentOf(action.name.slice()) == null) return null;
        const one = self.unshown.getPtr(target) orelse return null;
        return if (one.who.isAlive(&session.world)) one else null;
    }

    /// How this machine has the component an engine's action is about, as the
    /// host reads it; null for a script's action.
    fn settingsOf(self: *ClientActions, session: *Session, action: *const Action, target: Entity) ?u32 {
        const meta = action_handlers.componentOf(action.name.slice()) orelse return null;
        if (self.remoteOf(target)) |remote| self.shelf.refresh(&session.world, target, remote.layout);
        const bytes = if (self.shelf.get(&session.world, target, meta)) |kept| kept.ptr else session.world.getComponentByMeta(target, meta) orelse return null;
        var asking = Asking{ .actions = self, .session = session };
        return action_handlers.settingsKey(meta, bytes, .{ .ctx = &asking, .call = Asking.idOf });
    }

    const Asking = struct {
        actions: *ClientActions,
        session: *const Session,

        fn idOf(ctx: *anyopaque, entity: Entity) ?Entity {
            const self: *const Asking = @ptrCast(@alignCast(ctx));
            if (entity == sparse_set.null_entity) return entity;
            return (self.actions.nameOf(&self.session.world, entity) orelse return null).id;
        }
    };

    /// What the snapshots send of an entity (`Shelf.Layouts`).
    fn layoutOf(ctx: *anyopaque, entity: Entity) ?*const replication.Layout {
        const self: *ClientActions = @ptrCast(@alignCast(ctx));
        const remote = self.remoteOf(entity) orelse return null;
        return remote.layout;
    }

    fn wakeShelf(self: *ClientActions, session: *Session) void {
        self.shelf.wake(&session.world, .{ .ctx = self, .call = layoutOf });
    }

    /// Off again; a held door goes on moving by itself.
    fn sleepShelf(self: *ClientActions, session: *Session) void {
        self.shelf.sleep(&session.world, .{ .ctx = self, .call = layoutOf }, .{ .ctx = self, .call = staysAwake });
    }

    /// Run the handler with the host's half of the world in reach, and keep
    /// what it did. Null: nothing here handles it.
    fn predict(self: *ClientActions, session: *Session, prediction: *Prediction) ?actions.Verdict {
        if (!action_ops.handles(session, prediction.action.name.slice(), prediction.action.slot)) return null;
        self.freshen(session);
        self.wakeShelf(session);
        const verdict = action_ops.attempt(session, &prediction.action, .{ .predicted = true }, &prediction.undo);
        if (verdict) |found| {
            if (found == .done) {
                prediction.undo.keep(session);
                prediction.undo.dropRequests(session, false);
                self.settleInto(session, prediction);
            }
        }
        self.sleepShelf(session);
        if (verdict != null and verdict.? == .done) self.leaveToHost(session, prediction);
        return verdict;
    }

    /// **The authority rule, after a handler.** What it gave a thing the host
    /// runs, or switched on there, a script say, is the host's to run like the
    /// rest of that thing. Of a thing it made that the host will tell of,
    /// `host_works` is. What nobody tells of, dust, is this machine's own.
    fn leaveToHost(self: *ClientActions, session: *Session, prediction: *const Prediction) void {
        const world = &session.world;
        const journal = &prediction.undo.journal;
        var works: [host_works.len]?*const ComponentMeta = undefined;
        for (&works, host_works) |*meta, name| meta.* = session.registry.getMetaByName(name);
        var index: usize = 0;
        while (journal.spawned(index)) |who| : (index += 1) {
            const entity = who.get(world) orelse continue;
            if (!self.isToCome(world, entity)) continue;
            for (works) |meta| self.shelf.putOne(world, entity, meta orelse continue);
        }
        for (0..journal.changeCount()) |place| {
            const change = journal.change(place);
            const entity = change.who.get(world) orelse continue;
            const meta = session.registry.getMeta(change.type_id) orelse continue;
            const is_given = change.before == null;
            if (self.isTheirs(world, entity)) {
                const remote = self.remoteOf(entity);
                const is_sent = if (remote) |found| found.layout.sends(meta) else false;
                if (is_given and !is_sent and !sync.isKept(meta.name, meta.category)) self.shelf.putOne(world, entity, meta);
                sync.hush(world, entity, if (remote) |found| found.mode == .proxy else false);
            } else if (is_given and std.mem.indexOfScalar(?*const ComponentMeta, &works, meta) != null) {
                if (self.isToCome(world, entity)) self.shelf.putOne(world, entity, meta);
            }
        }
    }

    /// Whether `entity`, which an action made here, is one the host makes too
    /// and tells of: by itself, or as a part of what the action made.
    fn isToCome(self: *const ClientActions, world: *const World, entity: Entity) bool {
        if (self.isOwn(world, entity) or self.isTheirs(world, entity)) return false;
        if (world.getComponent(entity, components.Replicated) != null) return true;
        const holder = relevance.holderOf(world, entity) orelse return false;
        return !self.isTheirs(world, holder);
    }

    /// Whether `entity` is this machine's player's, or hangs under them.
    fn isOwn(self: *const ClientActions, world: *const World, entity: Entity) bool {
        return sync.ownerSlot(world, entity) == self.slot;
    }

    /// Whether the host runs `entity` and this machine only shows it.
    fn isTheirs(self: *const ClientActions, world: *const World, entity: Entity) bool {
        const born = self.theirs.get(entity) orelse return false;
        return (EntityRef{ .entity = entity, .born = born }).isAlive(world);
    }

    /// **The authority rule on `entity`** (`sync.stripForClient`): from here on
    /// the host runs it, and the shelf has its half.
    pub fn strip(self: *ClientActions, session: *Session, entity: Entity, replicated: bool) void {
        const world = &session.world;
        sync.stripForClient(world, &session.registry, entity, replicated, &self.shelf);
        self.theirs.put(self.allocator, entity, EntityRef.of(world, entity).born) catch {};
    }

    fn staysAwake(ctx: *anyopaque, entity: Entity, meta: *const ComponentMeta) bool {
        const self: *ClientActions = @ptrCast(@alignCast(ctx));
        const remote = self.remoteOf(entity) orelse return false;
        return remote.mode == .held and movesItself(meta);
    }

    /// Whether a component moves its entity from tick to tick: on a held one
    /// this machine's own runs, not what the snapshots say of it.
    pub fn movesItself(meta: *const ComponentMeta) bool {
        return std.mem.eql(u8, meta.name, "Door");
    }

    fn remoteOf(self: *ClientActions, local: Entity) ?*client_mod.Remote {
        return self.owner().remoteOf(local);
    }

    /// Sort out what a prediction touched: ghosts, things made, things held.
    fn settleInto(self: *ClientActions, session: *Session, prediction: *Prediction) void {
        const world = &session.world;
        const journal = &prediction.undo.journal;
        for (journal.removed()) |*was| {
            const entity = was.who.entity;
            const remote = self.remoteOf(entity);
            prediction.ghosts.ensureUnusedCapacity(self.allocator, 1) catch continue;
            world.createEntityWithId(entity) catch continue;
            if (remote) |found| found.mode = .ghost;
            prediction.ghosts.appendAssumeCapacity(.{
                .who = .of(world, entity),
                .host = if (remote != null) self.owner().hostOf(entity) else null,
            });
        }
        var index: usize = 0;
        var ordinal: u8 = 0;
        while (journal.spawned(index)) |who| : (index += 1) {
            // The host's shot is the one that hurts.
            if (world.getComponentMut(who.entity, components.Projectile)) |projectile| projectile.pictured = true;
            if (wholeOf(world, journal, who.entity)) |whole| prediction.pieces.append(self.allocator, .{ .who = who, .of = whole }) catch {};
            if (world.getComponent(who.entity, components.Replicated) == null) continue;
            prediction.made.append(self.allocator, .{ .who = who, .ordinal = ordinal }) catch {};
            self.makers[self.maker_count % self.makers.len] = .{ .who = who, .number = prediction.action.number, .ordinal = ordinal };
            self.maker_count += 1;
            ordinal +|= 1;
        }
        for (0..journal.changeCount()) |place| {
            const change = journal.change(place);
            const entity = change.who.entity;
            const remote = self.remoteOf(entity) orelse continue;
            if (remote.mode != .proxy and remote.mode != .held) continue;
            const meta = session.registry.getMeta(change.type_id) orelse continue;
            const moved = std.mem.eql(u8, meta.name, "Transform") or (movesItself(meta) and self.shelf.get(&session.world, entity, meta) != null);
            // Only that: a gun is touched by every shot, and would never be
            // handed over while it fires.
            if (!moved) continue;
            remote.mode = .held;
            remote.held = .{ .number = prediction.action.number };
        }
    }

    /// The thing an action broke that `piece` is of: right after, its pieces
    /// lie where it stands, and each is a node of its file.
    fn wholeOf(world: *const World, journal: *const WorldJournal, piece: Entity) ?EntityRef {
        const collider = world.getComponent(piece, components.Collider) orelse return null;
        const lies = world.getComponent(piece, components.Transform) orelse return null;
        for (0..journal.changeCount()) |place| {
            const change = journal.change(place);
            if (change.type_id != components.breakable_meta.type_id) continue;
            const whole = change.who.get(world) orelse continue;
            const breakable = world.getComponent(whole, components.Breakable) orelse continue;
            if (breakable.pieces_len == 0 or !std.mem.startsWith(u8, collider.getMesh(), breakable.getPieces())) continue;
            if (@reduce(.And, world_matrices.transformOf(world, whole).position == lies.position)) return change.who;
        }
        return null;
    }

    /// **What the shelf cannot know by itself**: a door another player opened
    /// stands open in the snapshots while its shelved `open` still says shut.
    /// Both, and the switches that work them, are read off the picture.
    fn freshen(self: *ClientActions, session: *Session) void {
        const world = &session.world;
        const door_meta = session.registry.getMetaByName("Door") orelse return;
        const switch_meta = session.registry.getMetaByName("Switch") orelse return;
        for (self.shelf.entities.keys()) |entity| {
            const remote = self.remoteOf(entity) orelse continue;
            self.shelf.refresh(world, entity, remote.layout);
            const bytes = self.shelf.get(world, entity, door_meta) orelse continue;
            if (remote.mode != .proxy) continue;
            components.door_mod.readFrom(world, entity, @ptrCast(@alignCast(bytes.ptr)), remote.heading());
        }
        for (self.shelf.entities.keys()) |entity| {
            const bytes = self.shelf.get(world, entity, switch_meta) orelse continue;
            const worked: *components.Switch = @ptrCast(@alignCast(bytes.ptr));
            if (worked.link_len == 0) continue;
            for (self.shelf.entities.keys()) |other| {
                const found = self.shelf.get(world, other, door_meta) orelse continue;
                const door: *const components.Door = @ptrCast(@alignCast(found.ptr));
                if (!std.mem.eql(u8, door.getLink(), worked.getLink())) continue;
                worked.state = door.open;
                break;
            }
        }
    }

    // ─── What the host says ─────────────────────────────────────────────

    /// A snapshot of the host's tick `tick` says which actions are decided.
    pub fn answered(self: *ClientActions, session: *Session, answers: *const actions.Answers, tick: u64) void {
        self.outbox.drop(answers.up_to);
        const state = &session.actions;
        var index: usize = 0;
        while (index < self.under_way.items.len) {
            const prediction = self.under_way.items[index];
            const action = &prediction.action;
            if (action.number > answers.up_to) return;
            if (prediction.decided) |before| {
                // An older snapshot that came late: it has it in it as well.
                prediction.decided = @min(before, tick);
                index += 1;
                continue;
            }
            prediction.decided = tick;
            prediction.entries = answers.entries;
            const refusal = answers.refusalOf(action.number);
            if (refusal) |reason| {
                state.stats.refused += 1;
                state.note(action, self.owner().tick, .taken_back, reason);
                self.takeBack(session, prediction);
            } else {
                state.stats.confirmed += 1;
                state.note(action, self.owner().tick, .confirmed, null);
            }
            if (prediction.target) |target| {
                // Its id is not told on once somebody else has it.
                action.target = target.get(&session.world);
                self.learn(action, target, refusal);
            }
            if (session.scripts) |scripts| action_calls.queueDecision(scripts, action, refusal);
            if (refusal == null) {
                index += 1;
                continue;
            }
            _ = self.under_way.orderedRemove(index);
            self.drop(session, prediction);
        }
    }

    /// What an answer about one of the engine's actions says of its target.
    fn learn(self: *ClientActions, action: *const Action, target: EntityRef, refusal: ?*const actions.Reason) void {
        if (action_handlers.componentOf(action.name.slice()) == null) return;
        const reason = refusal orelse {
            _ = self.unshown.remove(target.entity);
            return;
        };
        if (!std.mem.eql(u8, reason.slice(), action_handlers.has_it_otherwise)) return;
        self.unshown.put(self.allocator, target.entity, .{ .who = target, .ask_at = self.owner().tick + ask_again_ticks }) catch {};
    }

    /// **The host refused it**: as if this machine had never shown it.
    fn takeBack(self: *ClientActions, session: *Session, prediction: *Prediction) void {
        const world = &session.world;
        const client = self.owner();
        if (prediction.target) |target| {
            if (prediction.action.name.slice()[0] == '@') self.block(target);
        }
        // What was started after it found what it had done.
        for (self.under_way.items) |later| {
            if (later.action.number > prediction.action.number) later.undo.forgetEarlier(session, &prediction.undo);
        }
        // What it made goes first: nothing else is about it.
        var index: usize = 0;
        while (prediction.undo.journal.spawned(index)) |who| : (index += 1) {
            if (who.get(world)) |entity| neverWas(session, entity);
        }
        self.wakeShelf(session);
        prediction.undo.takeBackLater(session, .{ .ctx = self, .call = snapshotsPlace });
        self.sleepShelf(session);
        self.putAway(session, &prediction.undo.journal);
        self.settleGhosts(session, prediction, true);
        var remotes = client.remotes.valueIterator();
        while (remotes.next()) |remote| {
            if (remote.mode == .held and remote.held.number == prediction.action.number) self.release(session, remote);
        }
        client.hurry();
    }

    /// What came back of the host's half, a behaviour an action had taken off
    /// one of its things, waits on the shelf again: the host runs it.
    fn putAway(self: *ClientActions, session: *Session, journal: *const WorldJournal) void {
        for (0..journal.changeCount()) |place| {
            const change = journal.change(place);
            if (change.before == null or change.after != null) continue;
            const thing = change.who.get(&session.world) orelse continue;
            const meta = session.registry.getMeta(change.type_id) orelse continue;
            if (self.isTheirs(&session.world, thing) and !sync.isKept(meta.name, meta.category)) self.shelf.putOne(&session.world, thing, meta);
        }
    }

    /// Where a replicated entity stands is the snapshots' to put right, and
    /// the own player's its corrections'.
    fn snapshotsPlace(ctx: *anyopaque, entity: Entity, meta: *const ComponentMeta) bool {
        const self: *ClientActions = @ptrCast(@alignCast(ctx));
        return std.mem.eql(u8, meta.name, "Transform") and self.remoteOf(entity) != null;
    }

    /// **What an action took away, once the host has spoken**: back when the
    /// host has it still, and gone for good when it has not. The last to go is
    /// the first to come, so a parent is there before what hangs under it.
    fn settleGhosts(self: *ClientActions, session: *Session, prediction: *Prediction, refused: bool) void {
        const world = &session.world;
        const gone = prediction.undo.journal.removed();
        var index = prediction.ghosts.items.len;
        while (index > 0) {
            index -= 1;
            const ghost = &prediction.ghosts.items[index];
            const was = for (gone) |*one| {
                if (one.who.entity == ghost.who.entity) break one;
            } else continue;
            const back = self.comesBack(world, prediction, ghost, was, refused);
            if (!back and ghost.host != null) continue;
            // The empty one keeps the place, unless its id is somebody else's now.
            const local = ghost.who.get(world) orelse continue;
            world.destroyEntity(local);
            if (!back or !prediction.undo.journal.reviveOne(world, was)) continue;
            ghost.back = true;
            // It is the one it was: what ran here does again, and no more.
            if (self.isTheirs(world, local)) self.strip(session, local, ghost.host != null);
            const host_id = ghost.host orelse continue;
            const client = self.owner();
            const remote = client.remotes.getPtr(host_id) orelse continue;
            const is_own = std.mem.indexOfScalar(Entity, client.owned.items, host_id) != null;
            remote.mode = if (is_own) .owned else if (remote.born != null) .held else .proxy;
            remote.forgetDrawn();
        }
    }

    /// Whether the host has it still. What is not replicated goes the way of
    /// what it hung under.
    fn comesBack(self: *ClientActions, world: *const World, prediction: *const Prediction, ghost: *const Ghost, was: *const Gone, refused: bool) bool {
        if (was.never) return false;
        if (ghost.back) return true;
        if (ghost.host) |host_id| {
            const remote = self.owner().remotes.getPtr(host_id) orelse return false;
            return remote.mode == .ghost;
        }
        if (self.isMadeAnew(was.who)) return false;
        const above = was.place.parent orelse return refused;
        for (prediction.undo.journal.removed()) |*other| {
            if (!other.who.eql(above)) continue;
            for (prediction.ghosts.items) |*empty| {
                if (empty.who.entity == above.entity) return self.comesBack(world, prediction, empty, other, refused);
            }
        }
        return refused and above.isAlive(world);
    }

    /// Whether the host told of `who`, which one action made here, while another
    /// had taken it away: then the host's own comes in its place, and now.
    fn isMadeAnew(self: *ClientActions, who: EntityRef) bool {
        var remotes = self.owner().remotes.valueIterator();
        while (remotes.next()) |remote| {
            if (remote.mode != .held or remote.local != sparse_set.null_entity or remote.born != who.born) continue;
            remote.gone_ticks = client_mod.gone_early_ticks;
            return true;
        }
        return false;
    }

    /// **The authority rule on a thing an action made here**, once the host's
    /// word has come: its script and those of its parts are over, without an
    /// `on_destroy`, for the host runs them, and their behaviours are put away.
    fn giveUp(self: *ClientActions, session: *Session, thing: Entity) void {
        const world = &session.world;
        const parts: []EntityRef = description.allParts(self.allocator, world, thing) catch &.{};
        defer self.allocator.free(parts);
        letScriptGo(session, thing);
        self.strip(session, thing, true);
        for (parts) |part| {
            const entity = part.get(world) orelse continue;
            if (self.isOwn(world, entity)) continue;
            letScriptGo(session, entity);
            self.strip(session, entity, false);
        }
    }

    fn letScriptGo(session: *Session, entity: Entity) void {
        if (session.scripts) |scripts| scripts.letGo(entity);
    }

    /// Out of this world what only this machine had, as if it had never been
    /// there: its script says no farewell.
    fn neverWas(session: *Session, entity: Entity) void {
        letScriptGo(session, entity);
        // (Of what has gone in the game, the smoke would hang on a while.)
        if (session.effects.findOwned(entity)) |instance| session.effects.stopInstance(instance, .now);
        procgen_ops.destroyWithGround(session, entity);
    }

    // ─── The picture ────────────────────────────────────────────────────

    /// **The actions under way, on top of what the snapshots just wrote**
    /// (right after `Client.drawOthers`).
    pub fn overlay(self: *ClientActions, session: *Session) void {
        self.written.clearRetainingCapacity();
        for (self.under_way.items) |prediction| {
            const journal = &prediction.undo.journal;
            for (0..journal.changeCount()) |place| self.overlayOne(session, prediction, journal.change(place));
        }
    }

    fn overlayOne(self: *ClientActions, session: *Session, prediction: *const Prediction, change: anytype) void {
        const world = &session.world;
        const entity = change.who.get(world) orelse return;
        const remote = self.remoteOf(entity) orelse return;
        if (remote.mode == .waiting or remote.mode == .ghost) return;
        const meta = session.registry.getMeta(change.type_id) orelse return;
        if (std.mem.eql(u8, meta.name, "Transform") or !remote.layout.sends(meta)) return;
        // What moves a held one runs here, and no snapshot writes it.
        if (remote.mode == .held and movesItself(meta)) return;
        const base = remote.shown() orelse return;
        // The record drawn has it in it: the host's word from here on.
        if (prediction.decided) |tick| {
            if (base.tick >= tick) return;
        }
        if (change.after == null) return world.removeComponentByMeta(entity, meta);
        const live = world.getComponentByMetaMut(entity, meta) orelse {
            world.setComponentByMeta(entity, meta, change.after.?) catch {};
            return;
        };
        self.scratch.resize(self.allocator, meta.size) catch return;
        const copy = self.scratch.items;
        @memcpy(copy, live[0..meta.size]);
        if (!self.isWritten(entity, change.type_id)) {
            // The record's own value, not one already half way to the next.
            replication.writeComponent(remote.layout, meta, copy.ptr, &base.record, self.owner().entityMap());
            self.written.append(self.allocator, .{ .entity = entity, .type_id = change.type_id }) catch {};
        }
        change.forward(meta, copy.ptr);
        replication.copySent(remote.layout, meta, copy.ptr, live);
    }

    fn isWritten(self: *const ClientActions, entity: Entity, type_id: u64) bool {
        for (self.written.items) |one| {
            if (one.entity == entity and one.type_id == type_id) return true;
        }
        return false;
    }

    /// **A held entity's frame**: `place` is where the snapshots have it at
    /// the render clock. They take over again once the two agree.
    pub fn handBack(self: *ClientActions, session: *Session, remote: *client_mod.Remote, place: replication.Place) void {
        const world = &session.world;
        const client = self.owner();
        // What stands nowhere has no place to disagree about.
        const transform = if (world.getComponent(remote.local, components.Transform)) |found| found.* else components.Transform{};
        const here = [3]f32{ transform.position[0], transform.position[1], transform.position[2] };
        // A place that is not sent is nothing to disagree about.
        const there = place.position orelse here;
        const moved = client_mod.distance(here, remote.held.here) > 0.001 or client_mod.distance(there, remote.held.there) > 0.001;
        remote.held.still = if (moved) 0 else remote.held.still + 1;
        remote.held.here = here;
        remote.held.there = there;
        // Not before the snapshots drawn are from after the decision.
        const decided = self.decidedAt(remote.held.number) orelse return;
        if (client.render_tick < @as(f64, @floatFromInt(decided + remote.late + begun_ticks))) return;
        remote.held.waited += 1;
        var turn: f32 = 0;
        const rotation: [4]f32 = transform.rotation;
        for (place.rotation orelse rotation, rotation) |lane, own| turn += lane * own;
        const agrees = client_mod.distance(here, there) <= same_place and @abs(turn) >= same_turn;
        // The own player's goes on here: it is in the present, and never where
        // the snapshots draw it.
        const goes_on = remote.born != null and self.isOwn(world, remote.local);
        if (!goes_on and !agrees and remote.held.still < still_ticks and remote.held.waited < held_max_ticks) return;
        self.release(session, remote);
    }

    /// The host tick by which action `number` was decided; null while it is
    /// not. An action settled and forgotten was decided long ago.
    fn decidedAt(self: *const ClientActions, number: u32) ?u64 {
        for (self.under_way.items) |prediction| {
            if (prediction.action.number == number) return prediction.decided;
        }
        return 0;
    }

    /// The snapshots draw `remote` again, from where it stands: what is
    /// between the two fades (`Client.smooth`). What an action made here is
    /// from then on as if the host alone had made it: the own player's goes on
    /// here with the rest of theirs, and of anything else the picture stays.
    fn release(self: *ClientActions, session: *Session, remote: *client_mod.Remote) void {
        const client = self.owner();
        remote.forgetDrawn();
        if (remote.born != null) {
            // It goes when the host's does.
            client.settleMade(remote);
            if (self.isOwn(&session.world, remote.local)) {
                remote.mode = .owned;
                return client.own(client.hostOf(remote.local)) catch {};
            }
            self.giveUp(session, remote.local);
        } else self.strip(session, remote.local, true);
        remote.mode = .proxy;
        const transform = session.world.getComponent(remote.local, components.Transform) orelse return;
        remote.released_at = .{ transform.position[0], transform.position[1], transform.position[2] };
        client.settleBody(session, remote);
    }

    // ─── Things made ────────────────────────────────────────────────────

    /// The host says it made `host_id` in action `number`. The one this client
    /// made then, to be the host's from now on; null when it made none.
    pub fn adopt(self: *ClientActions, session: *Session, number: u32, ordinal: u8) ?Adopted {
        for (self.under_way.items) |prediction| {
            if (prediction.action.number != number) continue;
            for (prediction.made.items) |*one| {
                if (one.ordinal != ordinal or one.adopted) continue;
                one.adopted = true;
                return .{ .local = one.who.get(&session.world), .born = one.who.born, .number = number };
            }
        }
        return null;
    }

    /// The action of this machine's player that made `entity`, however long
    /// ago the host confirmed it: a bullet lands seconds later.
    pub fn madeBy(self: *const ClientActions, world: *const World, entity: Entity) ?Maker {
        for (0..@min(self.maker_count, self.makers.len)) |back| {
            const one = self.makers[(self.maker_count - 1 - back) % self.makers.len];
            if (one.who.eql(.of(world, entity))) return one;
        }
        return null;
    }

    pub const Maker = struct {
        who: EntityRef = .none,
        number: u32 = 0,
        /// Its place among the replicated entities the action made.
        ordinal: u8 = 0,
    };

    pub const Adopted = struct {
        /// Null: it has come and gone here already (a bullet that hit).
        local: ?Entity,
        born: u64,
        number: u32,
    };

    // ─── The frame ──────────────────────────────────────────────────────

    /// The client's step is over: send what the host has not decided, and let
    /// go of what it has.
    pub fn endFrame(self: *ClientActions, session: *Session, tick: u64) error{OutOfMemory}!void {
        const client = self.owner();
        const due = self.outbox.due(tick);
        if (due.len > 0) {
            var buffer: [channel_mod.max_message_len]u8 = undefined;
            var count = due.len;
            while (count > 0) : (count /= 2) {
                const bytes = actions.encode(&buffer, due[0..count]) orelse continue;
                const host_peer = client.net.hostPeer() orelse break;
                client.net.send(host_peer.id, .actions, bytes, false) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
                break;
            }
        }
        var index: usize = 0;
        while (index < self.under_way.items.len) {
            const prediction = self.under_way.items[index];
            if (prediction.decided == null) break;
            prediction.age += 1;
            if (!self.isSettled(&session.world, prediction)) {
                index += 1;
                continue;
            }
            self.finish(session, prediction);
            _ = self.under_way.orderedRemove(index);
            self.drop(session, prediction);
        }
    }

    /// Whether all this machine shows of what `prediction` was about is the
    /// host's word from after it. A bad wire may hold up what came and went; a
    /// thing that is sent seldom is told of later than the rest, and drawn later.
    fn isSettled(self: *ClientActions, world: *const World, prediction: *const Prediction) bool {
        const client = self.owner();
        if (prediction.age < settle_ticks or !client.roster.hasRead(prediction.entries)) return false;
        var later: u64 = 0;
        const journal = &prediction.undo.journal;
        for (0..journal.changeCount()) |place| {
            const thing = journal.change(place).who.get(world) orelse continue;
            const remote = self.remoteOf(thing) orelse continue;
            const replicated = world.getComponent(thing, components.Replicated) orelse continue;
            later = @max(later, sync.sendInterval(replicated, client.options.snapshot_interval) + remote.late);
        }
        return client.render_tick >= @as(f64, @floatFromInt(prediction.decided.? + settle_ticks + later));
    }

    /// Confirmed, and every snapshot drawn is from after it: what the host
    /// did not do too goes, with what is under it.
    fn finish(self: *ClientActions, session: *Session, prediction: *Prediction) void {
        const world = &session.world;
        self.settleGhosts(session, prediction, false);
        self.mend(session, prediction);
        for (prediction.made.items) |*one| {
            if (one.adopted) continue;
            const thing = one.who.get(world) orelse continue;
            // What the action made under it, the last first: destroying one
            // lets go of what hangs under it.
            var left: usize = 0;
            while (prediction.undo.journal.spawned(left) != null) left += 1;
            while (left > 0) {
                left -= 1;
                const part = prediction.undo.journal.spawned(left).?.get(world) orelse continue;
                if (world.getComponent(part, components.Replicated) == null and relevance.holderOf(world, part) == thing) neverWas(session, part);
            }
            neverWas(session, thing);
        }
    }

    /// **What it did here to a thing the host left alone** goes back, and the
    /// pieces of it go: the blow fell on another there, one that a refused
    /// action had broken on this machine alone. The snapshots tell by a component
    /// the action took off here and the host never did.
    fn mend(self: *ClientActions, session: *Session, prediction: *Prediction) void {
        const world = &session.world;
        const journal = &prediction.undo.journal;
        for (0..journal.changeCount()) |place| {
            const change = journal.change(place);
            if (change.after != null) continue;
            const thing = change.who.get(world) orelse continue;
            const remote = self.remoteOf(thing) orelse continue;
            if (!stayed(remote, prediction.decided orelse continue, change.type_id)) continue;
            for (prediction.pieces.items) |one| {
                if (!one.of.eql(change.who)) continue;
                if (one.who.get(world)) |piece| neverWas(session, piece);
            }
            self.wakeShelf(session);
            journal.takeBackOf(world, &session.registry, change.who, .{ .ctx = self, .call = snapshotsPlace });
            self.sleepShelf(session);
            self.putAway(session, journal);
        }
    }

    /// Whether the host's has this component, and had it in every snapshot since
    /// its tick `decided`. One that was without it for a while was not left
    /// alone: a later action, or a script, put the component back.
    fn stayed(remote: *const client_mod.Remote, decided: u64, type_id: u64) bool {
        const drawn = remote.shown() orelse return false;
        for (remote.layout.slots, 0..) |slot, index| {
            if (slot.source != .presence or slot.meta.type_id != type_id) continue;
            for (remote.history[0..remote.count]) |*received| {
                if (received.tick >= decided and received.record.values[index] == 0) return false;
            }
            return drawn.record.values[index] != 0;
        }
        return false;
    }

    /// The behaviours are over: what the own player touched in them, or
    /// pulled, of the host's things is asked for. Those are on the shelf, and
    /// `Collectible.tick` and `Switch.tick` left them alone.
    pub fn touch(self: *ClientActions, session: *Session) void {
        const context = session.actions.context orelse return;
        const world = &session.world;
        const client = self.owner();
        const collectible_meta = session.registry.getMetaByName("Collectible") orelse return;
        const switch_meta = session.registry.getMetaByName("Switch") orelse return;
        var own: [max_own]Entity = undefined;
        const candidates = components.player_slot_mod.entitiesOf(world, self.slot, &own);
        if (candidates.len == 0) return;
        var index: usize = 0;
        // By index: an action may put a thing on the shelf, or take one off.
        while (index < self.shelf.entities.count()) : (index += 1) {
            const entity = self.shelf.entities.keys()[index];
            const remote = self.remoteOf(entity);
            if (remote) |found| {
                if (found.mode == .ghost) continue;
            }
            if (self.shelf.get(world, entity, collectible_meta)) |bytes| {
                const pickup: *const components.Collectible = @ptrCast(@alignCast(bytes.ptr));
                if (components.collectible_mod.inReach(world, entity, pickup, candidates, 0) != null) {
                    if (remote) |found| self.shelf.refresh(world, entity, found.layout);
                    if (pickup.enabled and !pickup.taken and !self.isBlocked(world, entity, client.tick)) {
                        self.touched(session, "@collect", entity);
                        continue;
                    }
                }
            }
            if (self.shelf.get(world, entity, switch_meta)) |bytes| {
                const worked: *components.Switch = @ptrCast(@alignCast(bytes.ptr));
                if (components.switch_mod.workedBy(context, entity, worked, candidates) and !self.isBlocked(world, entity, client.tick)) {
                    self.touched(session, "@use", entity);
                }
            }
        }
    }

    /// Whether `component` of `entity` is in this world only for what the
    /// snapshots say of it ("Spawner.count"), the scene's settings around it
    /// (`Client.startOf`): the host works it.
    pub fn isPicture(self: *ClientActions, session: *const Session, entity: Entity, component: []const u8) bool {
        const remote = self.remoteOf(entity) orelse return false;
        if (remote.mode == .owned or self.isOwn(&session.world, entity)) return false;
        // Where a thing that an action made here is no snapshot says before it is
        // handed over (`Client.drawHeld`): until then it goes its own way.
        if (remote.mode == .held and remote.born != null and std.mem.eql(u8, component, "Transform")) return false;
        const meta = session.registry.getMetaByName(component) orelse return false;
        return remote.layout.sends(meta);
    }

    /// Whether the picture of a shot ends at `entity`: it has a `Health` on
    /// the host, as far as this machine knows.
    pub fn landsOn(self: *ClientActions, session: *const Session, entity: Entity) bool {
        const meta = session.registry.getMetaByName("Health") orelse return false;
        const bytes = self.shelf.get(&session.world, entity, meta) orelse return false;
        const health: *const components.Health = @ptrCast(@alignCast(bytes.ptr));
        return health.vulnerable();
    }

    fn touched(self: *ClientActions, session: *Session, name: []const u8, target: Entity) void {
        // An action made it here, and the host has not told of it yet.
        if (self.nameOf(&session.world, target) == null) return;
        const started = action_ops.start(session, .{ .name = name, .slot = self.slot, .target = target, .phase = .behaviours });
        // Asked once: whatever this machine or the host says, not every tick.
        if (started == .refused) self.block(.of(&session.world, target));
    }

    fn block(self: *ClientActions, who: EntityRef) void {
        self.blocked.put(self.allocator, who.entity, .{ .who = who, .until = self.owner().tick + blocked_ticks }) catch {};
    }

    fn isBlocked(self: *ClientActions, world: *const World, entity: Entity, tick: u64) bool {
        const one = self.blocked.get(entity) orelse return false;
        if (tick < one.until and one.who.isAlive(world)) return true;
        _ = self.blocked.remove(entity);
        return false;
    }
};

test {
    _ = @import("client_actions_tests.zig");
    _ = @import("heard_tests.zig");
    _ = @import("made_here_tests.zig");
    _ = @import("refused_tests.zig");
}
