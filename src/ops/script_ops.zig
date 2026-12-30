//! **What the scripts and the behaviours call back into the Session for**
//! (docs/SCRIPTING.md): their errors, the behaviour context, the character,
//! ray, string and scene hooks, and the game events they raise.
//! `Session` keeps `scriptErrors` as a method.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const action_ops = @import("action_ops.zig");
const fair_hits = @import("fair_hits.zig");
const scene_ops = @import("scene_ops.zig");
const pad_ops = @import("pad_ops.zig");
const prefab_ops = @import("prefab_ops.zig");
const audio_ops = @import("audio_ops.zig");
const effect_ops = @import("effect_ops.zig");
const input_ops = @import("input_ops.zig");
const cue_ops = @import("cue_ops.zig");
const question_ops = @import("question_ops.zig");
const quest_ops = @import("quest_ops.zig");
const tick_ops = @import("tick_ops.zig");
const prompt_ops = @import("prompt_ops.zig");
const scripting = @import("../scripting/scripting.zig");
const physics = @import("../physics/physics.zig");
const animation = @import("../animation/animation.zig");
const reactions_mod = @import("../components/reactions.zig");
const particles = @import("../particles/particles.zig");
const Entity = api.Entity;
const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

// ─── Scripts ────────────────────────────────────────────────────────

/// Script failures since the last Stop or scene load, oldest first.
pub fn scriptErrors(self: *const Session) []const scripting.ScriptError {
    return self.script_errors.items;
}

/// The event trace's record of one `zigame.emit` (the hook on the runtime).
pub fn noteScriptEvent(ctx: *anyopaque, name: []const u8) void {
    const self: *Session = @ptrCast(@alignCast(ctx));
    self.event_log.recordFmt(.script_event, null, "", "{{\"event\":{f}}}", .{std.json.fmt(name, .{})});
}

/// Move the runtime's recorded failures into `script_errors`, dropping the
/// oldest beyond `max_script_errors`.
pub fn collectScriptErrors(self: *Session) void {
    const scripts = self.scripts orelse return;
    const taken = scripts.takeErrors();
    if (taken.len == 0) return;
    // The strings were allocated with the session allocator (the runtime's);
    // only the slice goes back.
    defer if (taken.len != 0) self.allocator.free(taken);
    for (taken) |item| {
        if (self.script_errors.items.len >= Session.max_script_errors) {
            freeScriptError(self.allocator, self.script_errors.orderedRemove(0));
        }
        self.event_log.recordFmt(.script_error, item.entity, self.world.getName(item.entity) orelse "", "{{\"script\":{f},\"line\":{?d},\"phase\":\"{s}\"}}", .{
            std.json.fmt(item.path, .{}),
            item.line,
            @tagName(item.phase),
        });
        // The frame's FIRST failure is the one pause-on-error stops for.
        if (self.frame_error == null) self.frame_error = .{
            .kind = .script_error,
            .frame = self.frame,
            .entity = if (self.world.isAlive(item.entity)) item.entity else null,
        };
        self.script_errors.append(self.allocator, item) catch {
            freeScriptError(self.allocator, item);
            log.err("out of memory recording a script error", .{});
        };
    }
}

/// Forget the script failures collected since the last Stop or scene load.
pub fn clearScriptErrors(self: *Session) void {
    for (self.script_errors.items) |item| freeScriptError(self.allocator, item);
    self.script_errors.clearRetainingCapacity();
}

fn freeScriptError(allocator: Allocator, item: scripting.ScriptError) void {
    allocator.free(item.path);
    allocator.free(item.message);
    allocator.free(item.traceback);
}

/// `on_destroy` every live script instance against the still-live world and
/// forget the failures; the next Play starts from the scene again.
pub fn stopScripts(self: *Session) void {
    if (self.scripts) |scripts| scripts.stopAll();
    self.photos.reset();
    clearScriptErrors(self);
    // The behaviour bus goes with them: an event emitted by the world that
    // is being replaced must never be delivered into the next one.
    self.bus.clear();
    self.pending_scene_count = 0;
    self.pending_save_load_len = 0;
}

