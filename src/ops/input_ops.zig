//! **The players' input** (docs/PROJECT_FORMAT.md -> "Input map"): the
//! sixteen player slots and what feeds them (the keyboard, injected input,
//! network frames), the input map's actions and its two ops, and rumble.
//! `Session` keeps the public ones as methods and wires the ops into its
//! vtable.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const screen_ops = @import("screen_ops.zig");
const hands_ops = @import("hands_ops.zig");
const talk_ops = @import("talk_ops.zig");
const controller_ops = @import("controller_ops.zig");
const join_ops = @import("join_ops.zig");
const typing_ops = @import("typing_ops.zig");
const player_ops = @import("player_ops.zig");
const pad_ops = @import("pad_ops.zig");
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
const action_extras = @import("../runtime/action_extras.zig");
const action_context = @import("../runtime/action_context.zig");
const json_depth = @import("../util/json_depth.zig");
const manifest_mod = @import("../project/manifest.zig");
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
    if (request.kind == .text) return typing_ops.submit(self, request);
    const injector = playerInjector(self, request.player) orelse return error.NoSuchPlayer;
    return injector.submit(request);
}

/// **What one slot is pressing right now, as a frame** (docs/NETWORKING.md
/// → "Input frames"): the slot's raw keys as the host fed them plus its
/// queued injections, through the project's map, read out as actions, less what
/// a window over the game took. The snapshot is copied and the injector only
/// read; a map whose actions remember (a hold, a combo) goes on from the last
/// frame captured, so take one a tick.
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
    const injector = playerInjector(self, slot);
    if (injector) |found| found.apply(&scratch);
    // In a match this is where this machine's keys are read: what a window over
    // the game takes is no part of the frame that is sent.
    if (slot == 1 and (self.net_live != null or self.input_source == .network)) hands_ops.take(self, &scratch, live);
    // The contexts are the ones of the player this machine is in the match.
    applyMap(self, slot, controller_ops.matchPlayer(self) orelse slot, &scratch);
    if (injector) |found| found.applyActions(&scratch);
    holdBack(self, &scratch);
    // A frame carries no mouse: over the answers of a conversation it goes as
    // the presses that lead there.
    talk_ops.addPointer(self, slot, &scratch);
    if (self.input_source == .network) noteActions(self, slot, &scratch);
    input_frame_mod.capturePages(&self.input_map, &scratch, out);
}

/// **What a person presses in a menu of their own is not sent to the match**:
/// `latchGameActions` for the frame that goes out, where the snapshot is new
/// every time and who is still held down is kept here. The key that chose
/// *Resume* is no jump until it is let go.
fn holdBack(self: *Session, snapshot: *scripting.InputSnapshot) void {
    const menu = screen_ops.ownMenu(self);
    if (!menu and std.mem.allEqual(u64, &self.held_back, 0)) return;
    var place: usize = 0;
    for (self.input_map.slice()) |*action| {
        const name = action.getName();
        if (name.len == 0) continue;
        const taken = menu and !reachesMenus(self, action);
        if (action.kind == .axis) {
            if (taken) snapshot.setAxis(name, 0) catch {};
            continue;
        }
        defer place += 1;
        if (place / 64 >= self.held_back.len) continue;
        const held = &self.held_back[place / 64];
        const bit = @as(u64, 1) << @intCast(place % 64);
        if (!snapshot.actionDown(name)) held.* &= ~bit else if (taken) held.* |= bit;
        if (held.* & bit != 0) snapshot.setAction(name, false) catch {};
    }
}

/// **What this machine's keys, buttons and sticks say right now**, kept while
/// a rollback plays old ticks again (`net/driver.zig`): a save has what they
/// said then, and the tick after it is this moment's. The menus read them, the
/// match's players their frames.
pub const Devices = struct {
    snapshot: scripting.InputSnapshot,
    more_keys: []snapshot_input.KeyState,
    more_axes: []snapshot_input.AxisState,
};

