//! `ScriptRuntime` — one sandboxed Lua 5.4 state per `World`.
//!
//! What it owns: the Lua state, one *script instance* per alive entity whose
//! `Script` component is enabled, the timers / coroutines / event listeners those
//! instances registered, and the list of failures the host drains. What it does
//! not own: the World, the registry or the project — those are borrowed, so a
//! runtime can be created and dropped around a session without touching them.
//!
//! Frame shape (`update(dt)`; a frozen frame — a pausing screen, `updatePaused` —
//! runs steps 1–2 for every script and 3–4 only for those that `runs_while_paused`):
//!   1. sync instances with the World (load new scripts + `on_start`, `on_destroy`
//!      the ones whose entity died, whose component went away or was disabled),
//!   2. deliver the events emitted last tick, in emit order,
//!   3. `on_update(self, dt)` for every live instance, in creation order,
//!   4. timers (`after` / `every`), then coroutines (`spawn` / `wait`),
//!   5. roll the input frame so `pressed`/`released` edge on the next one.
//!
//! Sandbox: only base, table, string, math, coroutine and utf8 are opened (no
//! io, os, package, debug, and no loading of binary chunks); an instruction-count
//! hook aborts a runaway script; the Lua allocator is capped (`limits.zig`); and
//! every entry into Lua goes through `protectedCall` with a traceback message
//! handler, so a script error is recorded as data and never reaches the engine.
const std = @import("std");
const steam = @import("../native/steam.zig");
const zlua = @import("zlua");
const core = @import("../core.zig");
const bindings = @import("bindings.zig");
const action_calls = @import("action_calls.zig");
const cue_calls = @import("cue_calls.zig");
const ui_bindings = @import("ui_bindings.zig");
const ui_data = @import("../ui/data.zig");
const blocking_io = @import("../util/blocking_io.zig");
const errors_mod = @import("errors.zig");
const input_mod = @import("input.zig");
const limits = @import("limits.zig");
const block_pool = @import("block_pool.zig");
const lua_patch = @import("lua_patch.zig");
const costs_mod = @import("costs.zig");
const line_finder = @import("line_finder.zig");
const physics_mod = @import("../physics/physics.zig");
const audio_mod = @import("../audio/audio.zig");
const haptics = @import("../runtime/haptics.zig");
const pad_light = @import("../runtime/pad_light.zig");
const trigger_feel = @import("../runtime/trigger_feel.zig");
const local_players = @import("../runtime/local_players.zig");
const control_listen = @import("../runtime/control_listen.zig");
const control_rows = @import("../runtime/control_rows.zig");
const player_options = @import("../runtime/player_options.zig");
const player_settings = @import("../runtime/player_settings.zig");
const subtitles = @import("../runtime/subtitles.zig");
const procgen_edits = @import("../procgen/edits.zig");
const HeightMap = @import("../terrain/height_map.zig").HeightMap;
const bench = @import("../harness/bench.zig");
const WritingCalls = @import("writing_calls.zig").WritingCalls;

pub const Lua = zlua.Lua;
pub const World = core.ecs.World;
pub const Entity = core.ecs.Entity;
pub const ComponentRegistry = core.ecs.ComponentRegistry;
pub const ScriptError = errors_mod.ScriptError;
pub const Phase = errors_mod.Phase;
pub const InputSnapshot = input_mod.InputSnapshot;
pub const PhysicsWorld = physics_mod.PhysicsWorld;
pub const AudioEngine = audio_mod.AudioEngine;
pub const CollisionEvent = physics_mod.CollisionEvent;
pub const game_events = @import("../components/event_bus.zig");
pub const script_fields = @import("script_fields.zig");

const ScriptComponent = core.components.ScriptComponent;
const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.script);
const old_lua = @import("old_lua.zig");
const save_loaded = @import("save_loaded.zig");
const old_name = @import("../ecs/old_name.zig");

/// Sandbox and budget settings. The defaults are what a project gets unless the
/// host overrides them.
pub const Options = struct {
    /// Lua VM instructions one call (one `on_update`, one timer, one resume) may
    /// execute before it is aborted with an error. ~5 M is far more than a frame
    /// of honest game logic and still stops an infinite loop in milliseconds.
    instruction_limit: u64 = 5_000_000,
    /// Live bytes the Lua state may hold while a script runs. Exhaustion
    /// becomes a Lua error inside the script's `protectedCall`.
    memory_limit_bytes: usize = 64 * 1024 * 1024,
    /// Extra bytes the *engine* may use above that cap when it builds tables
    /// for a script (`self`, an environment, an entity handle). Those calls are
    /// not inside a pcall, so a Lua memory error there would abort the process:
    /// the reserve is what keeps a script that filled the cap from taking the
    /// host down with it.
    memory_reserve_bytes: usize = 1024 * 1024,
    /// How often the count hook runs; also the granularity of the limit above.
    hook_interval: u32 = 10_000,
    /// Largest script file read from disk.
    max_script_bytes: usize = 1024 * 1024,
    /// Failures kept before new ones are dropped (the host drains them).
    max_errors: usize = 64,
    /// Most times one `every` timer may fire in a single frame when `dt` is much
    /// larger than its interval (stops a spiral of death after a stall).
    max_catch_up: u32 = 32,
    /// Also write every failure to `std.log` (the engine's log drawer and the
    /// `logs` op read it there). Tests turn it off and read `takeErrors`
    /// instead, because Zig's test runner counts an error log as a failure.
    log_failures: bool = true,
    /// The seed `math.random` starts from (the project's `seed`,
    /// docs/TESTING.md -> "Determinism"). Lua 5.4 otherwise seeds itself from
    /// the clock and the address of a heap object, which would make every run
    /// of the same replay produce different numbers.
    seed: u64 = 1,
};

/// One loaded script: the chunk's environment plus the `self` table the
/// callbacks are called with. Instances live on the heap so timers and
/// coroutines can point at them.
pub const Instance = struct {
    /// The entity the `Script` component sits on.
    entity: Entity,
    /// Project-relative script path (owned).
    path: []u8,
    /// Registry ref of the chunk's `_ENV` table (new on every load/reload).
    env_ref: i32 = zlua.no_ref,
    /// Registry ref of the `self` table (survives reloads, and with it
    /// `self.state`).
    self_ref: i32 = zlua.no_ref,
    /// True once a load or a callback failed: the instance is skipped until it
    /// is reloaded, so one broken script logs once, not once per frame.
    failed: bool = false,
    /// `on_start` has run.
    started: bool = false,
    /// Its `Script.runs_while_paused`, read at every sync: it keeps running
    /// on a frame a screen froze the world for (`updatePaused`).
    runs_while_paused: bool = false,
    /// Sync scratch: seen in this frame's World scan.
    seen: bool = true,
    /// **Nanoseconds its calls took this frame** — `on_update`, its timers,
    /// its listeners, its coroutines, and on the frame it was loaded its
    /// chunk and `on_start`. Begins at `between_ns` in every `update`, read by
    /// `slowest` (docs/SCRIPTING.md → "What a script costs").
    frame_ns: u64 = 0,
    /// The same of what the engine called in it since the last `update` (`ask`:
    /// an action of a player), which is told with the next frame's.
    between_ns: u64 = 0,
    /// Its file's place in `ScriptRuntime.costs`. Null: in no row.
    cost_place: ?u32 = null,
};

/// The instance whose calls took longest in the last `update`.
pub const Slowest = struct {
    entity: Entity,
    /// Project-relative script path, borrowed from the instance: valid until
    /// the next `update` or reload.
    path: []const u8,
    ns: u64,
};

/// A pending `after` (one-shot) or `every` (repeating) callback.
pub const Timer = struct {
    id: u32,
    owner: *Instance,
    fn_ref: i32,
    remaining: f32,
    /// 0 for a one-shot `after`.
    interval: f32,
    cancelled: bool = false,
};

/// A coroutine started with `zigame.spawn`, stepped once per frame.
pub const Coroutine = struct {
    id: u32,
    owner: *Instance,
    thread_ref: i32,
    thread: *Lua,
    /// Seconds left on the current `zigame.wait`.
    wait: f32 = 0,
    started: bool = false,
    done: bool = false,
};

/// A `zigame.on(name, fn)` subscription.
pub const Listener = struct {
    id: u32,
    owner: *Instance,
    name: []u8,
    fn_ref: i32,
    cancelled: bool = false,
    /// It asked for what this machine's player did before the host has
    /// answered as well (`{ predicted = true }`).
    predicted: bool = false,
};

/// What the name of a function that waits for an answer begins with (`addAnswer`).
const answer_prefix = "\x00answer";

/// An emitted event waiting for the next frame.
pub const QueuedEvent = struct {
    name: []u8,
    /// Registry ref of the payload, or `zlua.no_ref` when there was none.
    payload_ref: i32,
    /// Only for the listeners that asked (`Listener.predicted`).
    predicted: bool = false,
};

/// The longest name `zigame.require` takes, and the longest path it makes of one:
/// `scripts/<name>.lua`.
pub const max_module_name = 120;
pub const max_module_path = "scripts/".len + max_module_name + ".lua".len;