/// What a behaviour tick and a reaction row may reach: the world, the
/// registry, the bus, the mixer and the event trace. Rebuilt each frame
/// because it holds pointers into the session (docs/ARCHITECTURE.md).
pub fn behaviourContext(self: *Session) reactions_mod.Context {
    return .{
        .world = &self.world,
        .registry = &self.registry,
        .bus = &self.bus,
        .sound = .{ .ctx = self, .call = audio_ops.playReactionSound },
        .rumble = .{ .ctx = self, .call = input_ops.reactionRumble },
        .pad_light = .{ .ctx = self, .call = pad_ops.reactionLight },
        .effect = .{ .ctx = self, .call = effect_ops.playReaction },
        .cue = .{ .ctx = self, .call = cue_ops.playRow },
        .music_started = .{ .ctx = self, .call = audio_ops.noteMusicStarted },
        .input = .{
            .ctx = self,
            .down = input_ops.actionIsDown,
            .value = input_ops.actionValue,
            .down_slot = input_ops.actionIsDownSlot,
            .value_slot = input_ops.actionValueSlot,
            .bound = input_ops.actionIsBound,
        },
        .physics = .{
            .ctx = self,
            .move = moveCharacter,
            .jump = jumpCharacter,
            .cast_static = castStaticLine,
            .gravity = if (self.physics) |sim| @max(@abs(sim.getGravity()[1]), 0.01) else 9.81,
        },
        .watch = .{ .ctx = self, .call = noteGameEvent },
        .strings = .{ .ctx = self, .lookup = lookupString },
        .prompts = prompt_ops.labelHook(self),
        .spawn_prefab = .{ .ctx = self, .call = behaviourSpawnPrefab },
        .actions = action_ops.behaviourHook(self),
        .judges = fair_hits.behaviourHook(self),
        // A rollback's rerun asks nobody a second time.
        .asker = if (self.resimulating) null else .{ .ctx = self, .call = question_ops.askRow },
    };
}

fn behaviourSpawnPrefab(ctx: *anyopaque, path: []const u8) ?Entity {
    const self = from(ctx);
    return prefab_ops.opInstantiate(self, .{ .path = path, .checkpoint = false }) catch null;
}

/// The project's strings table, for a `Label` whose line is `@key`
/// (docs/UI.md -> "The strings table").
fn lookupString(ctx: *anyopaque, key: []const u8) ?[]const u8 {
    const self = from(ctx);
    return self.strings.lookup(key);
}

/// Walk a `CharacterBody` (the `PlayerController`'s half of the physics
/// hook). False in a session with no simulation, which is what makes a
/// controller inert rather than broken there.
fn moveCharacter(ctx: *anyopaque, entity: Entity, velocity: [4]f32) bool {
    const self = from(ctx);
    const simulation = self.physics orelse return false;
    return simulation.move(entity, velocity);
}

/// The animation system's hooks: the session's model library (a blend
/// tree's cycle, root motion, foot IK), the character controller root
/// motion walks a `CharacterBody` through, and foot IK's ground ray.
pub fn animationHooks(self: *Session) animation.Hooks {
    return .{
        .library = &self.animation_library,
        // Root motion walks a `CharacterBody` through the controller.
        .move_character = if (self.physics != null) .{ .ctx = self, .move = moveCharacter } else null,
        // Foot IK casts at the ground, never at a character.
        .raycast = if (self.physics != null) .{ .ctx = self, .cast = animationRaycast } else null,
        .on_finished = .{ .ctx = self, .call = noteAnimationFinished },
        .on_event = .{ .ctx = self, .call = noteAnimationEvent },
        .placed_elsewhere = self.placed_elsewhere,
    };
}

/// An animation state machine's event (docs/RENDERING.md → "Animation" →
/// "State machines"): a reaction row hears it by its own name, a script's
/// `animation_event` listener with the state and the layer.
fn noteAnimationEvent(ctx: *anyopaque, entity: Entity, name: []const u8, state: []const u8, layer: ?[]const u8) void {
    const self = from(ctx);
    var ev = components.event_bus.Event{
        .kind = .custom,
        .source = entity,
        .from_script = true, // Rich `{ entity, name, state, layer }` payload goes directly to Lua below.
    };
    ev.setName(name);
    // The animation tick runs after this frame's behaviour drain: an event
    // queued for THIS frame would be swept by the next `beginFrame` unheard.
    self.bus.emitNextFrame(ev);
    if (self.scripts) |scripts| scripts.queueAnimationEvent(entity, name, state, layer);
    effect_ops.playEvent(&self.world, entity, name);
    // The state graph lists the last few (docs/EDITOR.md → "The state graph").
    const steps = if (self.world.getComponent(entity, components.AnimationStates)) |states| states.steps else 0;
    self.animation_events.note(entity, self.runs, steps, name, state, layer orelse "");
}

fn noteAnimationFinished(ctx: *anyopaque, entity: Entity, clip: []const u8, layer: ?[]const u8) void {
    const self = from(ctx);
    var ev = components.event_bus.Event{
        .kind = .custom,
        .source = entity,
        .from_script = true, // Rich `{ entity, clip, layer }` payload goes directly to Lua below.
    };
    ev.setName("animation_finished");
    self.bus.emit(ev);
    if (self.scripts) |scripts| scripts.queueAnimationFinished(entity, clip, layer);
}