/// Take them down; `putDevicesBack` frees them.
pub fn keepDevices(self: *Session) ?Devices {
    const live = playerInput(self, 1) orelse return null;
    return .{
        .snapshot = live.*,
        .more_keys = self.allocator.dupe(snapshot_input.KeyState, live.more.keys[0..live.more_keys]) catch &.{},
        .more_axes = self.allocator.dupe(snapshot_input.AxisState, live.more.axes[0..live.more_axes]) catch &.{},
    };
}

/// The devices as `keepDevices` found them; the actions are left alone.
pub fn putDevicesBack(self: *Session, kept: *const Devices) void {
    defer self.allocator.free(kept.more_keys);
    defer self.allocator.free(kept.more_axes);
    const live = playerInput(self, 1) orelse return;
    live.keys = kept.snapshot.keys;
    live.key_count = kept.snapshot.key_count;
    live.axes = kept.snapshot.axes;
    live.axis_count = kept.snapshot.axis_count;
    live.more_keys = @min(kept.more_keys.len, live.more.keys.len);
    live.more_axes = @min(kept.more_axes.len, live.more.axes.len);
    @memcpy(live.more.keys[0..live.more_keys], kept.more_keys[0..live.more_keys]);
    @memcpy(live.more.axes[0..live.more_axes], kept.more_axes[0..live.more_axes]);
}

/// **The buttons become the game's actions**: the map over the snapshot of
/// player slot `slot`, once a stepped frame. A map with a hold, a combo, a
/// chord or a context goes through that slot's memory, with the contexts
/// player `player` is in, and so does one a player just changed, until they
/// let go of what they held; every other is `ActionMap.apply`.
pub fn applyMap(self: *Session, slot: u8, player: u8, snapshot: *scripting.InputSnapshot) void {
    const before = player_ops.turnHand(self, slot, snapshot);
    // The one who plays here: in a network match, this machine's first.
    const map = player_ops.mapOf(self, slot);
    if (slot == 0 or slot > self.action_memory.len) return map.apply(snapshot);
    const memory = &self.action_memory[slot - 1];
    if (before) |had| memory.turn(self.allocator, had, map, snapshot, self.input_rows.remembers or memory.holds);
    if (!self.input_rows.remembers and !memory.holds) return map.apply(snapshot);
    const contexts = &self.input_map.contexts;
    const asked = if (contexts.count == 0) 0 else components.input_context_mod.asked(&self.world, contexts, player);
    memory.apply(self.allocator, map, snapshot, asked, self.screens.capturesInput());
}

/// The contexts that are on for player `player` right now, a menu's among
/// them while a screen has the input.
pub fn contextsOn(self: *const Session, player: u8) action_context.Set {
    return contextsBehind(self, player, self.screens.capturesInput());
}

fn contextsBehind(self: *const Session, player: u8, menu: bool) action_context.Set {
    const contexts = &self.input_map.contexts;
    if (contexts.count == 0) return 0;
    return contexts.settle(components.input_context_mod.asked(&self.world, contexts, player), menu);
}

/// `zigame.input.contexts` and `in_context`: the `index`th context. In a
/// network match a person's own menu is nothing a script hears of here: it
/// would do one thing on this machine and another on theirs.
pub fn scriptContext(ctx: *anyopaque, player: u8, index: usize) ?scripting.ScriptRuntime.ContextState {
    const self = from(ctx);
    const rows = self.input_map.contexts.slice();
    if (index >= rows.len) return null;
    return .{ .name = rows[index].name.slice(), .on = contextsBehind(self, player, screen_ops.hasActions(self)) & action_context.bit(index) != 0 };
}

/// `zigame.input.enter_context` and `leave_context`.
pub fn scriptSetContext(ctx: *anyopaque, entity: ?Entity, player: u8, name: []const u8, on: bool) bool {
    const self = from(ctx);
    return components.input_context_mod.set(&self.world, player, name, on, entity) catch false;
}