/// The scripting runtime for one World. Heap-allocated: the Lua state keeps a
/// pointer to it (the memory limiter is a field, and every binding reads the
/// runtime back out of the state's extra space), so it must not move.
pub const ScriptRuntime = struct {
    allocator: Allocator,
    /// Wraps `allocator` for Lua and enforces `options.memory_limit_bytes`.
    limiter: limits.MemoryLimiter,
    /// Under the limiter: where Lua's small blocks come from and go back to.
    blocks: block_pool.BlockPool,
    lua: *Lua,
    world: *World,
    registry: *const ComponentRegistry,
    /// Absolute (or cwd-relative) project root; script paths resolve under it.
    project_dir: []u8,
    options: Options,

    instances: std.ArrayList(*Instance) = .empty,
    timers: std.ArrayList(Timer) = .empty,
    coroutines: std.ArrayList(Coroutine) = .empty,
    listeners: std.ArrayList(Listener) = .empty,
    /// The save that was just loaded, for the scripts that start with the next
    /// frame (`saveLoaded`).
    loaded: ?save_loaded.Loaded = null,
    /// Emitted this frame, delivered at the start of the next one.
    pending: std.ArrayList(QueuedEvent) = .empty,
    /// The batch being delivered (swapped with `pending`).
    delivering: std.ArrayList(QueuedEvent) = .empty,
    failures: std.ArrayList(ScriptError) = .empty,
    /// Failures dropped because `options.max_errors` was reached.
    dropped_failures: u32 = 0,
    /// Reused entity list so the World scan does not allocate every frame.
    scan: std.ArrayList(Entity) = .empty,

    /// **What each script file declares with `zigame.fields`**, keyed by path
    /// (docs/SCRIPTING.md). The registry asks this for the extra fields a
    /// `Script` component carries, so the drawer, the scene file, the schema
    /// and `set_component` all see them.
    fields: script_fields.Table = undefined,

    /// Key/axis state the host fills each frame (`runtime.input`): **player
    /// slot 1**, what `zigame.input` reads.
    input: InputSnapshot = .{},
    /// The other player slots, 2 … `input.max_players`, what
    /// `zigame.input.player(n)` reads (docs/NETWORKING.md → "Players"). Fed
    /// the same way as slot 1 — raw keys, then the session's map — and rolled
    /// with it at the end of every `update`.
    player_input: [input_mod.max_players - 1]InputSnapshot = @splat(.{}),

    /// **The last frame the scripts saw was one a screen froze the world
    /// for** (`updatePaused`), what `zigame.time.paused()` answers.
    world_paused: bool = false,

    /// Told about every `zigame.emit`, so the host can put it in the event
    /// trace (docs/TESTING.md). Null in a runtime nobody is watching.
    emit_hook: ?EmitHook = null,

    /// **Saved games** (`zigame.save.*`, docs/PROJECT_FORMAT.md -> "Saves").
    /// A hook rather than an import because writing a save is file I/O the
    /// session owns; null in a runtime with no host, in which case the calls
    /// answer false rather than failing the script.
    save_hook: ?SaveHook = null,
    /// `zigame.ui.*` (docs/UI.md); null in a runtime with no session.
    screen_hook: ?ScreenHook = null,
    /// The tables the lists of the screens show (docs/UI.md -> "Lists"), and what is
    /// chosen in them; null in a runtime with no session.
    ui_tables: ?*ui_data.Store = null,
    ui_lists_hook: ?ui_bindings.ListsHook = null,
    /// `zigame.scene.*` (docs/SCRIPTING.md -> "Scenes"); null in a
    /// runtime with no session, where the calls answer false and nothing.
    scene_hook: ?SceneHook = null,
    /// `zigame.levels.*` (docs/SCRIPTING.md -> "Levels"); null in a runtime
    /// with no session, where the calls answer false, nil and nothing.
    level_hook: ?LevelHook = null,
    /// The files `zigame.timeline.*` asks about; null in a runtime with no
    /// session, where a shot's name and a length are not known.
    story_hook: ?StoryHook = null,
    /// `zigame.input.rumble` (docs/SCRIPTING.md -> "Input"); null in a runtime
    /// with no session, where the call does nothing at all.
    rumble_hook: ?RumbleHook = null,
    /// `zigame.input.feel` and `light`; null in a runtime with no session,
    /// where they do nothing.
    pad_hook: ?PadHook = null,
    controllers_hook: ?ControllersHook = null,
    /// `zigame.input.enter_context` and the others (docs/SCRIPTING.md ->
    /// "Input"); null in a runtime with no session, which has no contexts.
    contexts_hook: ?ContextsHook = null,
    /// `zigame.player.*` (docs/CONTROLS.md -> "From a script"); null in a
    /// runtime with no session, where every option is the game's own and there
    /// are no controls.
    player_hook: ?PlayerHook = null,
    /// `zigame.audio.play` / `play_at` (docs/AUDIO.md -> "The Lua surface");
    /// null in a runtime with no session, where the sound still plays but
    /// nothing records it.
    sound_hook: ?SoundHook = null,
    /// `zigame.subtitles.*` and the words of a sound a script plays
    /// (docs/AUDIO.md -> "Subtitles"); null in a runtime with no session.
    subtitle_hook: ?SubtitleHook = null,
    /// `zigame.planet.*` (docs/PROCGEN.md -> "From a script"); null in a
    /// runtime with no session, where a dig answers 0 and `density` nil.
    planet_hook: ?PlanetHook = null,
    /// The height map a `Terrain` stands on, for `zigame.terrain.*`; null in a
    /// runtime with no session, where such a terrain answers nil.
    height_map_hook: ?HeightMapHook = null,
    /// `zigame.physics.break_now(entity)` (docs/PHYSICS.md -> "Destruction").
    break_now_hook: ?BreakNowHook = null,
    /// `zigame.nav.*` beyond `find_path` (docs/NAVIGATION.md -> "Asking"); null
    /// in a runtime with no session, where a question about the ground raises.
    nav_hook: ?NavHook = null,
    /// `zigame.net.*` (docs/NETWORKING.md -> "Lua API"): live session queries,
    /// custom messages, and in-game host/join/leave.
    net_hook: ?NetHook = null,
    /// The standalone runner owns this information for the life of its window.
    steam_info: if (steam.enabled) ?*const steam.Info else void = if (steam.enabled) null else {},
    /// Viewport size and hardware cursor control (`zigame.camera.*`, `zigame.input.set_cursor_*`).
    viewport_hook: ?ViewportHook = null,
    /// Prefab spawning and scene ownership (`zigame.world.spawn_prefab`, `spawn`, `set_parent`).
    world_hook: ?WorldHook = null,
    /// Simulation clock, time scale, and app quit (`zigame.time.*`, `zigame.app.quit`).
    time_hook: ?TimeHook = null,

    /// The simulation `zigame.physics.*` reaches, borrowed from the session.
    /// Null when the session has no physics world (init failed, logged there),
    /// in which case those calls answer "no body" instead of failing the script.
    physics: ?*PhysicsWorld = null,

    /// The players' pose history `as_seen_by` queries rewind through
    /// (docs/NETWORKING.md → "Lag compensation"), attached by the state-sync
    /// host (or, answering nothing, a client) only around its own step.
    /// Null offline: the query tests the players where they are.
    lag_comp: ?*core.net.state_sync.lag_comp.History = null,

    /// The crowds `zigame.crowd.*` reaches (docs/SCALE.md), borrowed from the
    /// session. Null in a runtime with no session, where every call answers
    /// nothing (`nil`, 0, false) rather than failing the script.
    crowds: ?*core.crowd.Crowds = null,

    /// Live XPBD cloth garments `zigame.cloth.*` reaches, borrowed from the session.
    cloths: ?*core.cloth.Cloths = null,

    /// Loaded fighting movesets (`zigame.fight.*`, docs/FIGHTING.md), borrowed
    /// from the session.
    fight_library: ?*core.fighting.system.Library = null,

    /// Loaded glTF animation models (`zigame.animation.*`), borrowed from the session.
    animation_library: ?*core.animation.Library = null,
    fur_cache: @import("../fur/surface.zig").Cache = .{},
    photo_hook: ?@import("photo_bindings.zig").Hook = null,

    /// The engine event bus (`components/event_bus.zig`), borrowed from the
    /// session: `zigame.emit` puts a `custom` event on it so a reaction row can
    /// answer a script, and `zigame.vars.set` puts the change on it. Null in a
    /// runtime nobody wired one to, in which case those calls simply stay
    /// inside Lua.
    bus: ?*game_events.Bus = null,

    /// The mixer `zigame.audio.*` reaches, borrowed from the session. Null when
    /// the session has no audio engine (init failed, logged there); the calls
    /// then do nothing rather than fail the script, because a game must not
    /// break because a machine has no sound card.
    audio: ?*AudioEngine = null,

    /// What `zigame.net.act` starts its action with; null: nothing runs
    /// actions here (`action_calls.zig`).
    action_hook: ?action_calls.Hook = null,
    /// What `zigame.cue` plays with; null: nothing plays cues here
    /// (`cue_calls.zig`).
    cue_hook: ?cue_calls.Hook = null,
    /// A script held more than an action's memory covers, said once.
    action_memory_full: bool = false,

    /// The instance whose code is running (error attribution, `zigame.after`).
    current: ?*Instance = null,
    /// Instructions counted by the hook since the current call started.
    instructions: u64 = 0,
    /// True while the console runs a read-only line (the agent's `eval`, every
    /// watch): every binding that changes the game raises instead
    /// (`bindings.refuseReadOnly`).
    read_only: bool = false,
    /// Where the calls that change the game are noted while a chunk that may
    /// be taken back runs (`ops/run_lua_ops.zig`); null for everything else.
    writing_calls: ?*WritingCalls = null,
    /// Why the last `exportPersistStatesJson` refused (`zigame.save.write`
    /// answers it as its second value).
    state_refusal: StateRefusal = .none,
    /// Instructions counted by the hook since the runtime was made, in steps
    /// of `options.hook_interval` — never reset. A deterministic measure of
    /// how much Lua has run, which is what a test's virtual clock reads
    /// (docs/TESTING.md → "The perf monitor").
    instructions_total: u64 = 0,
    /// What each instance's calls are timed with (`Instance.frame_ns`): null
    /// is the real clock; a Session hands over its own (`setPerfClock`).
    clock: ?bench.Clock = null,
    /// What each script file cost, all its entities together.
    costs: costs_mod.Costs = .{},
    /// The lines the scripts' time went to, over the last frames someone
    /// asked about (`lookForLines`); null until someone does.
    finder: ?*line_finder.LineFinder = null,
    /// Frames it still looks at. At 0 a script is watched for its instruction
    /// count and nothing else.
    finder_frames: u32 = 0,
    /// The one script file it looks at (its place in `costs`), until that has
    /// taken `finder_ns` more. Null: it looks for a number of frames.
    finder_place: ?u32 = null,
    finder_ns: u64 = 0,
    /// A call of this frame had its lines watched and took several times as
    /// long as it does: the frame is no measure of the game.
    was_watched: bool = false,
    /// The same of what the engine called since the last `update` (`ask`).
    watched_between: bool = false,
    /// Ids handed to timers, coroutines and listeners.
    next_id: u32 = 1,
    /// The components scripts named last, so `entity:set("Transform", …)` in
    /// a loop finds its component without two hash lookups a call
    /// (`bindings.MetaCache`).
    meta_cache: bindings.MetaCache = .{},
    /// The old names its scripts said, each logged once (`old_lua.zig`).
    old_names: old_name.Heard = .{},

    /// Registry ref of the shared read-only base environment.
    base_ref: i32 = zlua.no_ref,
    /// Registry ref of the metatable every instance environment gets
    /// (`__index` = the base environment).
    env_meta_ref: i32 = zlua.no_ref,
    /// Registry ref of the entity-handle metatable.
    entity_meta_ref: i32 = zlua.no_ref,
    /// Registry ref of the table holding the entity methods.
    entity_methods_ref: i32 = zlua.no_ref,
    /// Registry ref of the cancel-handle metatable.
    handle_meta_ref: i32 = zlua.no_ref,
    /// Registry ref of the array of `zigame.input.player(n)` tables, one per
    /// slot, made once at install (`bindings.installPlayerTables`).
    players_ref: i32 = zlua.no_ref,
    /// Registry ref of the cached `zigame.require` module table (cleared on Stop).
    modules_ref: i32 = zlua.no_ref,
    /// Active `zigame.require` stack for cycle detection (zero allocation).
    require_stack: [16][max_module_path]u8 = @splat(@splat(0)),
    require_lens: [16]u8 = @splat(0),
    require_depth: usize = 0,

    /// What `zigame.physics.break_now` calls into the Session's physics kit.
    pub const BreakNowHook = struct {
        ctx: *anyopaque,
        call: *const fn (ctx: *anyopaque, entity: Entity) ?u32,
    };

    /// How a match stands, as `zigame.net.state()` says it.
    pub const NetState = enum {
        offline,
        /// Asked to join; the host has not answered yet.
        joining,
        /// In, or hosting, and the match has not started.
        waiting,
        playing,
        /// The host turned this copy away.
        refused,
        /// Over: the other side left, or the match could not go on.
        stopped,
    };

    /// Snapshot of live network session state returned to Lua (`zigame.net.*`).
    pub const NetInfo = struct {
        state: NetState = .offline,
        /// The match's last words, for a player to read; "" for none.
        note: []const u8 = "",
        networked: bool = false,
        is_host: bool = false,
        started: bool = false,
        local_slot: u8 = 1,
        players: u8 = 1,
        rtt_ms: f32 = 0,
        model: []const u8 = "",
    };

    /// One joined remote peer row for `zigame.net.players()`.
    pub const NetPeerRow = struct {
        peer: u8 = 0,
        slot: u8 = 0,
        rtt_ms: f32 = 0,
    };

    /// What `zigame.net.*` calls into the Session's live network driver.
    pub const NetHook = struct {
        ctx: *anyopaque,
        info: *const fn (ctx: *anyopaque) NetInfo,
        peers: *const fn (ctx: *anyopaque, out: []NetPeerRow) usize,
        send: *const fn (ctx: *anyopaque, target_slot: u8, topic: []const u8, data: []const u8) bool,
        host: *const fn (ctx: *anyopaque, port: u16, model: []const u8, expected: u8, max_players: u8) bool,
        join: *const fn (ctx: *anyopaque, address: []const u8, model: []const u8) bool,
        leave: *const fn (ctx: *anyopaque) void,
    };

    /// A watcher on `zigame.emit`. It runs on the owner thread inside the
    /// script call, so it must not touch Lua or fail.
    pub const EmitHook = struct {
        ctx: *anyopaque,
        call: *const fn (ctx: *anyopaque, name: []const u8) void,
    };

    /// What `zigame.save.*` reaches. `write`/`read`/`remove` answer whether
    /// they worked; `count` and `slotAt` are the slot list a title screen
    /// shows, read one name at a time so nothing has to be allocated for Lua.
    pub const SaveHook = struct {
        ctx: *anyopaque,
        write: *const fn (ctx: *anyopaque, slot: []const u8) bool,
        read: *const fn (ctx: *anyopaque, slot: []const u8) bool,
        remove: *const fn (ctx: *anyopaque, slot: []const u8) bool,
        count: *const fn (ctx: *anyopaque) usize,
        /// The name of slot `index`, written into `buffer`; empty when there
        /// is no such slot.
        slotAt: *const fn (ctx: *anyopaque, index: usize, buffer: []u8) []const u8,
    };

    /// Viewport pixel dimensions and cursor lock/visibility (`zigame.camera.*`, `zigame.input.set_cursor_*`).
    pub const ViewportHook = struct {
        ctx: *anyopaque,
        size: *const fn (ctx: *anyopaque) [2]u32,
        setCursorLocked: *const fn (ctx: *anyopaque, locked: bool) void,
        setCursorVisible: *const fn (ctx: *anyopaque, visible: bool) void,
    };

    /// Prefab spawning and scene membership hooks (`zigame.world.*`).
    pub const WorldHook = struct {
        ctx: *anyopaque,
        spawnPrefab: *const fn (ctx: *anyopaque, path: []const u8, pos: ?[3]f32, name: ?[]const u8, source: ?Entity) ?Entity,
        claimLike: *const fn (ctx: *anyopaque, copy: Entity, source: Entity) void,
        afterReparent: *const fn (ctx: *anyopaque, entity: Entity) void,
    };

    /// Simulation clock, time scale, and app quit (`zigame.time.*`, `zigame.app.quit`).
    pub const TimeHook = struct {
        ctx: *anyopaque,
        elapsed: *const fn (ctx: *anyopaque) f64,
        /// The clock the scene is drawn by (`Session.sceneClock`): where its waves are.
        scene: *const fn (ctx: *anyopaque) f64,
        frame: *const fn (ctx: *anyopaque) u64,
        scale: *const fn (ctx: *anyopaque) f32,
        setScale: *const fn (ctx: *anyopaque, scale: f32) void,
        quit: *const fn (ctx: *anyopaque) void,
    };

    /// What `zigame.ui.*` reaches (docs/UI.md → "Screens"). Showing and hiding
    /// are the two verbs a script needs, plus live widget updates and screen
    /// fades. A runtime with no host answers false and "".
    pub const ScreenHook = struct {
        ctx: *anyopaque,
        show: *const fn (ctx: *anyopaque, name: []const u8, toggle: bool) bool,
        hide: *const fn (ctx: *anyopaque, name: []const u8) bool,
        isShown: *const fn (ctx: *anyopaque, name: []const u8) bool,
        /// The name of the widget the focus is on, or "" — what a script asks
        /// to know which slot a save-picker click landed on.
        focus: *const fn (ctx: *anyopaque, name: []const u8, buffer: []u8) []const u8,
        setText: ?*const fn (ctx: *anyopaque, screen: []const u8, widget: []const u8, text: []const u8) bool = null,
        getText: ?*const fn (ctx: *anyopaque, screen: []const u8, widget: []const u8, buf: []u8) ?[]const u8 = null,
        setVisible: ?*const fn (ctx: *anyopaque, screen: []const u8, widget: []const u8, visible: bool) bool = null,
        setImage: ?*const fn (ctx: *anyopaque, screen: []const u8, widget: []const u8, texture: []const u8) bool = null,
        setBar: ?*const fn (ctx: *anyopaque, screen: []const u8, widget: []const u8, value: f32, max_val: ?f32) bool = null,
        setFocus: ?*const fn (ctx: *anyopaque, screen: []const u8, widget: []const u8) bool = null,
        fade: ?*const fn (ctx: *anyopaque, alpha: f32, duration: f32, color: ?[4]f32) void = null,
    };

    /// One level as `zigame.levels.list()` shows it. The strings are borrowed
    /// for the length of the call that reads them.
    pub const LevelInfo = struct {
        name: []const u8,
        scene: []const u8,
        unlocked: bool,
        completed: bool,
        best_time: ?f64,
        best_score: ?f64,
    };

    /// What `zigame.timeline.*` and `zigame.talk.*` read beside the world
    /// (docs/STORY.md): the time line, or the conversation, of a file; null for
    /// one that does not read.
    pub const StoryHook = struct {
        ctx: *anyopaque,
        plan: *const fn (ctx: *anyopaque, file: []const u8) ?*const @import("../story/timeline_plan.zig").Plan,
        script: *const fn (ctx: *anyopaque, file: []const u8) ?*const @import("../story/talk_file.zig").Script,
        quests: *@import("../story/quest_control.zig").Cache,
    };

    /// What `zigame.levels.*` reaches (docs/PROJECT_FORMAT.md -> "Levels and
    /// progression"). Starting, completing and leaving are REQUESTS the
    /// session performs after the frame, like a `start_level` row.
    pub const LevelHook = struct {
        ctx: *anyopaque,
        /// Queue a change; false when the game has no `Levels` list or the
        /// frame's queue is full.
        request: *const fn (ctx: *anyopaque, verb: @import("../components/reactions.zig").LevelRequest.Verb, target: []const u8) bool,
        /// How many levels the list has, and one of them.
        count: *const fn (ctx: *anyopaque) usize,
        level: *const fn (ctx: *anyopaque, index: usize) ?LevelInfo,
        /// The level being played (its index), or null.
        current: *const fn (ctx: *anyopaque) ?usize,
        /// Seconds of play in it.
        time: *const fn (ctx: *anyopaque) f64,
    };

    /// What `zigame.scene.*` reaches. Loading and unloading are
    /// REQUESTS the session performs after the frame, like a `load_scene`
    /// row: a world cannot change under the script that is walking it. A
    /// runtime with no host answers false and an empty list.
    pub const SceneHook = struct {
        ctx: *anyopaque,
        /// Queue a change; `mode` is `replace`, `additive`, `unload` or
        /// `swap` (a `reactions.SceneMode` name). `entity` is the calling
        /// script's, which is what `swap` unloads the scene of. False when
        /// the request was refused (an empty or unknown mode, a full queue).
        request: *const fn (ctx: *anyopaque, path: []const u8, mode: []const u8, entity: ?Entity) bool,
        /// How many scenes are loaded, and the path of the one at `index`
        /// (the base first), written into `buffer`.
        count: *const fn (ctx: *anyopaque) usize,
        pathAt: *const fn (ctx: *anyopaque, index: usize, buffer: []u8) []const u8,
        setPersistent: ?*const fn (ctx: *anyopaque, entity: Entity, persistent: bool) bool = null,
    };

    /// What `zigame.input.rumble` reaches: the session's one rumble door,
    /// which writes the `rumble` trace row and forwards to the host's pads.
    /// It answers NOTHING, on purpose — a script that could branch on "did a
    /// pad take it" would make the game depend on hardware, and two runs of
    /// one replay could disagree (docs/TESTING.md -> "Determinism").
    pub const RumbleHook = struct {
        ctx: *anyopaque,
        /// `entity` is the calling script's own (null outside an instance).
        call: *const fn (ctx: *anyopaque, entity: ?Entity, rumble: haptics.Rumble) void,
        /// What to say of a pattern neither the project nor the engine has,
        /// written into `buffer`; null for one there is.
        unknown: ?*const fn (ctx: *anyopaque, pattern: []const u8, buffer: []u8) ?[]const u8 = null,
    };

    /// What a controller is told besides a rumble (`ops/pad_ops.zig`). Player
    /// 0 is whoever plays at this machine. Nothing is answered about a
    /// controller, for the reason `RumbleHook` gives.
    pub const PadHook = struct {
        ctx: *anyopaque,
        /// Null when it is done, else why it cannot be.
        feel: *const fn (ctx: *anyopaque, player: u8, action: []const u8, feel: ?trigger_feel.Feel) ?[]const u8,
        light: *const fn (ctx: *anyopaque, entity: ?Entity, player: u8, ask: pad_light.Ask) void,
    };

    /// Which controller drives which player at this machine
    /// (`zigame.input.controllers`, `runtime/local_players.zig`). What a script
    /// is told is recorded like the input it stands for, so a replay of it is
    /// told the same.
    pub const ControllersHook = struct {
        ctx: *anyopaque,
        players: *const fn (ctx: *anyopaque) u8,
        setPlayers: *const fn (ctx: *anyopaque, players: u8) void,
        /// The controller at `index`, or null past the last.
        at: *const fn (ctx: *anyopaque, index: usize) ?local_players.Controller,
        /// Controller `number` (from 1) to `player`. False when there is no
        /// such controller or player.
        move: *const fn (ctx: *anyopaque, number: usize, player: u8) bool,
        /// Who holds seat `player`: the device (0 the keyboard, else a
        /// controller's number) and its name; null for an empty seat.
        seat: *const fn (ctx: *anyopaque, player: u8) ?local_players.Holder = noSeat,
        /// The join screen is up.
        joining: *const fn (ctx: *anyopaque) bool = never,
        /// Put the join screen up; false with one player or in a match.
        join: *const fn (ctx: *anyopaque) bool = never,
        /// Player `player` leaves: what drove them is nobody's. False when
        /// nobody was there.
        leave: *const fn (ctx: *anyopaque, player: u8) bool = nobodyLeaves,

        fn noSeat(_: *anyopaque, _: u8) ?local_players.Holder {
            return null;
        }
        fn nobodyLeaves(_: *anyopaque, _: u8) bool {
            return false;
        }
        fn never(_: *anyopaque) bool {
            return false;
        }
    };

    /// The input map's contexts (`ops/input_ops.zig`), which are the game's own
    /// state and live in its world (`components/input_context.zig`).
    pub const ContextsHook = struct {
        ctx: *anyopaque,
        /// The `index`th context the project names, and whether it is on for
        /// `player`; null past the last.
        at: *const fn (ctx: *anyopaque, player: u8, index: usize) ?ContextState,
        /// Turn one on or off for `player`; false when there is nowhere to
        /// keep it. `entity` is the calling script's own.
        set: *const fn (ctx: *anyopaque, entity: ?Entity, player: u8, name: []const u8, on: bool) bool,
    };

    /// One context and whether it is on.
    pub const ContextState = struct { name: []const u8, on: bool };

    /// A player's own controls and options (`ops/player_ops.zig`). What a
    /// script is told of an option is in a recording, and in a match every
    /// machine must compute the same, so there it is the game's own value.
    pub const PlayerHook = struct {
        ctx: *anyopaque,
        option: *const fn (ctx: *anyopaque, player: u8, option: player_options.Option) f32,
        setOption: *const fn (ctx: *anyopaque, player: u8, option: player_options.Option, value: f32) void,
        /// The rows of the controls page after `asked`, in `arena`; null when
        /// it was refused, with why in `said`.
        controls: *const fn (ctx: *anyopaque, arena: Allocator, asked: *const control_rows.Asked, said: *[]const u8) ?[]const control_rows.View,
        /// Back to the game as it is.
        reset: *const fn (ctx: *anyopaque, player: u8, controls: bool, options: bool) void,
        /// What is in their hands: `keyboard`, a controller's maker or `touch`.
        device: *const fn (ctx: *anyopaque, player: u8) []const u8,
        /// One frame of waiting for what they press next on `on`.
        listen: *const fn (ctx: *anyopaque, player: u8, on: player_settings.Device) control_listen.Answer,
        /// Say a line to a player who has the menus read aloud, at once or
        /// after what is being said (`ops/read_aloud_ops.zig`).
        readAloud: *const fn (ctx: *anyopaque, line: []const u8, now: bool) void,
    };

    /// Told about every one-shot a script plays, so the host can write the
    /// `audio_play` trace row a play test counts (docs/TESTING.md -> "Event
    /// trace"). Called whether or not a sound device exists: the row is what
    /// the game ASKED for, never what the hardware did.
    pub const SoundHook = struct {
        ctx: *anyopaque,
        /// `entity` is the calling script's own (null outside an instance).
        call: *const fn (ctx: *anyopaque, entity: ?Entity, clip: []const u8, bus: []const u8) void,
    };

    /// Words on the screen (`ops/subtitle_ops.zig`). Nothing is answered about
    /// them: a player may have turned them off.
    pub const SubtitleHook = struct {
        ctx: *anyopaque,
        /// A script played `clip`, at a place or everywhere.
        heard: *const fn (ctx: *anyopaque, clip: []const u8, at: ?[3]f32) void,
        say: *const fn (ctx: *anyopaque, line: subtitles.Said) void,
        clear: *const fn (ctx: *anyopaque) void,
    };

    /// What `zigame.planet.*` reaches: the Session's procedural worlds
    /// (`ops/procgen_ops.zig`). An edit is live only — the running game's,
    /// never a file.
    pub const PlanetHook = struct {
        ctx: *anyopaque,
        /// A dig, fill or smooth of a sphere at a world point; answers how many of the
        /// finest chunks it reaches, or null when no world holds the point.
        edit: *const fn (ctx: *anyopaque, op: procgen_edits.Op, center: [3]f32, radius: f32) ?u32,
        /// The density at a world point (negative inside rock), or null.
        density: *const fn (ctx: *anyopaque, point: [3]f32) ?f32,
        /// The (edited) ground under or over a world point, along the
        /// world's up there — or null when no world holds it.
        ground: ?*const fn (ctx: *anyopaque, point: [3]f32) ?[3]f32 = null,
        /// The world's up at a world point (a planet's radius), or null.
        up: ?*const fn (ctx: *anyopaque, point: [3]f32) ?[3]f32 = null,
        /// The structures placed by rule: fills `out` with each site's world
        /// position and piece count, answers how many there are in all.
        structures: ?*const fn (ctx: *anyopaque, out: []StructureSite) usize = null,
        /// The same of an axis-aligned box.
        editBox: ?*const fn (ctx: *anyopaque, op: procgen_edits.Op, center: [3]f32, half_extents: [3]f32) ?u32 = null,
        /// The biome index (`0..7`) at a world point, or null.
        biome: ?*const fn (ctx: *anyopaque, point: [3]f32) ?u8 = null,
        /// The outward surface normal from the density gradient at a world point, or null.
        normal: ?*const fn (ctx: *anyopaque, point: [3]f32) ?[3]f32 = null,
    };

    /// The Session's loaded height maps (`ops/height_terrain_ops.zig`).
    pub const HeightMapHook = struct {
        ctx: *anyopaque,
        /// The map of a terrain entity, loaded, or null when it has none.
        map: *const fn (ctx: *anyopaque, entity: Entity) ?*const HeightMap,
        /// The ground at a place of a terrain, in its own metres, where a volume
        /// is set into it; null where the map says it.
        ground: ?*const fn (ctx: *anyopaque, entity: Entity, x: f32, z: f32) ?Ground = null,

        /// How high it is in the world and the way it faces.
        pub const Ground = struct { height: f32, normal: [3]f32 };
    };

    /// The level's walkable ground (`ops/nav_ops.zig`).
    pub const NavHook = struct {
        ctx: *anyopaque,
        /// The ground, ready to be asked; `looks_on` leaves no trace in the
        /// game. Null when there is no memory for it.
        ask: *const fn (ctx: *anyopaque, looks_on: bool) ?core.navmesh.questions.Questions,
        /// Who sees whom; null without physics, and while the level does not play.
        eyes: *const fn (ctx: *anyopaque) ?core.navmesh.questions.Eyes,
        /// What an agent is about; null before its first tick.
        walker: *const fn (ctx: *anyopaque, entity: Entity) ?*const core.navmesh.walker.Walker,
        /// An agent was sent after somebody, whoever had that id before.
        sent: *const fn (ctx: *anyopaque, entity: Entity, target: Entity) void,
        /// Where a walker's places are in the level.
        lay: *const fn (ctx: *anyopaque) core.navmesh.lay.Lay,
    };

    /// One structure a world placed, as a script sees it.
    pub const StructureSite = struct {
        position: [3]f32,
        pieces: u32,
    };

    pub const InitError = error{ OutOfMemory, LuaStateFailed };

    /// Create a runtime for `world`. `project_dir` is copied; `world` and
    /// `registry` are borrowed and must outlive the runtime.
    pub fn init(
        allocator: Allocator,
        world: *World,
        registry: *const ComponentRegistry,
        project_dir: []const u8,
        options: Options,
    ) InitError!*ScriptRuntime {
        const self = try allocator.create(ScriptRuntime);
        errdefer allocator.destroy(self);
        const dir = try allocator.dupe(u8, project_dir);
        errdefer allocator.free(dir);
        self.* = .{
            .allocator = allocator,
            .blocks = .{ .child = allocator },
            .limiter = .{
                .child = undefined, // the pool, once it is at its final address
                .limit = options.memory_limit_bytes,
                .reserve = options.memory_reserve_bytes,
            },
            .lua = undefined,
            .world = world,
            .registry = registry,
            .project_dir = dir,
            .options = options,
        };
        self.limiter.child = self.blocks.allocator();
        errdefer self.blocks.deinit();
        self.lua = Lua.init(self.limiter.allocator()) catch return error.LuaStateFailed;
        errdefer self.lua.deinit();
        // Links only against zigame's patched Lua, whose loop keeps the
        // count `resetBudget` sets (lua_patch.zig, vendor/lua/PORTING.md).
        _ = lua_patch.marker();
        // The declaration table reads files and evaluates one table literal in
        // an empty environment; it borrows this state and the project root.
        self.fields = script_fields.Table.init(allocator, self.lua, self.project_dir);
        self.stashSelf();
        try bindings.install(self);
        self.resetBudget(self.lua);
        return self;
    }

    /// Run `on_destroy` for every live instance, then release everything
    /// (including any failures the host never drained).
    pub fn deinit(self: *ScriptRuntime) void {
        self.stopAll();
        self.instances.deinit(self.allocator);
        self.timers.deinit(self.allocator);
        self.coroutines.deinit(self.allocator);
        self.listeners.deinit(self.allocator);
        self.pending.deinit(self.allocator);
        self.delivering.deinit(self.allocator);
        self.scan.deinit(self.allocator);
        self.freeErrorStrings(self.failures.items);
        self.failures.deinit(self.allocator);
        self.costs.deinit(self.allocator);
        self.forgetLines();
        self.fields.deinit();
        self.lua.deinit();
        self.blocks.deinit();
        self.allocator.free(self.project_dir);
        self.allocator.destroy(self);
    }

    /// Put the runtime's address in the Lua state's extra space, where every
    /// binding and the instruction hook read it back (Lua copies it into each
    /// new coroutine, so threads find it too).
    fn stashSelf(self: *ScriptRuntime) void {
        const extra = self.lua.getExtraSpace();
        std.debug.assert(extra.len >= @sizeOf(usize));
        const address = @intFromPtr(self);
        @memcpy(extra[0..@sizeOf(usize)], std.mem.asBytes(&address));
    }

    /// The runtime that owns `lua` (or the coroutine `lua` belongs to).
    pub fn fromState(lua: *Lua) *ScriptRuntime {
        const extra = lua.getExtraSpace();
        var address: usize = 0;
        @memcpy(std.mem.asBytes(&address), extra[0..@sizeOf(usize)]);
        return @ptrFromInt(address);
    }

    // ─── Frame ──────────────────────────────────────────────────────────

    /// Advance the scripting layer by `dt` seconds. Never fails: a script error
    /// is recorded (see `takeErrors`) and the offending instance is skipped.
    pub fn update(self: *ScriptRuntime, dt: f32) void {
        self.world_paused = false;
        self.beginCounting();
        self.syncInstances();
        self.deliverEvents();
        self.runFrame(dt, .all);
        self.addCosts();
        self.input.endFrame();
        for (&self.player_input) |*slot| slot.endFrame();
    }

    /// A frame's calls are counted from here, with what the engine called in
    /// the scripts since the last one.
    fn beginCounting(self: *ScriptRuntime) void {
        self.was_watched = self.watched_between;
        self.watched_between = false;
        for (self.instances.items) |instance| {
            instance.frame_ns = instance.between_ns;
            instance.between_ns = 0;
        }
    }

    /// This frame's calls, by file (`costs`). One whose lines were watched
    /// is in no count.
    fn addCosts(self: *ScriptRuntime) void {
        if (self.finder_frames != 0) self.lookedOn();
        if (self.was_watched) return;
        self.costs.beginFrame();
        for (self.instances.items) |instance| {
            if (instance.frame_ns == 0) continue;
            self.costs.add(instance.cost_place orelse continue, instance.entity, instance.frame_ns);
        }
        self.costs.endFrame();
    }

    /// The finder has looked at one frame more.
    fn lookedOn(self: *ScriptRuntime) void {
        self.finder_frames -= 1;
        const place = self.finder_place orelse return;
        for (self.instances.items) |instance| {
            if (instance.cost_place == place) self.finder_ns -|= instance.frame_ns;
        }
        // It has done what it does in a usual frame: its line is known.
        if (!self.was_watched or self.finder_ns != 0) return;
        self.finder.?.known.set(place);
        self.finder_frames = 0;
    }

    /// **Look for the lines the scripts' time goes to** over the next
    /// `frames` frames; `foundLines` has the answer after them. `places`: the
    /// files it looks at, by their place in `costs`; null is all of them.
    /// Those frames run each of them several times slower, and change nothing
    /// it does. A look that is going on is left to end.
    pub fn lookForLines(self: *ScriptRuntime, frames: u32, places: ?[]const u32) error{OutOfMemory}!void {
        if (self.finder_frames != 0) return;
        const finder = self.finder orelse try self.allocator.create(line_finder.LineFinder);
        finder.* = .{ .clock = self.timingClock() };
        if (places) |wanted| {
            finder.wanted = .empty;
            for (wanted) |place| finder.wanted.?.set(place);
        }
        self.finder = finder;
        self.finder_frames = frames;
        self.finder_place = null;
    }

    /// **The same for the script file `path` alone**, from its next call on
    /// until those took `usual_ns`: what it takes in a frame, so that one in
    /// which it does next to nothing is not the answer. No other script is
    /// slowed, and what is known of their lines stays known. False: they are
    /// known already, or no script has that file.
    pub fn lookForLinesOf(self: *ScriptRuntime, path: []const u8, usual_ns: u64) error{OutOfMemory}!bool {
        const place = self.costs.find(path) orelse return false;
        if (self.finder) |finder| if (finder.known.isSet(place)) return false;
        if (self.finder_frames != 0) return true;
        if (self.finder == null) {
            const finder = try self.allocator.create(line_finder.LineFinder);
            finder.* = .{ .clock = self.timingClock() };
            self.finder = finder;
        }
        self.finder.?.clock = self.timingClock();
        self.finder.?.wanted = .empty;
        self.finder.?.wanted.?.set(place);
        self.finder_frames = most_frames_waited;
        self.finder_place = place;
        self.finder_ns = @max(usual_ns, 1);
        return true;
    }

    /// Frames a look for one script's lines goes on for without them: ten
    /// seconds, in which nothing is slower while that script does nothing.
    const most_frames_waited = 600;

    /// What was found so far. Null: nobody looked, the look at all of them is
    /// still going on, or a script has changed since.
    pub fn foundLines(self: *const ScriptRuntime) ?*const line_finder.LineFinder {
        return if (self.finder_frames == 0 or self.finder_place != null) self.finder else null;
    }

    fn forgetLines(self: *ScriptRuntime) void {
        if (self.finder) |finder| self.allocator.destroy(finder);
        self.finder = null;
        self.finder_frames = 0;
    }

    /// The finder while it looks at the calls of `instance`.
    fn lookingAt(self: *const ScriptRuntime, instance: ?*const Instance) ?*line_finder.LineFinder {
        const running = instance orelse return null;
        if (self.finder_frames == 0) return null;
        const finder = self.finder orelse return null;
        if (finder.wanted) |*wanted| if (!wanted.isSet(running.cost_place orelse return null)) return null;
        return finder;
    }

    /// A call of `instance` begins: with its lines watched, when they are
    /// looked for. Null: they are not.
    fn beginLooking(self: *ScriptRuntime, instance: *const Instance) ?*line_finder.LineFinder {
        const finder = self.lookingAt(instance) orelse return null;
        self.was_watched = true;
        finder.start(instance.cost_place orelse costs_mod.max_files);
        return finder;
    }

    /// **A frame a screen froze the world for** (a screen that `pauses_world`,
    /// docs/UI.md; docs/SCRIPTING.md -> "While the world is paused"). Every
    /// script still LOADS — `on_start` runs, "once, the first frame the script
    /// is loaded", and the ones whose entity went are dropped — so a game that
    /// sets itself up in `on_start` is ready behind its title, and one whose
    /// `on_start` shows the title does it while the title is up. Every
    /// listener hears the events emitted since the last frame, a paused
    /// script's too.
    /// Only the scripts that `runs_while_paused` go on to
    /// `on_update`, timers and coroutines; the rest wait. The input is not
    /// rolled here: the session rolls it on a frozen frame.
    pub fn updatePaused(self: *ScriptRuntime, dt: f32) void {
        self.world_paused = true;
        self.beginCounting();
        self.syncInstances();
        self.deliverEvents();
        self.runFrame(dt, .runs_while_paused);
        self.addCosts();
    }

    /// Which scripts a frame runs.
    const Running = enum { all, runs_while_paused };

    fn runs(instance: *const Instance, running: Running) bool {
        return running == .all or instance.runs_while_paused;
    }

    /// `on_update`, then the timers, then the coroutines, of the scripts
    /// `running` names.
    fn runFrame(self: *ScriptRuntime, dt: f32, running: Running) void {
        for (self.instances.items) |instance| {
            if (instance.failed or !runs(instance, running)) continue;
            // An entity another script destroyed earlier this frame gets no
            // update: its `on_destroy` comes with the next sync, and until
            // then `self` would read nothing (Swarmfall's restart cleared
            // every turret, and each one's update was a script error).
            if (!self.world.isAlive(instance.entity)) continue;
            self.callback(instance, "on_update", .update, dt);
        }
        self.tickTimers(dt, running);
        self.tickCoroutines(dt, running);
        self.compact();
    }

    /// **Load what is new, drop what went, run nothing**: what a game loaded
    /// mid-play (`save_ops`) needs before it puts the saved `self.state`
    /// tables back.
    pub fn startPending(self: *ScriptRuntime) void {
        for (self.instances.items) |instance| instance.frame_ns = 0;
        self.syncInstances();
    }

    /// **The input snapshot of one player slot**, counted from 1: slot 1 is
    /// `input`, the others `player_input`. Null for 0 or a slot past
    /// `input.max_players`, so a caller refuses in its own words.
    pub fn playerInput(self: *ScriptRuntime, slot: u8) ?*InputSnapshot {
        if (slot == 0 or slot > input_mod.max_players) return null;
        if (slot == 1) return &self.input;
        return &self.player_input[slot - 2];
    }

    /// Stop everything: `on_destroy` for each live instance, then drop all
    /// instances, timers, coroutines, listeners, queued events and input state.
    /// The Lua state and the shared environment stay, so `update` can run again.
    pub fn stopAll(self: *ScriptRuntime) void {
        while (self.instances.pop()) |instance| self.teardownInstance(instance);
        self.fur_cache.deinit(self.allocator);
        self.dropAllTimers();
        self.dropAllCoroutines();
        self.dropAllListeners();
        self.dropQueuedEvents();
        self.dropLoaded();
        self.input.clear();
        for (&self.player_input) |*slot| slot.clear();
        self.clearModuleCache();
        self.require_depth = 0;
        // What a script cost is this run's.
        self.costs.reset();
        self.forgetLines();
        self.current = null;
    }

    /// Clear cached `zigame.require` modules (on Stop or full reload).
    pub fn clearModuleCache(self: *ScriptRuntime) void {
        if (self.modules_ref == zlua.no_ref) return;
        const base = self.lua.getTop();
        defer self.lua.setTop(base);
        self.pushRef(self.modules_ref);
        if (self.lua.typeOf(-1) == .table) clearLuaTable(self.lua, -1);
    }

    /// Number of loaded script instances (a test and status-strip readout).
    pub fn instanceCount(self: *const ScriptRuntime) usize {
        return self.instances.items.len;
    }

    /// **The script that cost the most in the last `update`**, or null when no
    /// instance ran anything measurable. Ties go to the first instance in
    /// creation order, so two runs of one replay name the same one.
    pub fn slowest(self: *const ScriptRuntime) ?Slowest {
        var best: ?*const Instance = null;
        for (self.instances.items) |instance| {
            if (instance.frame_ns == 0) continue;
            if (best == null or instance.frame_ns > best.?.frame_ns) best = instance;
        }
        const found = best orelse return null;
        return .{ .entity = found.entity, .path = found.path, .ns = found.frame_ns };
    }

    fn timingClock(self: *const ScriptRuntime) bench.Clock {
        return self.clock orelse .{ .real = blocking_io.io() };
    }

    /// The instance on `entity`, if the runtime loaded one.
    pub fn find(self: *ScriptRuntime, entity: Entity) ?*Instance {
        for (self.instances.items) |instance| {
            if (instance.entity == entity) return instance;
        }
        return null;
    }

    // ─── Failures ───────────────────────────────────────────────────────

    /// Hand the recorded failures to the caller and clear the list. The caller
    /// owns the strings; release them with `freeErrors`.
    pub fn takeErrors(self: *ScriptRuntime) []ScriptError {
        self.dropped_failures = 0;
        return self.failures.toOwnedSlice(self.allocator) catch {
            log.err("out of memory draining script errors", .{});
            return &.{};
        };
    }

    /// Release a slice from `takeErrors` (safe on an empty slice).
    pub fn freeErrors(self: *ScriptRuntime, list: []ScriptError) void {
        self.freeErrorStrings(list);
        if (list.len != 0) self.allocator.free(list);
    }

    fn freeErrorStrings(self: *ScriptRuntime, list: []const ScriptError) void {
        for (list) |item| {
            self.allocator.free(item.path);
            self.allocator.free(item.message);
            self.allocator.free(item.traceback);
        }
    }

    /// Failures waiting to be drained.
    pub fn errorCount(self: *const ScriptRuntime) usize {
        return self.failures.items.len;
    }

    fn record(self: *ScriptRuntime, entity: Entity, path: []const u8, phase: Phase, combined: []const u8) void {
        const split = errors_mod.splitTraceback(combined);
        if (self.options.log_failures) {
            log.err("{s}: {s}: {s}", .{ path, phase.name(), split.message });
        }
        if (self.failures.items.len >= self.options.max_errors) {
            self.dropped_failures += 1;
            return;
        }
        const path_copy = self.allocator.dupe(u8, path) catch return;
        const message = self.allocator.dupe(u8, split.message) catch {
            self.allocator.free(path_copy);
            return;
        };
        const traceback = self.allocator.dupe(u8, split.traceback) catch {
            self.allocator.free(path_copy);
            self.allocator.free(message);
            return;
        };
        self.failures.append(self.allocator, .{
            .entity = entity,
            .path = path_copy,
            .phase = phase,
            .message = message,
            .line = errors_mod.parseLine(split.message, path),
            .traceback = traceback,
        }) catch {
            self.allocator.free(path_copy);
            self.allocator.free(message);
            self.allocator.free(traceback);
        };
    }

    /// Record the error object sitting on top of the Lua stack (what the
    /// traceback message handler produced). The stack is left as it is.
    fn captureError(self: *ScriptRuntime, instance: *Instance, phase: Phase) void {
        const text = self.lua.toString(-1) catch "error object is not a string";
        self.record(instance.entity, instance.path, phase, text);
    }

    // ─── Instances ──────────────────────────────────────────────────────

    /// Bring the instance list in step with the World: load newly scripted
    /// entities, drop the ones that died, lost the component, were disabled or
    /// had their path changed.
    fn syncInstances(self: *ScriptRuntime) void {
        self.scan.clearRetainingCapacity();
        self.scan.appendSlice(self.allocator, self.world.entitiesWith(ScriptComponent)) catch {
            log.err("out of memory scanning scripts; skipping this frame's sync", .{});
            return;
        };
        for (self.instances.items) |instance| instance.seen = false;
        for (self.scan.items) |entity| {
            if (!self.world.isAlive(entity)) continue;
            const script = self.world.getComponent(entity, ScriptComponent) orelse continue;
            const path = script.getPath();
            if (!script.enabled or path.len == 0) continue;
            // Read now: `on_start` below may move the component store.
            const runs_while_paused = script.runs_while_paused;
            if (self.find(entity)) |instance| {
                if (std.mem.eql(u8, instance.path, path)) {
                    instance.seen = true;
                    instance.runs_while_paused = runs_while_paused;
                    continue;
                }
                self.removeInstance(instance);
            }
            const instance = self.createInstance(entity, path) orelse continue;
            instance.seen = true;
            instance.runs_while_paused = runs_while_paused;
        }
        var index: usize = 0;
        while (index < self.instances.items.len) {
            const instance = self.instances.items[index];
            if (instance.seen) {
                index += 1;
                continue;
            }
            _ = self.instances.orderedRemove(index);
            self.teardownInstance(instance);
        }
        // Whoever came with a loaded save has started now, and heard of it.
        self.dropLoaded();
    }

    fn createInstance(self: *ScriptRuntime, entity: Entity, path: []const u8) ?*Instance {
        const instance = self.allocator.create(Instance) catch return null;
        const path_copy = self.allocator.dupe(u8, path) catch {
            self.allocator.destroy(instance);
            return null;
        };
        instance.* = .{ .entity = entity, .path = path_copy, .cost_place = self.costs.placeOf(self.allocator, path) };
        self.instances.append(self.allocator, instance) catch {
            self.allocator.free(path_copy);
            self.allocator.destroy(instance);
            return null;
        };
        bindings.createSelfTable(self, instance);
        self.loadChunk(instance);
        if (!instance.failed) {
            self.callback(instance, "on_start", .start, null);
            instance.started = true;
            self.tellLoaded(instance);
        }
        return instance;
    }

    /// **Put back an instance a state snapshot remembers** (`snapshot.zig`,
    /// docs/NETWORKING.md → "Rollback"): its `self` table made, its chunk run
    /// so its functions exist, and `on_start` NOT run — the snapshot holds
    /// what `on_start` did. Null when the instance could not be made.
    pub fn restoreInstance(self: *ScriptRuntime, entity: Entity, path: []const u8, started: bool, failed: bool) ?*Instance {
        const instance = self.allocator.create(Instance) catch return null;
        const path_copy = self.allocator.dupe(u8, path) catch {
            self.allocator.destroy(instance);
            return null;
        };
        instance.* = .{ .entity = entity, .path = path_copy, .cost_place = self.costs.placeOf(self.allocator, path) };
        self.instances.append(self.allocator, instance) catch {
            self.allocator.free(path_copy);
            self.allocator.destroy(instance);
            return null;
        };
        bindings.createSelfTable(self, instance);
        self.loadChunk(instance);
        instance.started = started;
        if (failed) instance.failed = true;
        return instance;
    }

    /// **Drop an instance without `on_destroy`** — a snapshot being restored
    /// does not have it, so its entity never existed on this timeline.
    pub fn dropInstance(self: *ScriptRuntime, instance: *Instance) void {
        self.removeInstance(instance);
    }

    /// **The script of `entity` is over without an `on_destroy`**: another
    /// machine runs it from here on, or it was never there.
    pub fn letGo(self: *ScriptRuntime, entity: Entity) void {
        if (self.find(entity)) |instance| self.removeInstance(instance);
    }

    /// Cancel every timer, listener, coroutine and queued event (a snapshot
    /// restore puts its own back).
    pub fn dropAllOwned(self: *ScriptRuntime) void {
        self.dropAllTimers();
        self.dropAllListeners();
        self.dropAllCoroutines();
        self.dropQueuedEvents();
    }

    /// Drop an instance that is being replaced (no `on_destroy`: the entity is
    /// still there, only the file changed).
    fn removeInstance(self: *ScriptRuntime, instance: *Instance) void {
        for (self.instances.items, 0..) |candidate, index| {
            if (candidate == instance) {
                _ = self.instances.orderedRemove(index);
                break;
            }
        }
        self.cancelOwnedBy(instance);
        self.releaseInstance(instance);
    }

    /// `on_destroy` (when the script ever started) and release.
    fn teardownInstance(self: *ScriptRuntime, instance: *Instance) void {
        if (!instance.failed and instance.started) {
            self.callback(instance, "on_destroy", .destroy, null);
        }
        self.cancelOwnedBy(instance);
        self.releaseInstance(instance);
    }

    fn releaseInstance(self: *ScriptRuntime, instance: *Instance) void {
        self.dropRef(instance.env_ref);
        self.dropRef(instance.self_ref);
        self.allocator.free(instance.path);
        self.allocator.destroy(instance);
    }

    // ─── Loading and reloading ──────────────────────────────────────────

    /// Re-run the chunk of every instance loaded from `path`, keeping `self`
    /// (and so `self.state`) and the entity's components. `on_start` is *not*
    /// run again; `on_reload(self)` is called when the script defines it. The
    /// instance's timers, coroutines and listeners are cancelled first, because
    /// they hold functions from the previous version of the file.
    pub fn reloadPath(self: *ScriptRuntime, path: []const u8) void {
        self.forgetLines();
        // Invalidate any cached `zigame.require` module so edits to shared helpers take effect.
        self.clearModuleCache();
        for (self.instances.items) |instance| {
            if (!pathMatches(instance.path, path)) continue;
            self.cancelOwnedBy(instance);
            self.dropRef(instance.env_ref);
            instance.env_ref = zlua.no_ref;
            instance.failed = false;
            self.loadChunk(instance);
            if (!instance.failed) self.callback(instance, "on_reload", .load, null);
        }
        self.compact();
    }

    /// Read the file, compile it into a fresh environment and run its top level.
    /// Any failure marks the instance failed and records a `.load` error.
    fn loadChunk(self: *ScriptRuntime, instance: *Instance) void {
        const source = self.readScript(instance.path) catch |err| {
            self.record(instance.entity, instance.path, .load, @errorName(err));
            instance.failed = true;
            return;
        };
        defer self.allocator.free(source);
        const chunk_name = self.allocator.printSentinel("@{s}", .{instance.path}, 0) catch {
            instance.failed = true;
            return;
        };
        defer self.allocator.free(chunk_name);

        const lua = self.lua;
        const base = lua.getTop();
        defer lua.setTop(base);
        lua.pushFunction(zlua.wrap(bindings.messageHandler));
        const handler = base + 1;
        // `.text` only: a compiled chunk could carry hand-made bytecode, which
        // the Lua VM does not verify.
        lua.loadBuffer(source, chunk_name, .text) catch {
            const text = lua.toString(-1) catch "syntax error";
            self.record(instance.entity, instance.path, .load, text);
            instance.failed = true;
            return;
        };
        bindings.pushInstanceEnv(self, instance);
        // Every Lua 5.4 main chunk has `_ENV` as its first upvalue.
        _ = lua.setUpvalue(base + 2, 1) catch {
            self.record(instance.entity, instance.path, .load, "chunk has no _ENV upvalue");
            instance.failed = true;
            return;
        };
        self.invoke(instance, .load, 0, handler);
    }

    /// Read `<project_dir>/<rel>`; `rel` may not escape the project.
    ///
    /// The one door every script file comes through (a `Script`'s file and
    /// `zigame.require`), and a cloned project's script is a stranger's: only
    /// a `.lua` file is read, and never through a symbolic link or junction on
    /// the way from the project root. `require(".env")` read any file, and a
    /// Lua syntax error quoted its words to the console the agent reads; a
    /// `scripts/x.lua -> ~/.ssh/id_ed25519` read one outside the project.
    pub fn readScript(self: *ScriptRuntime, rel: []const u8) ![]u8 {
        if (!std.mem.endsWith(u8, rel, ".lua")) return error.NotALuaScript;
        const path = try resolve(self.allocator, self.project_dir, rel);
        defer self.allocator.free(path);
        if (core.project.project_mod.linkOnTheWay(blocking_io.io(), self.project_dir, path)) return error.ScriptThroughSymlink;
        const source = try std.Io.Dir.cwd().readFileAlloc(
            blocking_io.io(),
            path,
            self.allocator,
            .limited(self.options.max_script_bytes),
        );
        // The effects it plays are read before the first one is wanted.
        if (core.effects.of(self.world)) |system| core.effects.ahead.expectIn(&system.library, rel, source);
        return source;
    }

    // ─── Calling into Lua ───────────────────────────────────────────────

    /// Call `env[name](self[, dt])` when the script defines it.
    fn callback(self: *ScriptRuntime, instance: *Instance, name: [:0]const u8, phase: Phase, dt: ?f32) void {
        if (instance.failed or instance.env_ref == zlua.no_ref) return;
        const lua = self.lua;
        const base = lua.getTop();
        defer lua.setTop(base);
        lua.pushFunction(zlua.wrap(bindings.messageHandler));
        const handler = base + 1;
        self.pushRef(instance.env_ref);
        if (!old_lua.pushOldCallback(self, instance.path, name) and lua.getField(-1, name) != .function) return;
        lua.remove(-2);
        self.pushRef(instance.self_ref);
        var args: i32 = 1;
        if (dt) |seconds| {
            lua.pushNumber(seconds);
            args = 2;
        }
        self.invoke(instance, phase, args, handler);
    }

    /// A fresh instruction budget for the call about to run on `state` (the
    /// main state, or the coroutine being resumed), with the hook back at
    /// `options.hook_interval` — every entry into Lua starts here, because an
    /// over-budget call leaves the hook on every instruction (`instructionHook`).
    pub fn resetBudget(self: *ScriptRuntime, state: *Lua) void {
        self.instructions = 0;
        const look = self.lookingAt(self.current) != null;
        state.setHook(zlua.wrap(instructionHook), .{ .count = true, .line = look, .call = look, .ret = look }, @intCast(self.options.hook_interval));
    }

    /// Run a prepared call (function + args already pushed, `handler` below
    /// them). Records the failure and marks the instance on error; the caller
    /// resets the stack.
    fn invoke(self: *ScriptRuntime, instance: *Instance, phase: Phase, args: i32, handler: i32) void {
        const previous = self.current;
        self.current = instance;
        defer self.current = previous;
        self.resetBudget(self.lua);
        self.limiter.strict = true;
        defer self.limiter.strict = false;
        const watching = self.beginLooking(instance);
        defer if (watching) |finder| finder.stop();
        const clock = self.timingClock();
        const started = clock.now();
        defer instance.frame_ns += elapsedSince(clock, started);
        self.lua.protectedCall(.{ .args = args, .results = 0, .msg_handler = handler }) catch {
            self.captureError(instance, phase);
            instance.failed = true;
        };
    }

    /// **`invoke` for a call that answers**: its results are left on the
    /// stack. False when it raised: that is recorded and the instance goes on,
    /// because what it was called with may be another machine's (an action of
    /// its player), and nobody else's script stops for that. Inside another
    /// script's call it spends that call's budget, so a loop of these ends.
    pub fn ask(self: *ScriptRuntime, instance: *Instance, phase: Phase, args: i32, results: i32, handler: i32) bool {
        const previous = self.current;
        self.current = instance;
        defer self.current = previous;
        // Between two frames, and no script is asking.
        const by_engine = previous == null;
        if (by_engine) self.resetBudget(self.lua);
        const strict = self.limiter.strict;
        self.limiter.strict = true;
        defer self.limiter.strict = strict;
        const watching = if (by_engine) self.beginLooking(instance) else null;
        defer if (watching) |finder| finder.stop();
        if (watching != null) self.watched_between = true;
        const clock = self.timingClock();
        const started = clock.now();
        defer {
            const took = elapsedSince(clock, started);
            if (by_engine) instance.between_ns += took else if (previous != instance) instance.frame_ns += took;
        }
        self.lua.protectedCall(.{ .args = args, .results = results, .msg_handler = handler }) catch {
            self.captureError(instance, phase);
            return false;
        };
        return true;
    }

    /// Unsay the events emitted since `pending` held `from` of them.
    pub fn dropPendingFrom(self: *ScriptRuntime, from: usize) void {
        while (self.pending.items.len > from) {
            const event = self.pending.pop().?;
            self.dropRef(event.payload_ref);
            self.allocator.free(event.name);
        }
    }

    /// Cancel every timer, coroutine and listener of the ids from `first` to
    /// before `past`: what one call started.
    pub fn cancelStarted(self: *ScriptRuntime, first: u32, past: u32) void {
        var id = first;
        while (id < past) : (id += 1) _ = self.cancelHandle(id);
    }

    // ─── Timers ─────────────────────────────────────────────────────────

    /// Register a timer for the running instance; returns its id.
    pub fn addTimer(self: *ScriptRuntime, owner: *Instance, fn_ref: i32, seconds: f32, interval: f32) !u32 {
        const id = self.next_id;
        self.next_id += 1;
        try self.timers.append(self.allocator, .{
            .id = id,
            .owner = owner,
            .fn_ref = fn_ref,
            .remaining = seconds,
            .interval = interval,
        });
        return id;
    }

    /// Cancel a timer, a coroutine or a listener by id (whichever has it).
    pub fn cancelHandle(self: *ScriptRuntime, id: u32) bool {
        for (self.timers.items) |*timer| {
            if (timer.id == id and !timer.cancelled) {
                timer.cancelled = true;
                self.dropRef(timer.fn_ref);
                timer.fn_ref = zlua.no_ref;
                return true;
            }
        }
        for (self.listeners.items) |*listener| {
            if (listener.id == id and !listener.cancelled) {
                listener.cancelled = true;
                self.dropRef(listener.fn_ref);
                listener.fn_ref = zlua.no_ref;
                return true;
            }
        }
        for (self.coroutines.items) |*routine| {
            if (routine.id == id and !routine.done) {
                routine.done = true;
                return true;
            }
        }
        return false;
    }

    fn tickTimers(self: *ScriptRuntime, dt: f32, running: Running) void {
        const count = self.timers.items.len;
        var index: usize = 0;
        // Timers registered by a callback land past `count` and start next frame.
        while (index < count) : (index += 1) {
            if (self.timers.items[index].cancelled) continue;
            if (!runs(self.timers.items[index].owner, running)) continue;
            if (self.timers.items[index].owner.failed) continue;
            // Nor a timer of one (it is cancelled with its owner next sync).
            if (!self.world.isAlive(self.timers.items[index].owner.entity)) continue;
            self.timers.items[index].remaining -= dt;
            var fired: u32 = 0;
            while (self.timers.items[index].remaining <= 0) {
                const timer = self.timers.items[index];
                if (timer.cancelled) break;
                self.fireTimer(timer);
                if (self.timers.items[index].cancelled) break;
                if (self.timers.items[index].interval <= 0) {
                    self.timers.items[index].cancelled = true;
                    self.dropRef(self.timers.items[index].fn_ref);
                    self.timers.items[index].fn_ref = zlua.no_ref;
                    break;
                }
                self.timers.items[index].remaining += self.timers.items[index].interval;
                fired += 1;
                if (fired >= self.options.max_catch_up) break;
            }
        }
    }

    fn fireTimer(self: *ScriptRuntime, timer: Timer) void {
        if (timer.owner.failed or timer.fn_ref == zlua.no_ref) return;
        const lua = self.lua;
        const base = lua.getTop();
        defer lua.setTop(base);
        lua.pushFunction(zlua.wrap(bindings.messageHandler));
        const handler = base + 1;
        self.pushRef(timer.fn_ref);
        self.invoke(timer.owner, .timer, 0, handler);
    }

    // ─── Coroutines ─────────────────────────────────────────────────────

    /// Register a coroutine (its thread is already on the Lua stack as a ref).
    pub fn addCoroutine(self: *ScriptRuntime, owner: *Instance, thread: *Lua, thread_ref: i32) !u32 {
        const id = self.next_id;
        self.next_id += 1;
        try self.coroutines.append(self.allocator, .{
            .id = id,
            .owner = owner,
            .thread_ref = thread_ref,
            .thread = thread,
        });
        return id;
    }

    /// The coroutine running on `thread`, for `zigame.wait`.
    pub fn coroutineWaiting(self: *ScriptRuntime, thread: *Lua, seconds: f32) bool {
        for (self.coroutines.items) |*routine| {
            if (routine.thread == thread and !routine.done) {
                routine.wait = seconds;
                return true;
            }
        }
        return false;
    }

    fn tickCoroutines(self: *ScriptRuntime, dt: f32, running: Running) void {
        const count = self.coroutines.items.len;
        var index: usize = 0;
        while (index < count) : (index += 1) {
            if (self.coroutines.items[index].done) continue;
            if (!runs(self.coroutines.items[index].owner, running)) continue;
            if (self.coroutines.items[index].owner.failed) {
                self.coroutines.items[index].done = true;
                continue;
            }
            if (self.coroutines.items[index].started) {
                self.coroutines.items[index].wait -= dt;
                if (self.coroutines.items[index].wait > 0) continue;
            }
            self.coroutines.items[index].wait = 0;
            self.coroutines.items[index].started = true;
            self.resumeCoroutine(index);
        }
    }

    fn resumeCoroutine(self: *ScriptRuntime, index: usize) void {
        const thread = self.coroutines.items[index].thread;
        const owner = self.coroutines.items[index].owner;
        const previous = self.current;
        self.current = owner;
        defer self.current = previous;
        self.resetBudget(thread);
        self.limiter.strict = true;
        defer self.limiter.strict = false;
        const watching = self.beginLooking(owner);
        defer if (watching) |finder| finder.stop();
        const clock = self.timingClock();
        const started = clock.now();
        defer owner.frame_ns += elapsedSince(clock, started);
        var results: i32 = 0;
        const status = thread.resumeThread(self.lua, 0, &results) catch {
            const message = thread.toString(-1) catch "error in coroutine";
            const base = self.lua.getTop();
            defer self.lua.setTop(base);
            self.lua.traceback(thread, message, 0);
            const combined = self.lua.toString(-1) catch message;
            self.record(owner.entity, owner.path, .event, combined);
            owner.failed = true;
            self.coroutines.items[index].done = true;
            return;
        };
        if (results > 0) thread.pop(results);
        if (status == .ok) self.coroutines.items[index].done = true;
    }

    // ─── Events ─────────────────────────────────────────────────────────

    /// Queue an event for delivery at the start of the next frame, and say so in the trace.
    pub fn queueEvent(self: *ScriptRuntime, name: []const u8, payload_ref: i32) !void {
        try self.queueUntraced(name, payload_ref);
        if (self.emit_hook) |hook| hook.call(hook.ctx, name);
    }

    /// `queueEvent` for what the trace has a row of its own about.
    pub fn queueUntraced(self: *ScriptRuntime, name: []const u8, payload_ref: i32) !void {
        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);
        try self.pending.append(self.allocator, .{ .name = name_copy, .payload_ref = payload_ref });
    }

    fn hearsGuess(self: *const ScriptRuntime, name: []const u8) bool {
        for (self.listeners.items) |listener| {
            if (listener.predicted and !listener.cancelled and std.mem.eql(u8, listener.name, name)) return true;
        }
        return false;
    }

    /// Queue one physics contact as a `"collision"` event, so a script that did
    /// `zigame.on("collision", …)` sees it on the next `update`. The host calls
    /// this between the physics step and `update`, so a contact and the reaction
    /// to it land in the same frame.
    ///
    /// The payload is `{ a, b, began, point, normal }`: `a` and `b` are entity
    /// handles, `began` is false when the contact ended, and an ended contact
    /// has no point or normal (both are zero — the contact is gone).
    pub fn queueCollision(self: *ScriptRuntime, event: CollisionEvent) void {
        // This push is engine-side, not inside a script's pcall, so it runs
        // against `options.memory_reserve_bytes` above the script memory cap
        // (`limits.MemoryLimiter`) — the same reserve `self` tables use.
        const base = self.lua.getTop();
        bindings.pushCollisionPayload(self, self.lua, event);
        const payload_ref = self.takeRef();
        self.queueEvent("collision", payload_ref) catch {
            self.dropRef(payload_ref);
            self.lua.setTop(base);
        };
    }

    /// Deliver a custom network message (`zigame.net.send` / `broadcast`) to
    /// `zigame.on("net_message", fn)` on the next script tick.
    pub fn queueNetMessage(self: *ScriptRuntime, from_slot: u8, peer: u8, topic: []const u8, data: []const u8) void {
        if (!self.hasListener("net_message")) return;
        const base = self.lua.getTop();
        bindings.pushNetMessagePayload(self.lua, from_slot, peer, topic, data);
        const payload_ref = self.takeRef();
        self.queueEvent("net_message", payload_ref) catch {
            self.dropRef(payload_ref);
            self.lua.setTop(base);
        };
    }

    /// Deliver a fighting event (`hit`, `block`, `throw`, `throw_tech`, `ko`,
    /// `round_start`, `round_end`, `match_end`, plus `fight_<kind>`) to Lua
    /// listeners with full attacker/defender/move/damage/counter_hit/position fields.
    pub fn queueFightEvent(
        self: *ScriptRuntime,
        stage: Entity,
        attacker: Entity,
        defender: Entity,
        event: core.fighting.match.Event,
        move_name: []const u8,
    ) void {
        const primary: []const u8 = switch (event.kind) {
            .hit => "hit",
            .block => "block",
            .throw => "throw",
            .tech => "throw_tech",
            .ko => "ko",
            .whiff => "whiff",
            .round_start => "round_start",
            .round_end => "round_end",
            .match_end => "match_end",
        };
        const prefixed: ?[]const u8 = switch (event.kind) {
            .hit => "fight_hit",
            .block => "fight_block",
            .throw => "fight_throw",
            .tech => "fight_tech",
            .ko => "fight_ko",
            else => null,
        };
        if (self.hasListener(primary)) {
            const base = self.lua.getTop();
            bindings.pushFightEventPayload(self, self.lua, stage, attacker, defender, event, move_name);
            const payload_ref = self.takeRef();
            self.queueEvent(primary, payload_ref) catch {
                self.dropRef(payload_ref);
                self.lua.setTop(base);
            };
        }
        if (prefixed) |alt| {
            if (self.hasListener(alt)) {
                const base = self.lua.getTop();
                bindings.pushFightEventPayload(self, self.lua, stage, attacker, defender, event, move_name);
                const payload_ref = self.takeRef();
                self.queueEvent(alt, payload_ref) catch {
                    self.dropRef(payload_ref);
                    self.lua.setTop(base);
                };
            }
        }
    }

    /// **The engine's own events reach Lua here.** The host hands every event
    /// the reactions drained (`components/event_bus.zig`) to this, and it
    /// becomes an ordinary `zigame.on` delivery on the next frame — so
    /// `zigame.on("collect", …)` and a `collect` reaction row are two doors
    /// onto one event, and a script never has to know which components exist.
    ///
    /// The payload is `{ source, other, value, event }`: entity handles for the
    /// two parties, the event's number, and its name; `predicted` with it for
    /// one only those that asked hear (`game_events.Event.predicted`).
    ///
    /// A game variable is heard as `variable`, whoever wrote it, with its name in `event`. One
    /// a pickup or a reaction row wrote is also heard under its own name, as it always was; one a
    /// script wrote is not, because a script may well emit an event of its own called `wave`
    /// beside writing the variable `wave`, and its listener must run once. A game of 1.0.0 hears
    /// the first of the two only (`Bus.hears_written`).
    pub fn queueGameEvent(self: *ScriptRuntime, event: *const game_events.Event) void {
        const hears = if (self.bus) |bus| bus.hears_written else true;
        if (event.kind == .variable and hears) {
            const kind_name = event.kind.eventName();
            // Untraced: the change has a `variable_changed` row.
            self.queueGameEventAs(kind_name, event, queueUntraced);
            if (event.written or std.mem.eql(u8, event.name(), kind_name)) return;
        }
        self.queueGameEventAs(event.topic(), event, queueEvent);
    }

    fn queueGameEventAs(self: *ScriptRuntime, topic: []const u8, event: *const game_events.Event, comptime queue: anytype) void {
        // Nobody listening, nothing to build. A `Trigger` with something inside
        // it emits `stay` every frame, and a payload table per frame for an
        // event no script asked for is a waste the common case should not pay.
        if (!(if (event.predicted) self.hearsGuess(topic) else self.hasListener(topic))) return;
        // Engine-side, outside any script's pcall: it spends the reserve above
        // the script memory cap, exactly like `queueCollision`.
        const base = self.lua.getTop();
        bindings.pushGameEventPayload(self, self.lua, event);
        const payload_ref = self.takeRef();
        queue(self, topic, payload_ref) catch {
            self.dropRef(payload_ref);
            self.lua.setTop(base);
            return;
        };
        self.pending.items[self.pending.items.len - 1].predicted = event.predicted;
    }

    /// Deliver an `"animation_event"` (`{ entity, name, state }`, and `layer`
    /// when the state is an `AnimationLayers` layer's) to Lua listeners: an
    /// event of an animation state machine whose time has come.
    pub fn queueAnimationEvent(self: *ScriptRuntime, entity: Entity, name: []const u8, state: []const u8, layer: ?[]const u8) void {
        if (!self.hasListener("animation_event")) return;
        const base = self.lua.getTop();
        self.lua.createTable(0, 4);
        bindings.pushEntityHandle(self, self.lua, entity);
        self.lua.setField(-2, "entity");
        _ = self.lua.pushString(name);
        self.lua.setField(-2, "name");
        _ = self.lua.pushString(state);
        self.lua.setField(-2, "state");
        if (layer) |layer_name| {
            _ = self.lua.pushString(layer_name);
            self.lua.setField(-2, "layer");
        }
        const payload_ref = self.takeRef();
        self.queueEvent("animation_event", payload_ref) catch {
            self.dropRef(payload_ref);
            self.lua.setTop(base);
        };
    }

    /// Deliver an `"animation_finished"` event (`{ entity, clip }`, and `layer`,
    /// its name, when the clip was an `AnimationLayers` layer's) to Lua listeners.
    pub fn queueAnimationFinished(self: *ScriptRuntime, entity: Entity, clip: []const u8, layer: ?[]const u8) void {
        if (!self.hasListener("animation_finished")) return;
        const base = self.lua.getTop();
        self.lua.createTable(0, 3);
        bindings.pushEntityHandle(self, self.lua, entity);
        self.lua.setField(-2, "entity");
        _ = self.lua.pushString(clip);
        self.lua.setField(-2, "clip");
        if (layer) |name| {
            _ = self.lua.pushString(name);
            self.lua.setField(-2, "layer");
        }
        const payload_ref = self.takeRef();
        self.queueEvent("animation_finished", payload_ref) catch {
            self.dropRef(payload_ref);
            self.lua.setTop(base);
        };
    }

    /// Deliver a `"screen_shown"` or `"screen_hidden"` event (`{ screen }`) to Lua listeners.
    pub fn queueScreenEvent(self: *ScriptRuntime, event_name: []const u8, screen_name: []const u8) void {
        if (!self.hasListener(event_name)) return;
        const base = self.lua.getTop();
        self.lua.createTable(0, 1);
        _ = self.lua.pushString(screen_name);
        self.lua.setField(-2, "screen");
        const payload_ref = self.takeRef();
        self.queueEvent(event_name, payload_ref) catch {
            self.dropRef(payload_ref);
            self.lua.setTop(base);
        };
    }

    /// Deliver what happened on a screen (`ui_click`, `ui_select`…: `{ screen,
    /// widget, row, item }`) to Lua listeners.
    pub fn queueUiEvent(self: *ScriptRuntime, happening: *const ui_bindings.Happening) void {
        if (!self.hasListener(happening.event)) return;
        const base = self.lua.getTop();
        ui_bindings.pushHappening(self.lua, happening);
        const payload_ref = self.takeRef();
        self.queueEvent(happening.event, payload_ref) catch {
            self.dropRef(payload_ref);
            self.lua.setTop(base);
        };
    }

    /// Keep the function a script gave with a question (`zigame.ui.ask`) until it is
    /// answered: a listener that is told once, under a name no script can give, so a
    /// rollback, a reload and `zigame.cancel` treat it like any other. Its handle's id.
    pub fn addAnswer(self: *ScriptRuntime, owner: *Instance, fn_ref: i32) !u32 {
        var buffer: [answer_prefix.len + 10]u8 = undefined;
        return self.addListener(owner, std.fmt.bufPrint(&buffer, answer_prefix ++ "{d}", .{self.next_id}) catch unreachable, fn_ref);
    }

    /// Whether the script behind that function still waits for the answer.
    pub fn waitsForAnswer(self: *const ScriptRuntime, id: u32) bool {
        return self.listenerOf(id) != null;
    }

    /// Whether both functions are of one script on one entity.
    pub fn haveOneOwner(self: *const ScriptRuntime, id: u32, other: u32) bool {
        const first = self.listenerOf(id) orelse return false;
        const second = self.listenerOf(other) orelse return false;
        return first.owner == second.owner;
    }

    fn listenerOf(self: *const ScriptRuntime, id: u32) ?*const Listener {
        for (self.listeners.items) |*listener| if (listener.id == id) return if (listener.cancelled) null else listener;
        return null;
    }

    /// Call that function with the answer at the start of the next frame, and let it go.
    pub fn queueAnswer(self: *ScriptRuntime, id: u32, is_yes: bool) void {
        const listener = self.listenerOf(id) orelse return;
        const name = self.allocator.dupe(u8, listener.name) catch return;
        self.lua.pushBoolean(is_yes);
        const payload_ref = self.takeRef();
        self.pending.append(self.allocator, .{ .name = name, .payload_ref = payload_ref }) catch {
            self.dropRef(payload_ref);
            self.allocator.free(name);
        };
    }

    /// Deliver a `"crowd_death"` event (`{ crowd, unit, x, y, z, more }`) to Lua listeners.
    pub fn queueCrowdDeath(self: *ScriptRuntime, crowd_entity: Entity, unit_id: u32, pos_x: f32, pos_y: f32, pos_z: f32, more: u32) void {
        if (!self.hasListener("crowd_death")) return;
        const base = self.lua.getTop();
        self.lua.createTable(0, 6);
        bindings.pushEntityHandle(self, self.lua, crowd_entity);
        self.lua.setField(-2, "crowd");
        self.lua.pushInteger(@intCast(unit_id));
        self.lua.setField(-2, "unit");
        self.lua.pushNumber(pos_x);
        self.lua.setField(-2, "x");
        self.lua.pushNumber(pos_y);
        self.lua.setField(-2, "y");
        self.lua.pushNumber(pos_z);
        self.lua.setField(-2, "z");
        self.lua.pushInteger(@intCast(more));
        self.lua.setField(-2, "more");
        const payload_ref = self.takeRef();
        self.queueEvent("crowd_death", payload_ref) catch {
            self.dropRef(payload_ref);
            self.lua.setTop(base);
        };
    }

    /// Whether any instance subscribed to this event name.
    pub fn hasListener(self: *const ScriptRuntime, name: []const u8) bool {
        for (self.listeners.items) |listener| {
            if (std.mem.eql(u8, listener.name, name)) return true;
        }
        return false;
    }

    /// Subscribe the running instance to `name`; returns the handle id.
    pub fn addListener(self: *ScriptRuntime, owner: *Instance, name: []const u8, fn_ref: i32) !u32 {
        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);
        const id = self.next_id;
        self.next_id += 1;
        try self.listeners.append(self.allocator, .{
            .id = id,
            .owner = owner,
            .name = name_copy,
            .fn_ref = fn_ref,
        });
        return id;
    }

    fn deliverEvents(self: *ScriptRuntime) void {
        if (self.pending.items.len == 0) return;
        // Swap so listeners that emit during delivery queue for the next frame.
        std.mem.swap(std.ArrayList(QueuedEvent), &self.pending, &self.delivering);
        for (self.delivering.items) |event| {
            const count = self.listeners.items.len;
            var index: usize = 0;
            while (index < count) : (index += 1) {
                const listener = self.listeners.items[index];
                if (listener.cancelled or listener.owner.failed) continue;
                if (event.predicted and !listener.predicted) continue;
                if (!std.mem.eql(u8, listener.name, event.name)) continue;
                self.fireListener(listener, event);
                if (std.mem.startsWith(u8, listener.name, answer_prefix)) _ = self.cancelHandle(listener.id);
            }
            self.dropRef(event.payload_ref);
            self.allocator.free(event.name);
        }
        self.delivering.clearRetainingCapacity();
    }

    fn fireListener(self: *ScriptRuntime, listener: Listener, event: QueuedEvent) void {
        const lua = self.lua;
        const base = lua.getTop();
        defer lua.setTop(base);
        lua.pushFunction(zlua.wrap(bindings.messageHandler));
        const handler = base + 1;
        self.pushRef(listener.fn_ref);
        if (event.payload_ref == zlua.no_ref) lua.pushNil() else self.pushRef(event.payload_ref);
        self.invoke(listener.owner, .event, 1, handler);
    }

    /// **A saved game is back** (`ops/save_ops.zig`): whoever asked with
    /// `zigame.save.on_load` hears what `text`, the save, said, now that every
    /// `self.state` holds it. `moved` is the ids the load changed.
    pub fn saveLoaded(self: *ScriptRuntime, text: []const u8, moved: []const core.save.format.EntityMapping) void {
        self.dropLoaded();
        self.loaded = save_loaded.Loaded.init(self.allocator, text, moved) catch {
            log.err("out of memory telling the scripts about a loaded save", .{});
            return;
        };
        self.tellLoaded(null);
    }

    /// Tell the listeners of `only`, or of every script, about the save.
    fn tellLoaded(self: *ScriptRuntime, only: ?*const Instance) void {
        if (self.loaded == null) return;
        const count = self.listeners.items.len;
        for (0..count) |index| {
            const listener = self.listeners.items[index];
            if (listener.cancelled or listener.owner.failed) continue;
            if (only) |instance| if (listener.owner != instance) continue;
            if (!std.mem.eql(u8, listener.name, save_loaded.event)) continue;
            const table = self.loaded.?.table(self) orelse return;
            self.fireListener(listener, .{ .name = listener.name, .payload_ref = table });
        }
    }

    fn dropLoaded(self: *ScriptRuntime) void {
        if (self.loaded) |*loaded| loaded.deinit(self);
        self.loaded = null;
    }

    // ─── Bookkeeping ────────────────────────────────────────────────────

    /// Cancel everything an instance registered (used on teardown and reload).
    fn cancelOwnedBy(self: *ScriptRuntime, instance: *Instance) void {
        for (self.timers.items) |*timer| {
            if (timer.owner != instance or timer.cancelled) continue;
            timer.cancelled = true;
            self.dropRef(timer.fn_ref);
            timer.fn_ref = zlua.no_ref;
        }
        for (self.listeners.items) |*listener| {
            if (listener.owner != instance or listener.cancelled) continue;
            listener.cancelled = true;
            self.dropRef(listener.fn_ref);
            listener.fn_ref = zlua.no_ref;
        }
        for (self.coroutines.items) |*routine| {
            if (routine.owner != instance or routine.done) continue;
            routine.done = true;
        }
        self.compact();
    }

    /// Drop cancelled timers/listeners and finished coroutines. Only ever
    /// called outside the iteration loops, so indices there stay valid.
    fn compact(self: *ScriptRuntime) void {
        var index: usize = 0;
        while (index < self.timers.items.len) {
            if (self.timers.items[index].cancelled) {
                const timer = self.timers.orderedRemove(index);
                self.dropRef(timer.fn_ref);
            } else index += 1;
        }
        index = 0;
        while (index < self.listeners.items.len) {
            if (self.listeners.items[index].cancelled) {
                const listener = self.listeners.orderedRemove(index);
                self.dropRef(listener.fn_ref);
                self.allocator.free(listener.name);
            } else index += 1;
        }
        index = 0;
        while (index < self.coroutines.items.len) {
            if (self.coroutines.items[index].done) {
                const routine = self.coroutines.orderedRemove(index);
                self.dropRef(routine.thread_ref);
            } else index += 1;
        }
    }

    fn dropAllTimers(self: *ScriptRuntime) void {
        for (self.timers.items) |timer| self.dropRef(timer.fn_ref);
        self.timers.clearRetainingCapacity();
    }

    fn dropAllListeners(self: *ScriptRuntime) void {
        for (self.listeners.items) |listener| {
            self.dropRef(listener.fn_ref);
            self.allocator.free(listener.name);
        }
        self.listeners.clearRetainingCapacity();
    }

    fn dropAllCoroutines(self: *ScriptRuntime) void {
        for (self.coroutines.items) |routine| self.dropRef(routine.thread_ref);
        self.coroutines.clearRetainingCapacity();
    }

    /// Forget the events queued after the first `kept`: a chunk that failed
    /// emitted them (`ops/lua_take_back.zig`).
    pub fn dropEventsFrom(self: *ScriptRuntime, kept: usize) void {
        if (kept >= self.pending.items.len) return;
        for (self.pending.items[kept..]) |event| {
            self.dropRef(event.payload_ref);
            self.allocator.free(event.name);
        }
        self.pending.shrinkRetainingCapacity(kept);
    }

    fn dropQueuedEvents(self: *ScriptRuntime) void {
        self.dropEventsFrom(0);
        for (self.delivering.items) |event| {
            self.dropRef(event.payload_ref);
            self.allocator.free(event.name);
        }
        self.delivering.clearRetainingCapacity();
    }

    // ─── Lua registry helpers ───────────────────────────────────────────

    /// Push the value behind a registry ref (nil for `no_ref`).
    pub fn pushRef(self: *ScriptRuntime, ref: i32) void {
        if (ref == zlua.no_ref) {
            self.lua.pushNil();
            return;
        }
        _ = self.lua.getIndexRaw(zlua.registry_index, ref);
    }

    /// Pop the value on top of the stack into a new registry ref.
    pub fn takeRef(self: *ScriptRuntime) i32 {
        return self.lua.ref(zlua.registry_index);
    }

    /// Release a registry ref (no-op for `no_ref`).
    pub fn dropRef(self: *ScriptRuntime, ref: i32) void {
        if (ref == zlua.no_ref) return;
        self.lua.unref(zlua.registry_index, ref);
    }

    // ─── Persisted Lua `self.state` JSON save/load ──────────────────────

    /// Serialize `self.state` of every live script on an active `Persist` entity
    /// into a deterministic JSON object (`{"<id>": {...}}`), or `null` if none
    /// have any non-empty state entries. Caller frees.
    ///
    /// `error.StateNotSaveable` when a state holds itself or is larger than a
    /// save may be; `state_refusal` says which, for the script that asked.
    pub fn exportPersistStatesJson(self: *ScriptRuntime, allocator: Allocator) error{ OutOfMemory, StateNotSaveable }!?[]u8 {
        self.state_refusal = .none;
        var persisted: std.ArrayList(*Instance) = .empty;
        defer persisted.deinit(allocator);
        for (self.instances.items) |instance| {
            const mark = self.world.getComponent(instance.entity, core.components.Persist) orelse continue;
            if (!mark.active) continue;
            try persisted.append(allocator, instance);
        }
        if (persisted.items.len == 0) return null;
        std.mem.sort(*Instance, persisted.items, {}, struct {
            fn less(_: void, a: *Instance, b: *Instance) bool {
                return a.entity < b.entity;
            }
        }.less);

        const lua = self.lua;
        const base = lua.getTop();
        defer lua.setTop(base);

        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var jws: std.json.Stringify = .{ .writer = &out.writer };
        jws.beginObject() catch return error.OutOfMemory;
        var writer: StateWriter = .{ .allocator = allocator, .lua = lua, .jws = &jws, .out = &out };
        var written: usize = 0;
        for (persisted.items) |instance| {
            self.pushRef(instance.self_ref);
            defer lua.pop(1);
            if (lua.typeOf(-1) != .table) continue;
            _ = lua.getField(-1, "state");
            defer lua.pop(1);
            if (lua.typeOf(-1) != .table) continue;
            // Skip completely empty state tables so saves without Lua state stay unchanged.
            lua.pushNil();
            if (!lua.next(-2)) continue;
            lua.pop(2);

            var key_buf: [24]u8 = undefined;
            const key = std.fmt.bufPrint(&key_buf, "{d}", .{instance.entity}) catch continue;
            jws.objectField(key) catch return error.OutOfMemory;
            writeLuaTableJson(&writer, lua.getTop(), 0) catch |err| switch (err) {
                error.StateCycle => {
                    self.state_refusal = .cycle;
                    return error.StateNotSaveable;
                },
                error.StateTooLarge => {
                    self.state_refusal = .too_large;
                    return error.StateNotSaveable;
                },
                error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
            };
            written += 1;
        }
        jws.endObject() catch return error.OutOfMemory;
        if (written == 0) return null;
        return try out.toOwnedSlice();
    }

    /// Restore `self.state` tables from `json_text` (saved by `exportPersistStatesJson`),
    /// resolving saved entity IDs through `mappings`.
    pub fn importPersistStatesJson(
        self: *ScriptRuntime,
        allocator: Allocator,
        json_text: []const u8,
        mappings: []const core.save.format.EntityMapping,
    ) void {
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, json_text, .{}) catch return;
        defer parsed.deinit();
        const root = switch (parsed.value) {
            .object => |map| map,
            else => return,
        };
        const lua = self.lua;
        const base = lua.getTop();
        defer lua.setTop(base);

        var iter = root.iterator();
        while (iter.next()) |entry| {
            const saved_id = std.fmt.parseInt(Entity, entry.key_ptr.*, 10) catch continue;
            var live_id: Entity = saved_id;
            for (mappings) |pair| {
                if (pair.saved == saved_id) {
                    live_id = pair.live;
                    break;
                }
            }
            const obj = switch (entry.value_ptr.*) {
                .object => |m| m,
                else => continue,
            };
            const instance = self.findInstance(live_id) orelse continue;
            self.pushRef(instance.self_ref);
            defer lua.pop(1);
            if (lua.typeOf(-1) != .table) continue;
            _ = lua.getField(-1, "state");
            if (lua.typeOf(-1) != .table) {
                lua.pop(1);
                lua.newTable();
                lua.pushValue(-1);
                lua.setField(-3, "state");
            }
            defer lua.pop(1);
            const state_idx = lua.getTop();
            // Clear existing keys in-place so any closure referencing `self.state` sees the restore.
            clearLuaTable(lua, state_idx);
            var obj_iter = obj.iterator();
            while (obj_iter.next()) |kv| {
                pushJsonValue(lua, kv.value_ptr.*, 0);
                _ = lua.pushString(kv.key_ptr.*);
                lua.insert(-2);
                lua.setTable(state_idx);
            }
        }
    }

    fn findInstance(self: *ScriptRuntime, entity: Entity) ?*Instance {
        for (self.instances.items) |instance| {
            if (instance.entity == entity) return instance;
        }
        return null;
    }
};