fn animationRaycast(ctx: *anyopaque, origin: math.Vec, direction: math.Vec, max_distance: f32) ?animation.RayHit {
    const self = from(ctx);
    const simulation = self.physics orelse return null;
    const hit = simulation.raycastWorld(origin, direction, max_distance) orelse return null;
    return .{ .point = hit.point, .normal = hit.normal };
}

/// The particle system's hooks: a raycast when this session simulates
/// physics (`ParticleEmitter.collision = physics`), nothing otherwise —
/// that collision is then inert, never an error.
pub fn particleHooks(self: *Session) particles.Hooks {
    if (self.physics == null) return .{};
    return .{ .raycast = .{ .ctx = self, .cast = particleRaycast } };
}

fn particleRaycast(ctx: *anyopaque, origin: math.Vec, direction: math.Vec, max_distance: f32) ?particles.Hit {
    const self = from(ctx);
    const simulation = self.physics orelse return null;
    const hit = simulation.raycast(origin, direction, max_distance) orelse return null;
    return .{ .point = hit.point, .normal = hit.normal };
}

fn jumpCharacter(ctx: *anyopaque, entity: Entity, speed: f32) bool {
    const self = from(ctx);
    const simulation = self.physics orelse return false;
    return simulation.jump(entity, speed);
}

/// A `FollowCamera`'s pull-in, answered by physics
/// (`PhysicsWorld.castStatic`, docs/PHYSICS.md -> "Queries"); with no
/// simulation nothing ever stands in the way.
fn castStaticLine(ctx: *anyopaque, start: [4]f32, finish: [4]f32, ignore: []const Entity, min_width: f32) ?f32 {
    const self = from(ctx);
    const simulation = self.physics orelse return null;
    return simulation.castStatic(start, finish, .{ .ignore = ignore, .min_width = min_width });
}

// ─── `zigame.scene.*` ─────────────────────────────────────────

/// `zigame.physics.break_now(entity)`: shatter a `Breakable` from Lua, returning
/// the piece count or null if the entity cannot break.
pub fn scriptBreakNow(ctx: *anyopaque, entity: Entity) ?u32 {
    const self = from(ctx);
    const kit = if (self.kit) |*kit| kit else return null;
    const live = if (self.play_state != .stopped) self.physics else null;
    return kit.breakNow(live, &self.world, self.project.root, entity) catch null;
}

/// Current viewport pixel size (`zigame.camera.viewport_size` / projection).
pub fn scriptViewportSize(ctx: *anyopaque) [2]u32 {
    const self = from(ctx);
    return .{ self.ui_width, self.ui_height };
}

/// Request relative mouse lock (`zigame.input.set_cursor_locked`).
pub fn scriptSetCursorLocked(ctx: *anyopaque, locked: bool) void {
    from(ctx).cursor_locked = locked;
}

/// Request hardware cursor visibility (`zigame.input.set_cursor_visible`).
pub fn scriptSetCursorVisible(ctx: *anyopaque, visible: bool) void {
    from(ctx).cursor_visible = visible;
}

/// Instantiate a prefab from Lua (`zigame.world.spawn_prefab`), claiming the
/// full subtree into the calling script's scene.
pub fn scriptSpawnPrefab(ctx: *anyopaque, path: []const u8, pos: ?[3]f32, name: ?[]const u8, source: ?Entity) ?Entity {
    const self = from(ctx);
    const root = prefab_ops.opInstantiate(self, .{
        .path = path,
        .position = pos,
        .name = name,
        .checkpoint = false,
    }) catch return null;
    if (source) |caller| scene_ops.claimLikeTree(self, root, caller);
    return root;
}

/// Claim a Lua-spawned entity into the calling script's scene.
pub fn scriptClaimLike(ctx: *anyopaque, copy: Entity, source: Entity) void {
    scene_ops.claimLike(from(ctx), copy, source);
}

/// Update scene membership after a Lua `entity:set_parent(...)`.
pub fn scriptAfterReparent(ctx: *anyopaque, entity: Entity) void {
    scene_ops.afterReparent(from(ctx), entity);
}

/// Mark an entity (and its subtree) persistent across additive/swap unloads.
pub fn scriptSceneSetPersistent(ctx: *anyopaque, entity: Entity, persistent: bool) bool {
    return scene_ops.setPersistent(from(ctx), entity, persistent);
}

pub fn scriptTimeElapsed(ctx: *anyopaque) f64 {
    return from(ctx).elapsed;
}