/// **One player slot's input for the frame about to be stepped**: what was
/// injected into it, then its keys, buttons and sticks as the game's own
/// actions, under their own names, in the SAME snapshot. A host, a test and a
/// replay all take this one path (docs/PROJECT_FORMAT.md -> "Input map").
pub fn applyLocalInput(self: *Session, slot: u8) void {
    const snapshot = playerInput(self, slot) orelse return;
    const injector = playerInjector(self, slot) orelse return;
    injector.apply(snapshot);
    // A window over the running game takes what is its (a click on a bag, the
    // d-pad while the focus is in it) before it is an action.
    if (slot == 1) hands_ops.take(self, snapshot, null) else hands_ops.takeOther(self, slot, snapshot);
    const captures = self.screens.capturesInput();
    // A recording of a person's play has the actions themselves: what is
    // bound to what today has no say in it. What lay over an axis then lies
    // over it now.
    if (self.replayed_actions) {
        injector.applyRecorded(snapshot);
        self.input_map.applyHandAxes(snapshot, self.controllers.handAt(slot), captures);
        if (captures) coverGameAxes(self, snapshot);
        return;
    }
    applyMap(self, slot, slot, snapshot);
    injector.applyActions(snapshot);
    // A hand of a split keyboard in this seat lends its actions their
    // plain names (`p2_light` is `light` too; runtime/join.zig).
    self.input_map.applyHand(snapshot, self.controllers.handAt(slot), captures);
    // …and a screen with the input takes the game's own actions away,
    // so a script reading `zigame.input.action_down("fire")` sees what
    // a `Shooter` sees: nothing (docs/UI.md -> "Screens"). The raw keys
    // are left alone; it is the game's VOCABULARY that is muted.
    //   A digital action the menu took is LATCHED, not just muted for
    //   the frame: it reads as up until it is let go, so the A that
    //   pressed Resume is not a jump the frame the menu goes away
    //   (docs/UI.md -> "Pausing and capturing").
    if (captures) latchGameActions(self, snapshot);
    noteActions(self, slot, snapshot);
}

/// Into the recording of a person's play: every action of the slot that is
/// not what it was (docs/TESTING.md -> "Replays").
fn noteActions(self: *Session, slot: u8, snapshot: *const scripting.InputSnapshot) void {
    const recording = self.recorder orelse return;
    if (!recording.header.actions) return;
    if (!recording.settings_noted) player_ops.noteSettings(self, recording);
    for (self.input_map.slice()) |*action| {
        noteAction(self, recording, slot, action.getName(), action.kind, snapshot);
        // A hand of a split keyboard lends its plain names, which may be
        // nobody's own.
        const hand = self.input_map.handOf(action.getName()) orelse continue;
        const plain = action.getName()[self.input_map.handPrefix(hand).len..];
        if (self.input_map.find(plain) == null) noteAction(self, recording, slot, plain, action.kind, snapshot);
    }
}

fn noteAction(self: *Session, recording: *harness.Replay, slot: u8, name: []const u8, kind: action_map_mod.Kind, snapshot: *const scripting.InputSnapshot) void {
    if (name.len == 0) return;
    const value: f32 = switch (kind) {
        .digital => if (snapshot.actionDown(name)) 1 else 0,
        .axis => snapshot.ownAxis(name),
    };
    recording.recordAction(self.frame, slot, name, kind == .axis, value) catch {
        log.warn("the recording ran out of memory; it is incomplete from frame {d}", .{self.frame});
        self.recorder = null;
    };
}

/// What every player's actions remember, gone: the next frame begins again
/// (Play, Stop, a scene load, another map).
pub fn forgetActions(self: *Session) void {
    for (&self.action_memory) |*memory| memory.forget();
    self.held_back = @splat(0);
    player_ops.forgetHands(self);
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
    self.screen_state.is_shared = false;
    self.input_source = .local;
    self.net_frame_count = 0;
    self.net_present = 0;
}

/// The network frames into every slot's snapshot — the same call on every
/// machine — then the menu's latch, as for local input.
pub fn applyNetworkInputs(self: *Session) void {
    var slot: u8 = 1;
    while (slot <= self.net_frame_count) : (slot += 1) {
        const snapshot = playerInput(self, slot) orelse continue;
        const room = netPages(self);
        input_frame_mod.applyPages(netStore(self)[(slot - 1) * room ..][0..room], &self.input_map, snapshot);
        if (screen_ops.hasActions(self)) latchGameActions(self, snapshot);
    }
}

