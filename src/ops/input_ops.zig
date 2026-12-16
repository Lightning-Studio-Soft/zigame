//! **The players' input** (docs/PROJECT_FORMAT.md -> "Input map"): the
//! sixteen player slots and what feeds them (the keyboard, injected input,
//! network frames), the input map's actions and its two ops, and rumble.
//! `Session` keeps the public ones as methods and wires the ops into its
//! vtable.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const screen_ops = @import("screen_ops.zig");
const controller_ops = @import("controller_ops.zig");
const join_ops = @import("join_ops.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const World = world_mod.World;
const components = @import("../components/mod.zig");
const scripting = @import("../scripting/scripting.zig");
const snapshot_input = @import("../scripting/input.zig");
const fighting = @import("../fighting/fighting.zig");
const harness = @import("../harness/harness.zig");
const inject_mod = harness.input;
const input_frame_mod = @import("../net/input_frame.zig");
const input_map = @import("../runtime/input_map.zig");
const action_map_mod = @import("../runtime/action_map.zig");
const haptics_mod = @import("../runtime/haptics.zig");
const local_players = @import("../runtime/local_players.zig");
const Entity = api.Entity;
const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// Log the detail of a failure and return its `api.Error`.
fn fail(comptime what: []const u8, detail: anytype, mapped: api.Error) api.Error {
    log.err(what ++ ": {s}", .{detail});
    return mapped;
}

/// The input snapshot scripts read (`zigame.input`); the host fills it as
/// events arrive. Null when the runtime is not running.
pub fn scriptInput(self: *Session) ?*scripting.InputSnapshot {
    const scripts = self.scripts orelse return null;
    return &scripts.input;
}

/// A fighter's controls: an action in its player's slot (docs/NETWORKING.md
/// -> "Players"; slot 1 is the script input snapshot), by its plain name and
/// its prefixed one. A player nobody here holds a controller for borrows the
/// keyboard's slot for its prefixed names (`p2_light`: two people at one
/// keyboard); one with a controller (or the keyboard) of its own, and every
/// player of a network match, reads only its own slot (docs/FIGHTING.md ->
/// "Two people").
pub fn fightInput(self: *Session) fighting.system.InputSource {
    return .{ .context = self, .heldFn = struct {
        fn held(context: *anyopaque, player: u8, name: []const u8) bool {
            const session: *Session = @ptrCast(@alignCast(context));
            const snapshot = playerInput(session, player) orelse return false;
            return snapshot.actionDown(name);
        }
    }.held, .borrowFn = struct {
        fn borrow(context: *anyopaque, player: u8) u8 {
            const session: *Session = @ptrCast(@alignCast(context));
            if (session.matchPlayer() != null) return 0;
            const controllers = &session.controllers;
            if (controllers.keyboard == player or controllers.drives(player)) return 0;
            return controllers.keyboard;
        }
    }.borrow };
}

/// Every hit, block, throw, tech, KO, and round/match transition goes into:
/// 1) the event trace (`zigame events . --kind fight`, combat events),
/// 2) `session.bus` (so reaction rows on the stage or fighters can react), and
/// 3) `session.scripts` (so `zigame.on("hit" / "block" / "ko" / "round_start" / ...)` gets full details).
pub fn fightEvents(self: *Session) fighting.system.EventSink {
    return .{
        .context = self,
        .recordFn = struct {
            fn record(context: *anyopaque, stage: Entity, attacker: Entity, defender: Entity, event: fighting.match.Event, move_name: []const u8) void {
                const session: *Session = @ptrCast(@alignCast(context));
                session.event_log.recordFmt(.fight, attacker, session.world.getName(attacker) orelse "", "{{\"kind\":\"{s}\",\"move\":{f},\"target\":{d},\"damage\":{d},\"hitstop\":{d},\"counter_hit\":{}}}", .{
                    @tagName(event.kind),
                    std.json.fmt(move_name, .{}),
                    defender,
                    event.damage,
                    event.hitstop,
                    event.counter_hit,
                });
                if (session.scripts) |scripts| {
                    scripts.queueFightEvent(stage, attacker, defender, event, move_name);
                }
                const bus_topic: []const u8 = switch (event.kind) {
                    .hit => "fight_hit",
                    .block => "fight_block",
                    .throw => "fight_throw",
                    .tech => "fight_tech",
                    .ko => "fight_ko",
                    .whiff => "fight_whiff",
                    .round_start => "round_start",
                    .round_end => "round_end",
                    .match_end => "match_end",
                };
                var bus_event = components.event_bus.Event{
                    .kind = .custom,
                    .source = attacker,
                    .other = defender,
                    .number = @floatFromInt(event.damage),
                    .from_script = true, // Lua already received the rich fight payload above.
                };
                bus_event.setName(bus_topic);
                session.bus.emit(bus_event);
            }
        }.record,
        .phaseFn = struct {
            fn notify(context: *anyopaque, stage: Entity, winner: Entity, loser: Entity, event: fighting.match.Event) void {
                const session: *Session = @ptrCast(@alignCast(context));
                if (session.scripts) |scripts| {
                    scripts.queueFightEvent(stage, winner, loser, event, "");
                }
                var bus_event = components.event_bus.Event{
                    .kind = .custom,
                    .source = stage,
                    .other = winner,
                    .number = @floatFromInt(event.damage),
                    .from_script = true,
                };
                bus_event.setName(@tagName(event.kind));
                session.bus.emit(bus_event);
            }
        }.notify,
    };
}

/// **One player slot's snapshot**, counted from 1 (slot 1 is
/// `scriptInput`); null when the runtime is not running or the slot is
/// not one the session has (docs/NETWORKING.md -> "Players").
pub fn playerInput(self: *Session, slot: u8) ?*scripting.InputSnapshot {
    const scripts = self.scripts orelse return null;
    return scripts.playerInput(slot);
}

/// **One player slot's injector**, counted from 1 (slot 1 is `injected`);
/// null for a slot the session does not have.
pub fn playerInjector(self: *Session, slot: u8) ?*inject_mod.InjectedInput {
    if (slot == 0 or slot > inject_mod.max_players) return null;
    if (slot == 1) return &self.injected;
    return &self.player_injected[slot - 2];
}

/// Queue an injection on the slot it names — the one door every injector
/// (the op, the play-test host, the replay runner) goes through.
pub fn submitInjection(self: *Session, request: inject_mod.Request) inject_mod.Error!void {
    if (request.kind == .controller) return controller_ops.submit(self, request);
    if (request.kind == .join) return join_ops.submit(self, request);
    const injector = playerInjector(self, request.player) orelse return error.NoSuchPlayer;
    return injector.submit(request);
}

/// **What one slot is pressing right now, as a frame** (docs/NETWORKING.md
/// → "Input frames"): the slot's raw keys as the host fed them plus its
/// queued injections, through the project's map, read out as actions.
/// Touches nothing: the snapshot is copied and the injector only read.
pub fn captureInputFrame(self: *Session, slot: u8) input_frame_mod.InputFrame {
    var frame: [1]input_frame_mod.InputFrame = .{.{}};
    captureInputPages(self, slot, &frame);
    return frame[0];
}

/// `captureInputFrame` as many pages as `out` holds (a map of more than 64
/// digital or 8 axis actions: `input_frame.Shape`).
pub fn captureInputPages(self: *Session, slot: u8, out: []input_frame_mod.InputFrame) void {
    @memset(out, .{});
    const live = playerInput(self, slot) orelse return;
    // A copy shares the live snapshot's lent rows: it gets the scratch set.
    lendRows(self);
    var scratch = live.*;
    self.input_rows.copyInto(scratch_set, &scratch);
    if (playerInjector(self, slot)) |injector| injector.apply(&scratch);
    self.input_map.apply(&scratch);
    input_frame_mod.capturePages(&self.input_map, &scratch, out);
}

/// **The next tick's input, one frame per slot from 1** — and from now on
/// the ONLY input the ticks take, until `useLocalInput`. More frames than
/// slots are dropped. Frames of one page: `setNetworkFrames` for more.
pub fn setNetworkInputs(self: *Session, frames: []const input_frame_mod.InputFrame) void {
    setNetworkFrames(self, frames, 1);
}

/// `setNetworkInputs` with each slot's frame `pages` pages, one after
/// another. Kept in as many as this map's frames have (sized when the map
/// changed, `lendRows`): pages past them are dropped, those missing empty.
pub fn setNetworkFrames(self: *Session, frames: []const input_frame_mod.InputFrame, pages: usize) void {
    lendRows(self);
    const per = @max(pages, 1);
    const room = netPages(self);
    const store = netStore(self);
    const count: u8 = @intCast(@min(frames.len / per, inject_mod.max_players));
    for (0..count) |index| {
        const into = store[index * room ..][0..room];
        const kept = @min(room, per);
        @memcpy(into[0..kept], frames[index * per ..][0..kept]);
        @memset(into[kept..], .{});
    }
    self.net_frame_count = count;
    self.input_source = .network;
}

/// Pages of each slot's network frame the session keeps.
fn netPages(self: *const Session) usize {
    const rows = &self.input_rows;
    return if (rows.shape.frame_pages > 1 and rows.frames.len != 0) rows.shape.frame_pages else 1;
}

fn netStore(self: *Session) []input_frame_mod.InputFrame {
    return if (netPages(self) > 1) self.input_rows.frames else &self.net_frames;
}

/// Back to the injectors and the host's keys.
pub fn useLocalInput(self: *Session) void {
    self.input_source = .local;
    self.net_frame_count = 0;
}

/// The network frames into every slot's snapshot — the same call on every
/// machine — then the menu's latch, as for local input.
pub fn applyNetworkInputs(self: *Session) void {
    var slot: u8 = 1;
    while (slot <= self.net_frame_count) : (slot += 1) {
        const snapshot = playerInput(self, slot) orelse continue;
        const room = netPages(self);
        input_frame_mod.applyPages(netStore(self)[(slot - 1) * room ..][0..room], &self.input_map, snapshot);
        if (self.screens.capturesInput()) latchGameActions(self, snapshot);
    }
}

/// A screen with the input takes the game's own actions away from one
/// slot's snapshot (docs/UI.md -> "Pausing and capturing"): a digital
/// action is latched until it is let go, an axis reads 0.
pub fn latchGameActions(self: *Session, snapshot: *scripting.InputSnapshot) void {
    for (self.input_map.slice()) |*action| {
        const name = action.getName();
        if (name.len == 0 or screen_ops.isUiAction(name)) continue;
        switch (action.kind) {
            .digital => snapshot.latchAction(name),
            .axis => snapshot.setAxis(name, 0) catch {},
        }
    }
}

/// Whether an input action is down this frame, for a `Shooter` and an
/// `interact` `Switch`. The action is looked up in the same table
/// `inject_input` and the hosts use (`runtime/input_map.zig`), so a
/// behaviour is bound to an action and never to a key.
pub fn actionIsDown(ctx: *anyopaque, action: []const u8) bool {
    return actionIsDownSlot(ctx, 1, action);
}

/// Whether `action` is down for player slot `slot` (1-based).
pub fn actionIsDownSlot(ctx: *anyopaque, slot: u8, action: []const u8) bool {
    const self = from(ctx);
    const snapshot = playerInput(self, slot) orelse return false;
    // A menu with the input has it: the same `fire` that shoots does
    // nothing while the pause screen is up (docs/UI.md).
    if (self.screens.capturesInput() and !screen_ops.isUiAction(action)) return false;
    const found = self.input_map.find(action) orelse return false;
    // A digital action reads the snapshot's own table, which is where a
    // press a menu took stays latched until it is let go: a behaviour
    // (the `PlayerController`'s jump) and a script see the same thing.
    if (found.kind == .digital) return snapshot.actionDown(found.getName());
    return self.input_map.down(snapshot, action);
}

/// Whether the project's input map has `action`.
pub fn actionIsBound(ctx: *anyopaque, action: []const u8) bool {
    return from(ctx).input_map.find(action) != null;
}

/// How far an action is pushed this frame, for a `PlayerController`: a key
/// is 1, a stick is itself.
pub fn actionValue(ctx: *anyopaque, action: []const u8) f32 {
    return actionValueSlot(ctx, 1, action);
}

/// How far `action` is pushed for player slot `slot` (1-based).
pub fn actionValueSlot(ctx: *anyopaque, slot: u8, action: []const u8) f32 {
    const self = from(ctx);
    const snapshot = playerInput(self, slot) orelse return 0;
    if (self.screens.capturesInput() and !screen_ops.isUiAction(action)) return 0;
    const found = self.input_map.find(action) orelse return 0;
    if (found.kind == .digital) return if (snapshot.actionDown(found.getName())) 1 else 0;
    return self.input_map.value(snapshot, action);
}

/// Re-read `project.json`'s input map into the live session. Called by
/// `set_input_map` and by every scene load, so an edit to the file is one
/// Play away from being felt.
pub fn reloadInputMap(self: *Session) void {
    const players = self.input_map.local_players;
    installInputMap(self, ops_mod.readInputMap(self.host_allocator, &self.project));
    controller_ops.projectPlayers(self, players);
}

/// A `rumble` reaction row. Its value is text (`low, high, seconds`); a
/// row `check` would refuse is logged and skipped rather than guessed at,
/// and so is not a request and not a row.
pub fn reactionRumble(ctx: *anyopaque, world: *const World, entity: Entity, value: []const u8) void {
    const self = from(ctx);
    const rumble = haptics_mod.parseText(value) catch {
        log.warn("reaction: rumble \"{s}\" is not up to three numbers (low, high, seconds)", .{value});
        return;
    };
    if (rumble.problem()) |problem| {
        log.warn("reaction: rumble \"{s}\": {s}", .{ value, problem.describe() });
        return;
    }
    // A SCREEN widget's row: its id means nothing in the game's world (the
    // same number may be somebody else there), so the row carries no
    // entity, and the widget's own name read from its own world.
    if (world != &self.world) {
        _ = requestRumbleAs(self, rumble, null, world.getName(entity) orelse "", .reaction);
        return;
    }
    var request = rumble;
    request.player = playerOf(self, entity);
    _ = requestRumble(self, request, entity, .reaction);
}

/// With more than one player at this machine, whose controllers `entity`'s
/// rows shake: the player who drives it. Null is player 1.
fn playerOf(self: *Session, entity: Entity) ?u8 {
    if (controller_ops.localPlayers(self) == 1) return null;
    if (self.world.getComponent(entity, components.Fighter)) |fighter| return fighter.player;
    if (self.world.getComponent(entity, components.PlayerSlot)) |slot| return slot.slot;
    return null;
}

/// `zigame.input.rumble`: the scripts' rumble hook `openWith` installs.
pub fn scriptRumble(ctx: *anyopaque, entity: ?Entity, rumble: haptics_mod.Rumble) void {
    const self = from(ctx);
    _ = requestRumble(self, rumble, entity, .script);
}

/// **One rumble, from any door** (docs/PROJECT_FORMAT.md -> "Rumble"):
/// the `rumble` trace row first — the values, who asked, and whether the
/// project's switch muted it — then, unless muted, the host's controllers.
///
/// The row never depends on hardware, and nothing this returns is handed
/// to the game (a script's call answers nothing), so a pad on the desk can
/// change neither a digest nor the trace a play test reads.
pub fn requestRumble(self: *Session, rumble: haptics_mod.Rumble, entity: ?Entity, source: haptics_mod.Source) api.RumbleResult {
    const name = if (entity) |value| self.world.getName(value) orelse "" else "";
    return requestRumbleAs(self, rumble, entity, name, source);
}

/// `requestRumble` with the trace row's name given rather than looked up
/// in the game's world (a screen widget's row).
fn requestRumbleAs(self: *Session, rumble: haptics_mod.Rumble, entity: ?Entity, name: []const u8, source: haptics_mod.Source) api.RumbleResult {
    const muted = !self.input_map.haptics;
    var detail: [haptics_mod.max_detail_len]u8 = undefined;
    self.event_log.record(.rumble, entity, name, haptics_mod.writeDetail(&detail, rumble, source, muted));
    var result = api.RumbleResult{ .connected = 0, .delivered = 0, .muted = muted, .frame = self.event_log.frame };
    const device = self.haptics orelse return result;
    if (muted) {
        result.connected = @intCast(@min(device.count(), std.math.maxInt(u8)));
        return result;
    }
    const delivery = self.controllers.rumble(device, rumble, controller_ops.matchPlayer(self));
    result.connected = delivery.connected;
    result.delivered = delivery.delivered;
    if (delivery.delivered > 0 and !rumble.isStop()) self.rumble_active = true;
    return result;
}

/// Stop a controller that may still be shaking. Every Stop and scene load
/// come through here (`resetHarness`), so a long rumble cannot outlive the
/// game that asked for it.
pub fn silenceRumble(self: *Session) void {
    if (!self.rumble_active) return;
    self.rumble_active = false;
    const device = self.haptics orelse return;
    haptics_mod.silence(device);
}

/// Install (or remove) the host's controllers for rumble. The caller owns
/// the device and must clear this (`setHaptics(null)`) before freeing it.
pub fn setHaptics(self: *Session, device: ?haptics_mod.Device) void {
    self.haptics = device;
}

/// Which of the four `ui_` directions are down right now (`Direction`
/// order).
pub fn heldDirections(self: *Session) [4]bool {
    return screen_ops.MenuInput.of(self).directions();
}

// ─── Rows a big map lends the players (docs/PROJECT_FORMAT.md -> "Input map") ──

/// Sets of rows: one per player slot, then `captureInputFrame`'s scratch.
const row_sets: usize = inject_mod.max_players + 1;
const scratch_set: usize = inject_mod.max_players;

/// **What each player's snapshot borrows past its own tables**, for a map of
/// more than an ordinary game's actions (`ActionMap.snapshotRows`). Sized when
/// the map changes, at the next `lendRows`, never per frame; empty, and
/// costing nothing, for an ordinary game.
pub const InputRows = struct {
    /// What the map asks for, read again (`known = false`) when it changes.
    wanted: action_map_mod.SnapshotRows = .{},
    known: bool = false,
    /// What `keys`, `axes` and `actions` hold, per set.
    shape: action_map_mod.SnapshotRows = .{},
    keys: []snapshot_input.KeyState = &.{},
    axes: []snapshot_input.AxisState = &.{},
    actions: []snapshot_input.KeyState = &.{},
    /// Each slot's network frame, `shape.frame_pages` pages (`setNetworkFrames`;
    /// a frame of one page is the session's own `net_frames`).
    frames: []input_frame_mod.InputFrame = &.{},

    pub fn deinit(self: *InputRows, allocator: Allocator) void {
        allocator.free(self.keys);
        allocator.free(self.axes);
        allocator.free(self.actions);
        allocator.free(self.frames);
        self.* = .{};
    }

    /// Set `index`'s rows.
    pub fn set(self: *const InputRows, index: usize) scripting.InputSnapshot.Rows {
        return .{
            .keys = self.keys[index * self.shape.keys ..][0..self.shape.keys],
            .axes = self.axes[index * self.shape.axes ..][0..self.shape.axes],
            .actions = self.actions[index * self.shape.actions ..][0..self.shape.actions],
        };
    }

    /// Give `copy` (a copy of a snapshot, still sharing its rows) set
    /// `index`, holding what the shared rows hold.
    pub fn copyInto(self: *const InputRows, index: usize, copy: *scripting.InputSnapshot) void {
        if (!self.shape.any()) return;
        const rows = self.set(index);
        copy.more_keys = @min(copy.more_keys, rows.keys.len, copy.more.keys.len);
        copy.more_axes = @min(copy.more_axes, rows.axes.len, copy.more.axes.len);
        copy.more_actions = @min(copy.more_actions, rows.actions.len, copy.more.actions.len);
        @memcpy(rows.keys[0..copy.more_keys], copy.more.keys[0..copy.more_keys]);
        @memcpy(rows.axes[0..copy.more_axes], copy.more.axes[0..copy.more_axes]);
        @memcpy(rows.actions[0..copy.more_actions], copy.more.actions[0..copy.more_actions]);
        copy.more = rows;
    }

    /// A copy of every player's rows (rollback keeps one per saved tick), not
    /// the network frames (set again before every tick).
    pub fn clone(self: *const InputRows, allocator: Allocator) error{OutOfMemory}!InputRows {
        var copy: InputRows = .{ .wanted = self.wanted, .known = self.known, .shape = self.shape };
        errdefer copy.deinit(allocator);
        copy.keys = try allocator.dupe(snapshot_input.KeyState, self.keys);
        copy.axes = try allocator.dupe(snapshot_input.AxisState, self.axes);
        copy.actions = try allocator.dupe(snapshot_input.KeyState, self.actions);
        return copy;
    }

    /// Size the sets to `wanted`, keeping what each set's first rows hold.
    fn resize(self: *InputRows, allocator: Allocator) error{OutOfMemory}!void {
        var next: InputRows = .{ .wanted = self.wanted, .known = self.known, .shape = self.wanted };
        errdefer next.deinit(allocator);
        next.keys = try allocator.alloc(snapshot_input.KeyState, row_sets * next.shape.keys);
        next.axes = try allocator.alloc(snapshot_input.AxisState, row_sets * next.shape.axes);
        next.actions = try allocator.alloc(snapshot_input.KeyState, row_sets * next.shape.actions);
        if (next.shape.frame_pages > 1) {
            next.frames = try allocator.alloc(input_frame_mod.InputFrame, inject_mod.max_players * next.shape.frame_pages);
            @memset(next.frames, .{});
        }
        for (0..row_sets) |index| {
            const old, const to = .{ self.set(index), next.set(index) };
            const keys, const axes, const actions = .{ @min(old.keys.len, to.keys.len), @min(old.axes.len, to.axes.len), @min(old.actions.len, to.actions.len) };
            @memcpy(to.keys[0..keys], old.keys[0..keys]);
            @memcpy(to.axes[0..axes], old.axes[0..axes]);
            @memcpy(to.actions[0..actions], old.actions[0..actions]);
        }
        self.deinit(allocator);
        self.* = next;
    }
};

/// **Lend every player's snapshot its rows**, sizing them first when the map
/// changed. The step calls it before any input lands; anything that copies a
/// snapshot or makes the scripts anew calls it too. Nothing to do for an
/// ordinary game.
pub fn lendRows(self: *Session) void {
    const rows = &self.input_rows;
    if (!rows.known) {
        rows.wanted = self.input_map.snapshotRows(self.allocator) catch rows.shape;
        rows.known = true;
    }
    if (!rows.wanted.any() and !rows.shape.any()) return;
    if (!std.meta.eql(rows.wanted, rows.shape)) rows.resize(self.allocator) catch |err| {
        log.err("input: no memory for the input map's {d} actions: {s}", .{ self.input_map.count, @errorName(err) });
    };
    var slot: u8 = 1;
    while (slot <= inject_mod.max_players) : (slot += 1) {
        const snapshot = playerInput(self, slot) orelse continue;
        snapshot.lend(rows.set(slot - 1));
    }
}

/// Put back what every player's rows held (`InputRows.clone`, rollback's
/// saved tick) while the map asks for the same rows, then lend them again.
pub fn restoreRows(self: *Session, saved: ?*const InputRows) void {
    if (saved) |rows| if (std.meta.eql(rows.shape, self.input_rows.shape)) {
        @memcpy(self.input_rows.keys, rows.keys);
        @memcpy(self.input_rows.axes, rows.axes);
        @memcpy(self.input_rows.actions, rows.actions);
    };
    lendRows(self);
}

/// Put the session's map in place of the one it had (which it frees), so the
/// rows are sized for it at the next `lendRows`.
pub fn installInputMap(self: *Session, map: action_map_mod.ActionMap) void {
    self.input_map.deinit();
    self.input_map = map;
    self.input_rows.known = false;
}

/// **What the players here are holding, across a scene load**, where every
/// snapshot is cleared: `take` before, `putBack` after.
pub const HeldAcross = struct {
    snapshots: [local_players.max_players]scripting.InputSnapshot = undefined,
    count: usize = 0,

    pub fn take(self: *HeldAcross, session: *Session) void {
        for (0..controller_ops.localPlayers(session)) |index| {
            const snapshot = playerInput(session, @intCast(index + 1)) orelse return;
            self.snapshots[index] = snapshot.*;
            self.count = index + 1;
        }
    }

    pub fn putBack(self: *const HeldAcross, session: *Session) void {
        // A runtime made anew has its rows only once they are lent. The
        // copies taken share the same rows, which `carryHeld` allows for.
        lendRows(session);
        for (self.snapshots[0..self.count], 1..) |*before, slot| {
            if (playerInput(session, @intCast(slot))) |snapshot| snapshot.carryHeld(before);
        }
    }
};

// ─── The input map (docs/PROJECT_FORMAT.md -> "Input map") ──────────

/// `get_input_map`: every action, what is bound to it, and what it reads
/// right now (so an `/input` sheet can light a binding up as it is held).
pub fn opGetInputMap(ctx: *anyopaque, allocator: Allocator) api.Error![]api.InputAction {
    const self = from(ctx);
    const actions = self.input_map.slice();
    var out = try allocator.alloc(api.InputAction, actions.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |row| freeInputAction(allocator, row);
        allocator.free(out);
    }
    for (actions, 0..) |*action, index| {
        out[index] = .{
            .name = try allocator.dupe(u8, action.getName()),
            .kind = switch (action.kind) {
                .digital => .digital,
                .axis => .axis,
            },
            .keys = try bindingNames(allocator, action, .key, 1),
            .negative_keys = try bindingNames(allocator, action, .key, -1),
            .mouse = try bindingNames(allocator, action, .mouse, 1),
            .buttons = try bindingNames(allocator, action, .button, 1),
            .negative_buttons = try bindingNames(allocator, action, .button, -1),
            .axes = try axisNames(allocator, action),
            .dead_zone = action.dead_zone,
            .invert = action.invert,
            .scale = action.scale,
            .description = try allocator.dupe(u8, action.getDescription()),
            .value = if (scriptInput(self)) |snapshot| action.value(snapshot) else 0,
        };
        filled = index + 1;
    }
    return out;
}

fn bindingNames(
    allocator: Allocator,
    action: *const action_map_mod.Action,
    source: action_map_mod.Source,
    sign: i8,
) Allocator.Error![][]const u8 {
    var count: usize = 0;
    for (action.slice()) |binding| {
        if (binding.source == source and binding.sign == sign) count += 1;
    }
    var out = try allocator.alloc([]const u8, count);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |name| allocator.free(name);
        allocator.free(out);
    }
    for (action.slice()) |binding| {
        if (binding.source != source or binding.sign != sign) continue;
        out[filled] = try allocator.dupe(u8, binding.getName());
        filled += 1;
    }
    return out;
}