pub fn scriptSceneClock(ctx: *anyopaque) f64 {
    return from(ctx).sceneClock();
}

pub fn scriptTimeFrame(ctx: *anyopaque) u64 {
    return from(ctx).frame;
}

pub fn scriptTimeScale(ctx: *anyopaque) f32 {
    return from(ctx).time_scale;
}

pub fn scriptSetTimeScale(ctx: *anyopaque, scale: f32) void {
    if (!std.math.isFinite(scale)) return;
    from(ctx).time_scale = std.math.clamp(scale, 0.05, 16.0);
}

pub fn scriptAppQuit(ctx: *anyopaque) void {
    from(ctx).quit_requested = true;
}

/// `zigame.scene` asking for a scene: the request a `load_scene` row queues. False when refused.
pub fn scriptSceneRequest(ctx: *anyopaque, path: []const u8, mode_name: []const u8, entity: ?Entity) bool {
    const self = from(ctx);
    const mode = std.meta.stringToEnum(reactions_mod.SceneMode, mode_name) orelse return false;
    var request = reactions_mod.SceneRequest.init(path, mode) orelse return false;
    if (entity) |value| request.source = value;
    if (self.pending_scene_count >= self.pending_scenes.len) return false;
    tick_ops.queueScene(self, &request);
    return true;
}

/// `zigame.scene`'s count of loaded scenes.
pub fn scriptSceneCount(ctx: *anyopaque) usize {
    return from(ctx).scene_set.count;
}

/// `zigame.scene`'s loaded scene path at `index`, copied into `buffer` (empty past the end).
pub fn scriptScenePathAt(ctx: *anyopaque, index: usize, buffer: []u8) []const u8 {
    const self = from(ctx);
    if (index >= self.scene_set.count) return buffer[0..0];
    const path = self.scene_set.scenes[index].getPath();
    const length = @min(path.len, buffer.len);
    @memcpy(buffer[0..length], path[0..length]);
    return buffer[0..length];
}

/// The trace's row for a variable a script or an op wrote (`EventLog.recordWritten`). A word is
/// told as the word: the event carries only a number.
fn noteWrittenVariable(self: *Session, event: *const components.GameEvent, name: []const u8) void {
    var buffer: [96]u8 = undefined;
    const variable = if (components.variables_mod.tableConst(&self.world)) |table| table.get(event.name()) else null;
    const word = if (variable) |held| held.kind == .text else false;
    const value = (if (word)
        std.fmt.bufPrint(&buffer, "{f}", .{std.json.fmt(variable.?.getText(), .{})})
    else
        std.fmt.bufPrint(&buffer, "{d}", .{event.number})) catch "null";
    self.event_log.recordWritten(event.source, name, event.name(), value);
}

/// Every event the reactions saw, in the order they saw it: one trace row
/// (so `zigame events` and `t.events{}` show it) and one delivery to the
/// Lua bus (so `zigame.on("collect", …)` runs next frame). A `variable`
/// event gets its own trace kind because "the score changed" is the
/// question a person asks most often.
fn noteGameEvent(ctx: *anyopaque, event: *const components.GameEvent) void {
    const self = from(ctx);
    // A Spawner's copy (with its children) and a Shooter's bullet are in the scene their
    // maker is in, so unloading a level takes its enemies with it.
    if (event.kind == .spawned or event.kind == .fire) scene_ops.claimLikeTree(self, event.other, event.source);
    const name = self.world.getName(event.source) orelse "";
    switch (event.kind) {
        .enter => self.event_log.recordFmt(.trigger_enter, event.source, name, "{{\"other\":{d},\"other_name\":{f}}}", .{ event.other, std.json.fmt(self.world.getName(event.other) orelse "", .{}) }),
        .exit => self.event_log.recordFmt(.trigger_exit, event.source, name, "{{\"other\":{d},\"other_name\":{f}}}", .{ event.other, std.json.fmt(self.world.getName(event.other) orelse "", .{}) }),
        .variable => if (event.written) noteWrittenVariable(self, event, name) else self.event_log.recordFmt(.variable_changed, event.source, name, "{{\"name\":{f},\"value\":{d}}}", .{ std.json.fmt(event.name(), .{}), event.number }),
        .stay => {},
        else => self.event_log.recordFmt(.script_event, event.source, name, "{{\"event\":{f},\"other\":{d},\"value\":{d}}}", .{ std.json.fmt(event.topic(), .{}), event.other, event.number }),
    }
    quest_ops.hear(self, event);
    // A script's own `zigame.emit` is already on the Lua bus; handing it
    // back would deliver it twice.
    if (event.from_script) return;
    if (self.scripts) |scripts| scripts.queueGameEvent(event);
}