/// Whether an action is still the game's to read while a screen has the
/// input: a menu's own six and `pause`, and those of a `menus` context.
fn reachesMenus(self: *const Session, action: *const action_map_mod.Action) bool {
    return screen_ops.isUiAction(action.getName()) or self.input_map.contexts.isForMenus(action.contexts);
}

/// Whether the game's own actions read up now: a screen has the input, or a
/// time line that films (docs/STORY.md).
fn gameIsDeaf(self: *const Session) bool {
    return screen_ops.hasActions(self) or self.stories.takes_input;
}

/// A screen with the input takes the game's own actions away from one
/// slot's snapshot (docs/UI.md -> "Pausing and capturing"): a digital
/// action is latched until it is let go, an axis reads 0.
pub fn latchGameActions(self: *Session, snapshot: *scripting.InputSnapshot) void {
    for (self.input_map.slice()) |*action| {
        const name = action.getName();
        if (action.kind != .digital or name.len == 0 or reachesMenus(self, action)) continue;
        snapshot.latchAction(name);
    }
    coverGameAxes(self, snapshot);
}

/// The axes of `latchGameActions`: a script reads 0, and what a component asks
/// for once the menu is gone is still there (`actionValueSlot`).
fn coverGameAxes(self: *Session, snapshot: *scripting.InputSnapshot) void {
    for (self.input_map.slice()) |*action| {
        if (action.kind != .axis or reachesMenus(self, action)) continue;
        snapshot.coverAxis(action.getName(), 0);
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
    const found = self.input_map.find(action) orelse return false;
    // A menu with the input has it: the same `fire` that shoots does
    // nothing while the pause screen is up (docs/UI.md), nor under a film.
    if (gameIsDeaf(self) and !reachesMenus(self, found)) return false;
    // What the map wrote this frame, never the buttons behind it: a press a
    // menu took stays latched until it is let go, a hold is not down before
    // its time, and a player on another machine has no buttons here at all.
    return switch (found.kind) {
        .digital => snapshot.actionDown(found.getName()),
        .axis => snapshot.ownAxis(found.getName()) != 0,
    };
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

/// How far `action` is pushed for player slot `slot` (1-based). **An axis is
/// its own buttons'**, as 1.0.0 read it and old recordings have it: in the tick
/// a menu goes, a direction still held already moves the player (a script
/// reads 0 once more), and what a keyboard's hand lends is the scripts'.
pub fn actionValueSlot(ctx: *anyopaque, slot: u8, action: []const u8) f32 {
    const self = from(ctx);
    const snapshot = playerInput(self, slot) orelse return 0;
    const found = self.input_map.find(action) orelse return 0;
    if (gameIsDeaf(self) and !reachesMenus(self, found)) return 0;
    return switch (found.kind) {
        .digital => if (snapshot.actionDown(found.getName())) 1 else 0,
        .axis => snapshot.ownAxis(found.getName()),
    };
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
        log.warn("reaction: rumble \"{s}\": {s}", .{ value, haptics_mod.not_a_value });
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
pub fn playerOf(self: *Session, entity: Entity) ?u8 {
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
    var result = api.RumbleResult{ .connected = 0, .delivered = 0, .muted = muted, .frame = self.event_log.frame };
    var request = rumble;
    const beats = pad_ops.beatsOf(self, &request) orelse {
        // No such pattern: not a request, and not a row.
        var said: [pad_ops.max_said]u8 = undefined;
        log.warn("{s}: {s}", .{ if (name.len == 0) "rumble" else name, pad_ops.unknownPattern(self, rumble.pattern.slice(), &said) orelse "" });
        return result;
    };
    var detail: [haptics_mod.max_detail_len]u8 = undefined;
    self.event_log.record(.rumble, entity, name, haptics_mod.writeDetail(&detail, request, source, muted));
    const device = self.haptics orelse return result;
    if (muted or self.stories.hurrying) {
        result.connected = @intCast(@min(device.count(), std.math.maxInt(u8)));
        return result;
    }
    if (pad_ops.askedBefore(self, &request)) return result;
    const delivery = pad_ops.send(self, device, request, beats);
    result.connected = delivery.connected;
    result.delivered = delivery.delivered;
    if (delivery.delivered > 0 and !request.isStop()) self.rumble_active = true;
    return result;
}

/// Stop a controller that may still be shaking. Every Stop and scene load
/// come through here (`resetHarness`), so a long rumble cannot outlive the
/// game that asked for it.
pub fn silenceRumble(self: *Session) void {
    pad_ops.letGo(self);
    if (!self.rumble_active) return;
    self.rumble_active = false;
    const device = self.haptics orelse return;
    haptics_mod.silence(device);
}

/// Install (or remove) the host's controllers for rumble. The caller owns
/// the device and must clear this (`setHaptics(null)`) before freeing it.
pub fn setHaptics(self: *Session, device: ?haptics_mod.Device) void {
    if (device == null) pad_ops.letGo(self);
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

/// What the maps of the people here want of their controllers, read with the
/// maps.
pub const PadNeeds = struct {
    /// An action says how its trigger feels.
    feels: bool = false,
    /// Somebody's actions follow how the controller turns, and whose.
    moves: bool = false,
    moving: [local_players.max_players]bool = @splat(false),
};

/// **What each player's snapshot borrows past its own tables**, for a map of
/// more than an ordinary game's actions (`ActionMap.snapshotRows`). Sized when
/// the map changes, at the next `lendRows`, never per frame; empty, and
/// costing nothing, for an ordinary game.
pub const InputRows = struct {
    /// What the map asks for, read again (`known = false`) when it changes.
    wanted: action_map_mod.SnapshotRows = .{},
    known: bool = false,
    /// Whether its actions depend on more than what is held now
    /// (`ActionMap.remembers`), read with `wanted`.
    remembers: bool = false,
    /// What the maps here want of the controllers (`pad_ops.settle`).
    pads: PadNeeds = .{},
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
        var copy: InputRows = .{ .wanted = self.wanted, .known = self.known, .remembers = self.remembers, .pads = self.pads, .shape = self.shape };
        errdefer copy.deinit(allocator);
        copy.keys = try allocator.dupe(snapshot_input.KeyState, self.keys);
        copy.axes = try allocator.dupe(snapshot_input.AxisState, self.axes);
        copy.actions = try allocator.dupe(snapshot_input.KeyState, self.actions);
        return copy;
    }

    /// Size the sets to `wanted`, keeping what each set's first rows hold.
    fn resize(self: *InputRows, allocator: Allocator) error{OutOfMemory}!void {
        var next: InputRows = .{ .wanted = self.wanted, .known = self.known, .remembers = self.remembers, .pads = self.pads, .shape = self.wanted };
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
        player_ops.refreshMaps(self);
        rows.wanted = self.input_map.snapshotRows(self.allocator) catch rows.shape;
        rows.remembers = self.input_map.remembers();
        rows.pads = .{ .feels = self.input_map.hasFeels() };
        for (&rows.pads.moving, 1..) |*moving, player| {
            moving.* = player_ops.mapOf(self, @intCast(player)).hasMotion();
            rows.pads.moves = rows.pads.moves or moving.*;
        }
        // A player's own keys are the same actions with other names behind
        // them: room for whoever names the most.
        for (1..local_players.max_players + 1) |player| {
            const map = player_ops.mapOf(self, @intCast(player));
            if (map == &self.input_map) continue;
            rows.wanted.keys = @max(rows.wanted.keys, (map.snapshotRows(self.allocator) catch continue).keys);
            rows.remembers = rows.remembers or map.remembers();
        }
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
    forgetActions(self);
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
            .value = if (scriptInput(self)) |snapshot| valueNow(self, action, snapshot) else 0,
            .extras = try action_extras.taken(allocator, &self.input_map, action),
        };
        filled = index + 1;
    }
    return out;
}

/// What an action reads for the `/input` sheet: its buttons as they are held,
/// stepped or not, and for one that remembers what the last step made of them.
fn valueNow(self: *const Session, action: *const action_map_mod.Action, snapshot: *const scripting.InputSnapshot) f32 {
    if (!self.input_rows.remembers) return action.value(snapshot);
    return switch (action.kind) {
        .digital => if (snapshot.actionDown(action.getName())) 1 else 0,
        .axis => snapshot.axis(action.getName()),
    };
}

/// `get_input_map`'s contexts: every one the project names, and which are on.
pub fn opGetInputContexts(ctx: *anyopaque, allocator: Allocator) api.Error![]api.InputContextInfo {
    const self = from(ctx);
    const rows = self.input_map.contexts.slice();
    const now = contextsOn(self, controller_ops.matchPlayer(self) orelse 1);
    var out = try allocator.alloc(api.InputContextInfo, rows.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |row| allocator.free(row.name);
        allocator.free(out);
    }
    for (rows, 0..) |*row, index| {
        out[index] = .{
            .name = try allocator.dupe(u8, row.name.slice()),
            .priority = row.priority,
            .on = row.on,
            .alone = row.alone,
            .menus = row.menus,
            .now = now & action_context.bit(index) != 0,
        };
        filled = index + 1;
    }
    return out;
}

/// Release what `get_input_map` returned of the contexts.
pub fn freeInputContexts(allocator: Allocator, list: []const api.InputContextInfo) void {
    for (list) |row| allocator.free(row.name);
    if (list.len != 0) allocator.free(list);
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
    action_extras.free(allocator, row.extras);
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
        request.hand_names != null or request.join_actions != null or request.controls != null or request.context != null or request.pads.any());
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
    // First of all: the action below may belong to it.
    if (request.context) |change| {
        const refused = if (switch_only and request.remove) removeContext(&self.input_map, change.name) else changeContext(&self.input_map, change);
        if (refused) |why| {
            // Nothing of a refused request stays in the live map.
            reloadInputMap(self);
            return fail("set_input_map", why, error.InvalidField);
        }
    }
    if (request.pads.any()) if (self.input_map.pads.change(&request.pads)) |why| {
        reloadInputMap(self);
        return fail("set_input_map", why, error.InvalidField);
    };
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
        const trouble = action_extras.apply(&self.input_map, action, request.extras);
        if (trouble.any()) {
            reloadInputMap(self);
            return fail("set_input_map", action_extras.describe(trouble), error.InvalidField);
        }
        action.trouble = .{};
    }
    // After the action above, which may be one of them.
    if (request.controls) |names| if (action_map_mod.setControls(&self.input_map, names)) |unknown| {
        reloadInputMap(self);
        return fail("set_input_map: controls names what is no action (add it first)", unknown, error.NotFound);
    };
    if (action_map_mod.sharedName(&self.input_map)) |name| {
        reloadInputMap(self);
        return fail("set_input_map: an action and a setting of input in use are both called that, and project.json holds one of them; rename the action", name, error.InvalidField);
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
    if (switch_only and request.context != null) {
        log.info("input: context {s} {s}", .{ request.context.?.name, if (request.remove) "removed" else "set" });
    } else if (switch_only and request.controls != null) {
        log.info("input: {d} action(s) are the player's controls", .{if (self.input_map.controls.given) request.controls.?.len else self.input_map.count});
    } else if (switch_only) {
        log.info("input: rumble {s}, {d} local player(s), join screen {s}", .{ if (self.input_map.haptics) "on" else "off", self.input_map.local_players, if (self.input_map.join_screen) "on" else "off" });
    } else {
        log.info("input: {s} {s}", .{ request.action, if (request.remove) "removed" else "rebound" });
    }
}

/// Declare a context or change what the request names of it; the reason when
/// it cannot be.
fn changeContext(map: *action_map_mod.ActionMap, change: api.InputContextChange) ?[]const u8 {
    if (change.priority) |priority| {
        if (@abs(priority) > action_context.max_priority) return std.fmt.comptimePrint("a context's priority is -{d} to {d}", .{ action_context.max_priority, action_context.max_priority });
    }
    const row = map.contexts.ensure(change.name) orelse
        return std.fmt.comptimePrint("a context is a name of one word (driving, on_foot), and a project has up to {d}", .{action_context.max_contexts});
    if (change.priority) |priority| row.priority = priority;
    inline for (.{ "on", "alone", "menus" }) |field| {
        if (@field(change, field)) |flag| @field(row, field) = flag;
    }
    return null;
}

/// Delete a context no action belongs to any more; the reason when it stays.
fn removeContext(map: *action_map_mod.ActionMap, name: []const u8) ?[]const u8 {
    const index = map.contexts.find(name) orelse return "input.contexts has none called that";
    for (map.slice()) |*action| {
        // An action of no context is always on, which is not what the ones
        // of a deleted context were.
        if (action.contexts & action_context.bit(index) != 0) return "actions still belong to it: give them other contexts, or remove them, first";
    }
    for (0..map.count) |place| {
        const action = map.at(place);
        action.contexts = action_context.without(action.contexts, index);
    }
    map.contexts.remove(index);
    return null;
}

/// The live map as the JSON `project.json` stores under `input`.
fn inputMapJson(self: *Session, allocator: Allocator) Allocator.Error![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var jws: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    writeInputMap(&jws, &self.input_map, storedActions(self, arena_state.allocator())) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// The actions as the file on disk has them; null when it has none to be read.
fn storedActions(self: *Session, arena: Allocator) ?std.json.ObjectMap {
    const bytes = self.project.readFile(arena, manifest_mod.file_name, manifest_mod.max_bytes) catch return null;
    const document = json_depth.parseLeaky(arena, bytes, .{}) catch return null;
    if (document != .object) return null;
    const actions = document.object.get("input") orelse return null;
    return if (actions == .object) actions.object else null;
}

/// **What the file says of an action that this zigame does not know stays**: a
/// field of a later one, or somebody's own note.
fn writeUnknown(jws: *std.json.Stringify, action: std.json.Value) !void {
    if (action != .object) return;
    var fields = action.object.iterator();
    while (fields.next()) |field| {
        if (isKnownField(field.key_ptr.*)) continue;
        try jws.objectField(field.key_ptr.*);
        try jws.write(field.value_ptr.*);
    }
}

fn isKnownField(name: []const u8) bool {
    inline for (.{ action_map_mod.ActionJson, action_extras.Extras }) |Known| {
        inline for (comptime std.meta.fieldNames(Known)) |known| {
            if (std.mem.eql(u8, name, known)) return true;
        }
    }
    return false;
}

fn writeInputMap(jws: *std.json.Stringify, map: *const action_map_mod.ActionMap, stored: ?std.json.ObjectMap) !void {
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
    try map.pads.write(jws);
    try action_extras.writeContexts(jws, &map.contexts);
    try action_extras.writeControls(jws, map);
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
        // These two as they always were, all their digits: a file from before
        // changes no byte it did not mean to.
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
        try action_extras.write(jws, map, action);
        if (action.description_len != 0) {
            try jws.objectField("description");
            try jws.write(action.getDescription());
        }
        if (stored) |actions| if (actions.get(action.getName())) |own| try writeUnknown(jws, own);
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
    var said: [pad_ops.max_said]u8 = undefined;
    var rumble = haptics_mod.Rumble{
        .low = request.low,
        .high = request.high,
        .seconds = request.seconds,
        .pad = request.pad,
        .player = request.player,
        .left = request.left,
        .right = request.right,
        .strength = request.strength,
        .pattern = switch (pad_ops.patternOf(self, request.pattern, &said)) {
            .name => |name| name,
            .wrong => |wrong| return fail("rumble", wrong, error.InvalidField),
        },
    };
    if (rumble.problem()) |problem| return fail("rumble", problem.describe(), error.InvalidField);
    const result = requestRumble(self, rumble, null, .op);
    _ = pad_ops.beatsOf(self, &rumble);
    log.info("rumble {s}{s}{d}/{d} for {d} s: {d} of {d} controller(s){s}", .{
        rumble.pattern.slice(),
        if (rumble.pattern.len == 0) "" else " ",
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
    _ = @import("action_play_tests.zig");
}