/// Axis bindings, with the `-` a negative one is spelled with put back.
fn axisNames(allocator: Allocator, action: *const action_map_mod.Action) Allocator.Error![][]const u8 {
    var count: usize = 0;
    for (action.slice()) |binding| {
        if (binding.source == .axis) count += 1;
    }
    var out = try allocator.alloc([]const u8, count);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |name| allocator.free(name);
        allocator.free(out);
    }
    for (action.slice()) |binding| {
        if (binding.source != .axis) continue;
        out[filled] = if (binding.sign < 0)
            try std.fmt.allocPrint(allocator, "-{s}", .{binding.getName()})
        else
            try allocator.dupe(u8, binding.getName());
        filled += 1;
    }
    return out;
}

fn freeInputAction(allocator: Allocator, row: api.InputAction) void {
    allocator.free(row.name);
    allocator.free(row.description);
    for ([_][]const []const u8{ row.keys, row.negative_keys, row.mouse, row.buttons, row.negative_buttons, row.axes }) |list| {
        for (list) |name| allocator.free(name);
        allocator.free(list);
    }
}

/// Release what `get_input_map` returned.
pub fn freeInputMap(allocator: Allocator, list: []const api.InputAction) void {
    for (list) |row| freeInputAction(allocator, row);
    if (list.len != 0) allocator.free(list);
}