fn clearLuaTable(lua: *Lua, table_idx: i32) void {
    const abs = lua.absIndex(table_idx);
    lua.pushNil();
    while (lua.next(abs)) {
        lua.pop(1); // drop value, keep key
        lua.pushValue(-1); // duplicate key for setTable
        lua.pushNil();
        lua.setTable(abs);
    }
}

/// How deep a saved `self.state` comes back; a deeper table comes back nil.
pub const state_load_depth = 16;

/// `value` on top of `lua`'s stack, as the table or the value it is in Lua.
pub fn pushJsonValue(lua: *Lua, value: std.json.Value, depth: u32) void {
    if (depth >= state_load_depth) {
        lua.pushNil();
        return;
    }
    switch (value) {
        .null => lua.pushNil(),
        .bool => |b| lua.pushBoolean(b),
        .integer => |n| lua.pushInteger(n),
        .float => |n| lua.pushNumber(n),
        .number_string => |s| lua.pushNumber(std.fmt.parseFloat(f64, s) catch 0),
        .string => |s| _ = lua.pushString(s),
        .array => |arr| {
            lua.createTable(@intCast(arr.items.len), 0);
            for (arr.items, 1..) |elem, idx| {
                pushJsonValue(lua, elem, depth + 1);
                lua.setIndexRaw(-2, @intCast(idx));
            }
        },
        .object => |obj| {
            lua.createTable(0, @intCast(obj.count()));
            var iter = obj.iterator();
            while (iter.next()) |kv| {
                _ = lua.pushString(kv.key_ptr.*);
                pushJsonValue(lua, kv.value_ptr.*, depth + 1);
                lua.setTable(-3);
            }
        },
    }
}