/// `set_input_map`: rebind one action. The WHOLE map is written back to
/// `project.json` — a file that declares `input` replaces the defaults, so
/// half a map in the file would silently delete the other half.
pub fn opSetInputMap(ctx: *anyopaque, request: api.SetInputMapRequest) api.Error!void {
    const self = from(ctx);
    // `{haptics}`, `{local_players}` or the join screen's alone is a whole request.
    const switch_only = request.action.len == 0 and (request.haptics != null or request.local_players != null or
        request.join_screen != null or request.join_minimum != null or request.keyboard_hands != null or
        request.hand_names != null or request.join_actions != null);
    if (!switch_only and (request.action.len == 0 or request.action.len > action_map_mod.max_name_len)) {
        return fail("set_input_map: bad action name", request.action, error.InvalidField);
    }
    if (action_map_mod.isReservedKey(request.action)) {
        return fail("set_input_map: a setting in input, not an action name", request.action, error.InvalidField);
    }
    if (request.local_players) |players| {
        if (players < 1 or players > action_map_mod.max_local_players) {
            return fail("set_input_map", "local_players is how many people play at this machine: 1 to 8", error.InvalidField);
        }
    }
    if (request.join_minimum) |seats| {
        if (seats < 1 or seats > action_map_mod.max_local_players) {
            return fail("set_input_map", "join_minimum is how many seats the join screen waits for: 1 to 8", error.InvalidField);
        }
        self.input_map.join_minimum = seats;
        self.input_map.join_minimum_invalid = false;
    }
    if (request.join_screen) |on| {
        self.input_map.join_screen = on;
        self.input_map.join_screen_invalid = false;
    }
    if (request.keyboard_hands != null or request.hand_names != null) {
        // Names alone rename the hands there are (a copy: the map's own are
        // written over).
        const count = @min(self.input_map.hand_count, action_map_mod.max_hands);
        const copied = self.input_map.hands;
        var kept: [action_map_mod.max_hands][]const u8 = undefined;
        for (kept[0..count], copied[0..count]) |*prefix, *hand| prefix.* = hand.prefix.slice();
        const prefixes = request.keyboard_hands orelse kept[0..count];
        if (!action_map_mod.setHands(&self.input_map, prefixes, request.hand_names orelse &.{})) {
            return fail("set_input_map", "keyboard_hands is up to 4 prefixes of 1 to 15 letters, each once (p1_, p2_); hand_names one label of up to 31 letters for each", error.InvalidField);
        }
    }
    if (request.join_actions) |names| {
        if (!action_map_mod.setJoinActions(&self.input_map, names)) {
            return fail("set_input_map", "join_actions is up to 8 action names (empty: the defaults, ui_accept and ui_join_start)", error.InvalidField);
        }
    }
    if (request.haptics) |on| {
        self.input_map.haptics = on;
        self.input_map.haptics_invalid = false;
    }
    const players_before = self.input_map.local_players;
    if (request.local_players) |players| {
        self.input_map.local_players = players;
        self.input_map.local_players_invalid = false;
    }
    if (switch_only) {
        // Nothing to rebind: the switch alone is written below.
    } else if (request.remove) {
        if (!self.input_map.remove(request.action)) {
            return fail("set_input_map: no action called", request.action, error.NotFound);
        }
    } else {
        // As many actions as the project likes.
        const action = (self.input_map.ensure(self.host_allocator, request.action) catch return error.OutOfMemory) orelse
            return fail("set_input_map: bad action name", request.action, error.InvalidField);
        action_map_mod.applyJson(action, .{
            .kind = if (request.kind) |kind| @tagName(kind) else null,
            .keys = request.keys,
            .negative_keys = request.negative_keys,
            .mouse = request.mouse,
            .buttons = request.buttons,
            .negative_buttons = request.negative_buttons,
            .axes = request.axes,
            .dead_zone = request.dead_zone,
            .invert = request.invert,
            .scale = request.scale,
            .description = request.description,
        });
    }
    const json = inputMapJson(self, self.allocator) catch return error.OutOfMemory;
    defer self.allocator.free(json);
    self.project.setManifestKey(self.allocator, "input", json) catch |err| {
        return fail("set_input_map: project.json not written", @errorName(err), error.IoFailed);
    };
    // Read it straight back, so what the session believes is what is on
    // disk rather than what we hoped we wrote.
    reloadInputMap(self);
    controller_ops.projectPlayers(self, players_before);
    if (switch_only) {
        log.info("input: rumble {s}, {d} local player(s), join screen {s}", .{ if (self.input_map.haptics) "on" else "off", self.input_map.local_players, if (self.input_map.join_screen) "on" else "off" });
    } else {
        log.info("input: {s} {s}", .{ request.action, if (request.remove) "removed" else "rebound" });
    }
}

/// The live map as the JSON `project.json` stores under `input`.
fn inputMapJson(self: *Session, allocator: Allocator) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var jws: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    writeInputMap(&jws, &self.input_map) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeInputMap(jws: *std.json.Stringify, map: *const action_map_mod.ActionMap) !void {
    try jws.beginObject();
    // The switch is written only when it is OFF: on is the default, and a
    // file that never mentioned rumble should not start to.
    if (!map.haptics) {
        try jws.objectField(action_map_mod.haptics_key);
        try jws.write(false);
    }
    if (map.local_players != 1) {
        try jws.objectField(action_map_mod.local_players_key);
        try jws.write(map.local_players);
    }
    // The join screen's switch and minimum, likewise only when not the default.
    if (!map.join_screen) {
        try jws.objectField(action_map_mod.join_screen_key);
        try jws.write(false);
    }
    if (map.join_minimum != 1) {
        try jws.objectField(action_map_mod.join_minimum_key);
        try jws.write(map.join_minimum);
    }
    // The keyboard's hands, a prefix each, or `{prefix, name}` for one with
    // its own label; the join actions when not the defaults.
    if (map.hand_count != 0) {
        try jws.objectField(action_map_mod.keyboard_hands_key);
        try jws.beginArray();
        for (map.hands[0..@min(map.hand_count, action_map_mod.max_hands)]) |*hand| {
            if (hand.name.len == 0) {
                try jws.write(hand.prefix.slice());
                continue;
            }
            try jws.beginObject();
            try jws.objectField("prefix");
            try jws.write(hand.prefix.slice());
            try jws.objectField("name");
            try jws.write(hand.name.slice());
            try jws.endObject();
        }
        try jws.endArray();
    }
    if (map.join_action_count != 0) {
        try jws.objectField(action_map_mod.join_actions_key);
        try jws.beginArray();
        for (map.join_actions[0..@min(map.join_action_count, action_map_mod.max_join_actions)]) |*name| try jws.write(name.slice());
        try jws.endArray();
    }
    for (map.slice()) |*action| {
        try jws.objectField(action.getName());
        try jws.beginObject();
        try jws.objectField("kind");
        try jws.write(@tagName(action.kind));
        try writeBindingList(jws, action, "keys", .key, 1);
        try writeBindingList(jws, action, "negative_keys", .key, -1);
        try writeBindingList(jws, action, "mouse", .mouse, 1);
        try writeBindingList(jws, action, "buttons", .button, 1);
        try writeBindingList(jws, action, "negative_buttons", .button, -1);
        try writeAxisList(jws, action);
        try jws.objectField("dead_zone");
        try jws.write(action.dead_zone);
        if (action.invert) {
            try jws.objectField("invert");
            try jws.write(true);
        }
        if (action.scale != 1) {
            try jws.objectField("scale");
            try jws.write(action.scale);
        }
        if (action.description_len != 0) {
            try jws.objectField("description");
            try jws.write(action.getDescription());
        }
        try jws.endObject();
    }
    try jws.endObject();
}