const LuaJsonError = error{ OutOfMemory, StateCycle, StateTooLarge } || std.json.Stringify.Error;

/// How deep `self.state` nests in a save; a deeper table is written as `{}`.
const state_max_depth: u32 = 16;
/// Table entries one save looks at, over every script's state. A table kept
/// under several keys is written once per key, so `t = {a = t, b = t, …}` a
/// few levels deep is millions of rows from three lines of Lua; this and the
/// save file's own cap (`save.format.max_plain_bytes`) end it.
const state_max_steps: usize = 1 << 22;

/// Why `exportPersistStatesJson` refused the scripts' state, or the slot was
/// not written over, for `zigame.save.write` to hand back
/// (docs/SCRIPTING.md -> "Saving the game").
pub const StateRefusal = union(enum) {
    none,
    cycle,
    too_large,
    newer_save,
    save_over: core.save.format.Over,
    disk_full,
    held,
    not_written,

    pub fn describe(self: StateRefusal) ?[]const u8 {
        return switch (self) {
            .none => null,
            .cycle => "self.state holds itself (a table in it leads back to one around it); a save keeps plain data",
            .too_large => std.fmt.comptimePrint(
                "self.state is larger than a save holds ({d} MiB)",
                .{core.save.format.max_plain_bytes / (1024 * 1024)},
            ),
            .newer_save => "a newer version wrote the save in this slot, and it is left as it is",
            .save_over => |how| how.describe(),
            .disk_full => "the disk is full; the save before is as it was",
            .held => "another program has the save open; it is as it was",
            .not_written => "the save could not be written; the one before is as it was",
        };
    }
};