fn writeBindingList(
    jws: *std.json.Stringify,
    action: *const action_map_mod.Action,
    field: []const u8,
    source: action_map_mod.Source,
    sign: i8,
) !void {
    var any = false;
    for (action.slice()) |binding| {
        if (binding.source == source and binding.sign == sign) any = true;
    }
    if (!any) return;
    try jws.objectField(field);
    try jws.beginArray();
    for (action.slice()) |binding| {
        if (binding.source != source or binding.sign != sign) continue;
        try jws.write(binding.getName());
    }
    try jws.endArray();
}

fn writeAxisList(jws: *std.json.Stringify, action: *const action_map_mod.Action) !void {
    var any = false;
    for (action.slice()) |binding| {
        if (binding.source == .axis) any = true;
    }
    if (!any) return;
    try jws.objectField("axes");
    try jws.beginArray();
    for (action.slice()) |binding| {
        if (binding.source != .axis) continue;
        if (binding.sign < 0) {
            var buffer: [action_map_mod.max_binding_len + 2]u8 = undefined;
            const text = std.fmt.bufPrint(&buffer, "-{s}", .{binding.getName()}) catch binding.getName();
            try jws.write(text);
        } else {
            try jws.write(binding.getName());
        }
    }
    try jws.endArray();
}

/// `rumble`: the agent's and the CLI's door. Judged by the same rule a
/// row and a script are (`haptics.Rumble.problem`); a refusal is not a row.
pub fn opRumble(ctx: *anyopaque, request: api.RumbleRequest) api.Error!api.RumbleResult {
    const self = from(ctx);
    const rumble = haptics_mod.Rumble{ .low = request.low, .high = request.high, .seconds = request.seconds, .pad = request.pad, .player = request.player };
    if (rumble.problem()) |problem| return fail("rumble", problem.describe(), error.InvalidField);
    const result = requestRumble(self, rumble, null, .op);
    log.info("rumble {d}/{d} for {d} s: {d} of {d} controller(s){s}", .{
        rumble.low,
        rumble.high,
        rumble.seconds,
        result.delivered,
        result.connected,
        if (result.muted) " (muted by input.haptics)" else "",
    });
    return result;
}

test {
    _ = @import("many_actions_tests.zig");
}