/// One save's walk over `self.state` tables: the tables on the way down (a
/// table met again among them is a cycle) and the work done so far.
const StateWriter = struct {
    allocator: Allocator,
    lua: *Lua,
    jws: *std.json.Stringify,
    out: *std.Io.Writer.Allocating,
    path: [state_max_depth]?*const anyopaque = @splat(null),
    steps: usize = 0,

    fn step(self: *StateWriter) LuaJsonError!void {
        self.steps += 1;
        if (self.steps > state_max_steps or self.out.written().len > core.save.format.max_plain_bytes) return error.StateTooLarge;
    }
};

fn writeLuaTableJson(writer: *StateWriter, table_idx: i32, depth: u32) LuaJsonError!void {
    const allocator = writer.allocator;
    const lua = writer.lua;
    const jws = writer.jws;
    if (depth >= state_max_depth) {
        try jws.beginObject();
        try jws.endObject();
        return;
    }
    const abs = lua.absIndex(table_idx);
    const here = lua.toPointer(abs);
    for (writer.path[0..depth]) |outer| {
        if (outer != null and outer == here) return error.StateCycle;
    }
    writer.path[depth] = here;
    // Check if pure 1..N array (contiguous integer keys only).
    var count: usize = 0;
    var max_int: i64 = 0;
    var all_pos_int = true;
    lua.pushNil();
    while (lua.next(abs)) {
        try writer.step();
        lua.pop(1); // value
        if (lua.typeOf(-1) == .number and lua.isInteger(-1)) {
            const key_num = lua.toInteger(-1) catch 0;
            if (key_num >= 1) {
                if (key_num > max_int) max_int = key_num;
                count += 1;
                continue;
            }
        }
        all_pos_int = false;
    }

    if (all_pos_int and count > 0 and max_int == @as(i64, @intCast(count))) {
        try jws.beginArray();
        var i: i64 = 1;
        while (i <= max_int) : (i += 1) {
            _ = lua.getIndexRaw(abs, i);
            defer lua.pop(1);
            try writeLuaValueJson(writer, lua.getTop(), depth + 1);
        }
        try jws.endArray();
        return;
    }

    // Collect string keys and sort lexicographically for deterministic output.
    var keys: std.ArrayList([]u8) = .empty;
    defer {
        for (keys.items) |k| allocator.free(k);
        keys.deinit(allocator);
    }
    lua.pushNil();
    while (lua.next(abs)) {
        try writer.step();
        const val_type = lua.typeOf(-1);
        lua.pop(1);
        if (lua.typeOf(-1) != .string) continue;
        if (val_type != .boolean and val_type != .number and val_type != .string and val_type != .table) continue;
        const text = lua.toString(-1) catch continue;
        try keys.append(allocator, try allocator.dupe(u8, text));
    }
    std.mem.sort([]u8, keys.items, {}, struct {
        fn less(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);

    try jws.beginObject();
    for (keys.items) |k| {
        _ = lua.pushString(k);
        _ = lua.getTable(abs);
        defer lua.pop(1);
        try jws.objectField(k);
        try writeLuaValueJson(writer, lua.getTop(), depth + 1);
    }
    try jws.endObject();
}

fn writeLuaValueJson(writer: *StateWriter, idx: i32, depth: u32) LuaJsonError!void {
    const lua = writer.lua;
    const jws = writer.jws;
    try writer.step();
    switch (lua.typeOf(idx)) {
        .boolean => try jws.write(lua.toBoolean(idx)),
        .number => {
            if (lua.isInteger(idx)) {
                try jws.write(lua.toInteger(idx) catch 0);
            } else {
                const n = lua.toNumber(idx) catch 0;
                if (std.math.isFinite(n)) try jws.write(n) else try jws.write(null);
            }
        },
        .string => {
            try jws.write(lua.toString(idx) catch "");
            try writer.step();
        },
        .table => try writeLuaTableJson(writer, idx, depth),
        else => try jws.write(null),
    }
}

/// The instruction-count hook: every `hook_interval` VM instructions it adds to
/// the running call's budget and aborts the call once it is past the limit.
///
/// **Over budget stays over** until the next call into Lua (`resetBudget`):
/// the count is not reset here, and the hook is re-armed to run on EVERY
/// instruction. It used to reset first, so a `pcall` that caught the error
/// went on with a fresh budget — `while true do pcall(f) end` ran forever and
/// held the frame loop. Now a caught error buys only the
/// next instruction, and the first one outside every `pcall` ends the call.
fn instructionHook(lua: *Lua, event: zlua.Event, info: *zlua.DebugInfo) void {
    const self = ScriptRuntime.fromState(lua);
    if (event != .count) return noteLine(self, lua, event, info);
    // The count THIS thread's hook runs at (a coroutine keeps its own).
    const step: u64 = @intCast(@max(1, lua.getHookCount()));
    // A coroutine that a script makes while its lines are looked at takes the
    // hook of that moment with it, and nobody else ever sets it back: it went
    // on noting every line, ten times slower, until it ended. Only here:
    // setting a hook starts its count again, and here it has just started.
    if (lua.getHookMask().line and self.lookingAt(self.current) == null) lua.setHook(zlua.wrap(instructionHook), .{ .count = true }, lua.getHookCount());
    self.instructions += step;
    self.instructions_total += step;
    if (self.instructions <= self.options.instruction_limit) return;
    lua.setHook(zlua.wrap(instructionHook), .{ .count = true }, 1);
    var buffer: [128]u8 = undefined;
    const text: [:0]const u8 = std.mem.printSentinel(
        &buffer,
        "script exceeded {d} instructions in one tick",
        .{self.options.instruction_limit},
        0,
    ) catch "script exceeded its instruction budget in one tick";
    lua.raiseErrorStr("%s", .{text.ptr});
}

/// A line, a call or a return, for the line finder: only it asks for them.
fn noteLine(self: *ScriptRuntime, lua: *Lua, event: zlua.Event, info: *zlua.DebugInfo) void {
    const finder = self.lookingAt(self.current) orelse return;
    switch (event) {
        .line => {
            const line = info.current_line orelse return;
            lua.getInfo(.{ .S = true }, info);
            finder.line(info.source, @intCast(@max(line, 0)));
        },
        .call => finder.call(),
        .ret => finder.ret(),
        // It takes its caller's place: that one never comes back.
        .tail_call, .count => {},
    }
}

/// Nanoseconds on `clock` since `started`; 0 if the clock stepped back.
fn elapsedSince(clock: bench.Clock, started: i96) u64 {
    const delta = clock.now() - started;
    if (delta <= 0) return 0;
    return @intCast(@min(delta, std.math.maxInt(u64)));
}

/// Join `dir` and `rel`, rejecting anything that climbs out of the project.
pub fn resolve(allocator: Allocator, dir: []const u8, rel: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, dir);
    var parts = std.mem.tokenizeAny(u8, rel, "/\\");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) return error.PathEscapesProject;
        try out.append(allocator, std.fs.path.sep);
        try out.appendSlice(allocator, part);
    }
    return out.toOwnedSlice(allocator);
}

/// Whether two script paths name the same file: separators are equivalent, and
/// an absolute path from the file watcher matches the project-relative one it
/// ends with.
pub fn pathMatches(left: []const u8, right: []const u8) bool {
    if (eqlPath(left, right)) return true;
    return endsWithPath(left, right) or endsWithPath(right, left);
}

fn eqlPath(left: []const u8, right: []const u8) bool {
    if (left.len != right.len) return false;
    for (left, right) |left_byte, right_byte| {
        if (!sameByte(left_byte, right_byte)) return false;
    }
    return true;
}

fn endsWithPath(long: []const u8, short: []const u8) bool {
    if (short.len == 0 or short.len >= long.len) return false;
    if (!isSeparator(long[long.len - short.len - 1])) return false;
    return eqlPath(long[long.len - short.len ..], short);
}

fn isSeparator(byte: u8) bool {
    return byte == '/' or byte == '\\';
}

fn sameByte(left: u8, right: u8) bool {
    if (left == right) return true;
    return isSeparator(left) and isSeparator(right);
}

test {
    _ = @import("runtime_tests.zig");
    _ = @import("script_cost_tests.zig");
}
