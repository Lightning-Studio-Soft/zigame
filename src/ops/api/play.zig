//! The ops contract's types for playing and play-testing: the play state, time controls, logs,
//! injected input and rumble, state and events, pixel probes, play tests, bench and perf, snapshots
//! and replays, the console's eval and the agent's Lua.
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every public name here:
//! callers say `api.<Name>`.
const std = @import("std");
const api = @import("../api.zig");
const TextureUse = @import("../../harness/perf.zig").TextureUse;

const EffectCosts = @import("../../effects/budget.zig").Costs;
const Entity = api.Entity;
const Error = api.Error;
const CameraChoice = api.CameraChoice;
const CameraPose = api.CameraPose;
const CheckpointKind = api.CheckpointKind;

/// The most frames one MCP `step` call may advance (ten minutes of game time):
/// it runs on the owner thread, and the editor's frame loop — Esc included —
/// waits for it. Call again to go further.
pub const max_step_frames: u32 = 36_000;

/// The furthest frame one MCP `replay` call may run to (an hour of game time).
pub const max_replay_frames: u64 = 216_000;

pub const PlayState = enum { stopped, playing, paused };

// ─── Time controls (docs/TESTING.md → "Time controls") ─────────────────

/// The slowest slow motion `set_time_controls` takes: one simulated second
/// every twenty real ones.
pub const min_time_scale: f32 = 0.05;

/// The fastest fast-forward: eight simulated seconds per real one.
pub const max_time_scale: f32 = 8;

/// `set_time_controls`: every field optional, null leaves it as it is.
///
/// **The scale never changes the size of a step.** Slow motion and
/// fast-forward decide how many fixed 1/60 s steps a real second holds, so a
/// run at 0.25x and a run at 1x reach the same state digest after the same
/// number of frames, and a `.replay` recorded in slow motion replays exactly.
pub const TimeControlsRequest = struct {
    /// Simulated seconds per real second while playing: 0.25 is quarter
    /// speed, 4 is four times as fast, 1 is real time. Between
    /// `min_time_scale` and `max_time_scale`.
    scale: ?f32 = null,
    /// Pause on the frame a script fails or a value goes non-finite, and
    /// select the entity it happened on.
    pause_on_error: ?bool = null,
};

/// What made the session pause itself (`pause_on_error`).
pub const ErrorPauseKind = enum { script_error, nan_guard };

/// The session paused itself on an error. Present in `get_state` while the
/// session is paused BECAUSE of it; the next Play, a Stop or a scene load
/// clears it.
pub const ErrorPause = struct {
    kind: ErrorPauseKind,
    /// The frame the error's trace row carries.
    frame: u64,
    /// The entity it happened on, or null when the error names none.
    entity: ?Entity,
};

/// `play_from_here`: the view the game's camera starts from. `bookmark` wins,
/// then `pose`, then the editor camera the host reported
/// (`Session.host_view`).
pub const PlayFromHereRequest = struct {
    /// A saved camera view: its slot (`"2"`) or its name.
    bookmark: ?[]const u8 = null,
    /// An explicit view.
    pose: ?CameraPose = null,
};

pub const LogLine = struct {
    level: []const u8,
    scope: []const u8,
    text: []const u8,
    /// The line's place in the log, counting from the process's first: the
    /// `logs` tool's `since` answers only the lines after one.
    seq: u64 = 0,
};

// ─── The harness (docs/TESTING.md) ───────────────────────────────────────────
//
// Seven capabilities the developer, CI and the hosted agent all reach the same
// way: put input in, step, then look at what happened by NUMBERS — the state
// digest, the event trace, pixel statistics — rather than by eye. The recipe
// the agent is told to follow is `inject_input` → `step` → `events` /
// `get_state` / `probe_pixels` → `screenshot`.

/// What `inject_input` puts into the game.
pub const InputKind = enum {
    /// A raw key by its SDL name ("Space", "A", "Left Shift").
    key,
    /// A named action from the input map ("jump", "right").
    action,
    /// The pointer position, in preview pixels.
    mouse_move,
    /// A mouse button ("Mouse1"/"left"/"1").
    mouse_button,
    /// A named analogue axis held at `value`.
    gamepad_axis,
    /// A gamepad button by name, treated like a key.
    gamepad_button,
    /// A named action itself, whatever its buttons, its trigger and its
    /// contexts.
    action_state,
    /// A named axis action held at `value`, the same way.
    action_axis,
    /// What is typed into the text field that has the keyboard: `name` is the text.
    text,
};

/// How long an injection lasts.
pub const InputPhase = enum {
    /// Down for `frames` frames, then released automatically.
    press,
    /// Down until something releases it.
    hold,
    /// Up now.
    release,
};

/// **A controller rumble** (docs/PROJECT_FORMAT.md -> "Input map" -> "Rumble").
/// Output only: nothing the game reads depends on it, so it never moves a
/// digest. Every request is a `rumble` row in the event trace, pad or no pad.
pub const RumbleRequest = struct {
    /// The heavy, low-frequency motor: 0 … 1.
    low: f32 = 0.5,
    /// The light, high-frequency motor: 0 … 1.
    high: f32 = 0.5,
    /// How long, in seconds: 0 … 10. 0 stops a rumble.
    seconds: f32 = 0.25,
    /// Which controller, by its number (`controllers`); null is a player's.
    pad: ?u8 = null,
    /// Whose controllers, when `pad` does not say; null is player 1 (all of
    /// them in a one-player game).
    player: ?u8 = null,
    /// The small motors in the triggers, 0 … 1, on a controller that has them.
    left: f32 = 0,
    right: f32 = 0,
    /// A pattern by its name (`runtime/rumble_patterns.zig`, or one of
    /// `input.rumbles`), in place of the numbers above; empty is none.
    pattern: []const u8 = "",
    /// How much of the pattern: 0 … 1.
    strength: f32 = 1,
};

/// `controllers`: which controller drives which of the people at this machine
/// (docs/PROJECT_FORMAT.md -> "Gamepads"). With `controller` and `player` it
/// moves one first; `player` 0 is nobody. `join` puts the join screen up or
/// ends it ("The join screen"), and `press` is device `press` (0 the
/// keyboard, else a controller's number) pressing `button` on it.
pub const ControllersRequest = struct {
    controller: ?u8 = null,
    player: ?u8 = null,
    join: ?JoinAsk = null,
    press: ?u8 = null,
    /// What `press` presses; empty is Space on the keyboard, A (`south`) on a
    /// controller. Start (`start`, `Return`) plays, B (`east`, `Escape`) leaves.
    button: []const u8 = "",
};

/// `controllers`'s `join`.
pub const JoinAsk = enum { open, close };

/// One controller, numbered from 1 in the order they were plugged in.
pub const ControllerInfo = struct {
    number: u8,
    name: []const u8,
    /// The player it drives; 0 is nobody.
    player: u8,
    /// False for one that was unplugged: its player waits for it.
    connected: bool,
};

/// Free it with `Session.freeControllers`.
pub const ControllersResult = struct {
    /// How many people play here.
    local_players: u8,
    /// A network match is on: every controller is this machine's player's.
    in_match: bool,
    controllers: []ControllerInfo,
    /// The player the keyboard (and a phone's touch controls) drives: 1,
    /// unless a join screen seated it elsewhere; 0 is nobody. The mouse's
    /// pointer is always player 1's.
    keyboard: u8 = 1,
    /// The join screen is up: a press takes a seat.
    joining: bool = false,
    /// The project's switch for it (`input.join_screen`).
    join_screen: bool = true,
    /// How many seats it waits for before Start plays (`input.join_minimum`).
    join_minimum: u8 = 1,
    /// The keyboard's hands (`input.keyboard_hands`), each with the seat it
    /// took on the join screen; empty for a game that keeps it whole.
    hands: []KeyboardHand = &.{},
};

/// One hand of a split keyboard (`input.keyboard_hands`).
pub const KeyboardHand = struct {
    /// Its actions' prefix (`p1_`).
    prefix: []const u8,
    /// What the join screen calls it ("Left hand").
    name: []const u8,
    /// The seat it took; 0 none, or the keyboard is whole (no join screen yet,
    /// or the seats were dealt).
    player: u8,
};

/// What a `rumble` reached.
pub const RumbleResult = struct {
    /// Controllers this host has. 0 on a host with no device (headless, CI).
    connected: u8,
    /// How many of them took it.
    delivered: u8,
    /// `project.json` `input.haptics` is false: recorded, nothing sent.
    muted: bool,
    /// The frame the trace row was stamped with.
    frame: u64,
};

/// One injection. **It takes effect on the next stepped frame**, so
/// `inject_input` then `step` is the pair that makes anything happen.
pub const InjectInputRequest = struct {
    kind: InputKind = .key,
    /// Key, action, button or axis name; ignored for `mouse_move`.
    name: []const u8 = "",
    phase: InputPhase = .press,
    /// Frames a `press` stays down (at least 1).
    frames: u32 = 1,
    /// Pointer position in preview pixels (`mouse_move`, `mouse_button`).
    x: f32 = 0,
    y: f32 = 0,
    /// The value of a `gamepad_axis` or an `action_axis`, conventionally
    /// -1 … 1.
    value: f32 = 0,
    /// Which player slot takes it, from 1 (docs/NETWORKING.md → "Players");
    /// `InvalidField` past the session's slots.
    player: u8 = 1,
};

/// What `get_state` should include beyond the digest.
pub const StateRequest = struct {
    /// Include every entity with its components.
    entities: bool = false,
    /// Include only this entity (implies `entities`).
    entity: ?Entity = null,
};

/// The world in one number, plus an optional snapshot of it.
pub const StateResult = struct {
    /// Order-independent hash of every entity and component field. Two runs
    /// that agree on this agree on the whole world.
    digest: u64,
    /// Simulation frames stepped since the last Stop or scene load.
    frame: u64,
    play_state: PlayState,
    entity_count: u32,
    /// `[{"id":…,"name":…,"components":{…}}]`, or `[]` when not requested.
    entities_json: []const u8,
    /// Simulated seconds per real second while playing (`set_time_controls`).
    time_scale: f32 = 1,
    /// Whether the session pauses itself on a script error or a NaN.
    pause_on_error: bool = false,
    /// Set while the session is paused because of an error.
    error_pause: ?ErrorPause = null,
};

/// Which events to return, matching `zigame events` and `t.events`.
pub const EventFilter = struct {
    /// Only events on this frame or later.
    since_frame: ?u64 = null,
    /// Only this kind (an event-kind name); empty accepts every kind.
    kind: []const u8 = "",
    /// Only events about this entity.
    entity: ?Entity = null,
    /// At most this many, the most recent ones.
    max: u32 = 100,
};

/// One thing that happened, with the frame it happened on.
pub const EventRecord = struct {
    frame: u64,
    /// Monotonic across dropped events, so a reader can see the ring wrapped.
    seq: u64,
    /// `input`, `collision_begin`, `script_error`, … (docs/TESTING.md).
    kind: []const u8,
    entity: ?Entity,
    /// The entity's name when the event happened ("" when it is about none).
    entity_name: []const u8,
    /// The values that matter for this kind, as a JSON object ("{}" when none).
    detail_json: []const u8,
};

/// A rectangle of the last rendered frame to measure, in pixels. A zero width
/// or height means "to the edge", so the default is the whole frame.
pub const ProbeRequest = struct {
    x: u32 = 0,
    y: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    /// Size the frame is rendered at when the host has to render one.
    render_width: u32 = 640,
    render_height: u32 = 360,
    camera: CameraChoice = .game,
    /// As `ScreenshotRequest.lacks_light`.
    lacks_light: ?*bool = null,
};

/// Pixel statistics: the "verify by numbers, not by eye" answer.
pub const ProbeResult = struct {
    /// The rectangle actually measured (clipped to the frame).
    x: u32,
    y: u32,
    width: u32,
    height: u32,
    pixels: u32,
    /// 0 … 1 Rec. 709 luma.
    luma_mean: f64,
    luma_min: f64,
    luma_max: f64,
    /// 0 … 1 channel means.
    red_mean: f64,
    green_mean: f64,
    blue_mean: f64,
    alpha_mean: f64,
};

/// What `run_tests` should run.
pub const TestRunRequest = struct {
    /// Project-relative directory of `*.lua` tests.
    dir: []const u8 = "tests",
    /// Only cases whose name or file contains this; empty runs all.
    filter: []const u8 = "",
    /// Rewrite golden PNGs instead of comparing against them.
    update_golden: bool = false,
    /// Whether `t.expect_golden` makes a golden that is not there yet. `zigame check` makes none: it changes no file of the project.
    make_golden: bool = true,
};

pub const TestOutcome = enum { passed, failed, skipped };

pub const TestCaseResult = struct {
    name: []const u8,
    /// The test file it came from.
    file: []const u8,
    outcome: TestOutcome,
    /// The failing assertion, or the picture nobody looked at (`skipped`); "" when it passed.
    message: []const u8,
    /// Simulation frame the failure happened on.
    frame: u64,
    duration_ms: f64,
    /// The last events before the failure, as a JSON array ("[]" otherwise).
    events_json: []const u8,
};

pub const TestRunResult = struct {
    passed: u32,
    failed: u32,
    skipped: u32,
    duration_ms: f64,
    cases: []const TestCaseResult,

    pub fn ok(self: TestRunResult) bool {
        return self.failed == 0;
    }

    /// The tests that ask about a picture nobody looked at, and whose other questions passed. They are among the `skipped`; one that a
    /// filter leaves out is too, but has no case.
    pub fn notLookedAt(self: TestRunResult) u32 {
        var count: u32 = 0;
        for (self.cases) |case| count += @intFromBool(case.outcome == .skipped);
        return count;
    }

    /// Says so in words, with what to do about it; nothing when every picture was looked at.
    pub fn writeNotLookedAt(self: TestRunResult, before: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const count = self.notLookedAt();
        if (count == 0) return;
        try writer.print("{s}{d} test{s} a picture that nobody looked at: run `zigame test` where there is a graphics card", .{ before, count, if (count == 1) " asks about" else "s ask about" });
    }
};

/// What `bench` should measure.
pub const BenchRequest = struct {
    /// Project-relative scene; empty benches the open (or default) one — or,
    /// with nothing open and a `baseline` to compare against, the scene that
    /// baseline measured.
    scene: []const u8 = "",
    /// Frames to measure; 0 is 600, or the baseline's when comparing against
    /// one that recorded its scenario.
    frames: u32 = 0,
    /// Compare against the baseline (`baseline`, else `bench/baseline.json`)
    /// and report a regression.
    compare: bool = false,
    /// Write the measured run to the baseline, with this machine's identity
    /// and the scenario in its header (docs/TESTING.md).
    write_baseline: bool = false,
    /// The baseline file: project-relative (the default `bench/baseline.json`
    /// when empty), or absolute with `allow_outside_project`. The MCP tool
    /// keeps it a `.json` under the project, and never writes over a file that
    /// is not already a baseline.
    baseline: []const u8 = "",
    /// Measure the scenario this many times in a row and keep each timing's
    /// best (`bench.keepBest`): noise only ever adds time. 0 is 1, or the
    /// baseline's when comparing against one that recorded it. At most
    /// `max_bench_runs`.
    runs: u32 = 0,
    /// Why the baseline is being (re-)recorded, written into its header with
    /// `write_baseline` — the same line the commit carries.
    reason: []const u8 = "",
    /// Also write every measured frame, split by system, as a Chrome trace
    /// (Perfetto, `chrome://tracing`) to this path: absolute, or relative to
    /// the project. Empty writes none (docs/TESTING.md → "A timeline: the
    /// Chrome trace").
    chrome_trace: []const u8 = "",
    /// The command line's `--chrome-trace`: an absolute path anywhere, any
    /// name. The MCP tool (which runs without a prompt) writes a `.json` inside
    /// the project only.
    allow_outside_project: bool = false,
    /// Also render every measured frame at `render_width` × `render_height`
    /// through the session's renderer — offscreen, waiting for the GPU to
    /// finish, no readback — and bill it to the frame's `render` row: how "60
    /// fps at 1080p" is measured headless (docs/TESTING.md → "Targets"). 0
    /// renders nothing; a session without a renderer that can answers
    /// `NotSupported`.
    render_width: u32 = 0,
    render_height: u32 = 0,
};

/// Milliseconds per frame for one system.
pub const BenchSystem = struct {
    name: []const u8,
    ms_per_frame: f64,
};

/// Every pass of one name in a frame, on the GPU's own clock.
pub const GpuPassTime = struct {
    /// The pass: `main`, `sun_shadow`, `bloom`, `hud`…
    name: []const u8,
    /// Mean per frame over the frames timed. This and the two below are null
    /// when the GPU gave no time for the pass: not measured, not free.
    ms_per_frame: ?f64,
    /// Its cheapest frame, at whatever clock the GPU ran then: compare two
    /// builds in turns, or against a pass neither changed.
    best_ms: ?f64,
    /// A running mean over about the last half second.
    recent_ms: ?f64,
    /// Passes of the name in the last frame (a point light's shadow is six).
    passes: u32,
    /// Fragment shader invocations in the last frame, overdraw included: the
    /// same number on a busy GPU as on a quiet one. 0 for a compute pass and
    /// on a device that cannot count them.
    pixels: u64,
    /// Vertex shader invocations in the last frame: what the order of a mesh's
    /// triangles and its detail levels bring down.
    vertices: u64 = 0,
};

/// What the GPU spent on a frame, pass by pass (docs/TESTING.md → "GPU time,
/// pass by pass"). Where `render_ms_per_frame` is the CPU waiting for the
/// whole of it, this is the work itself.
pub const GpuTimes = struct {
    /// Frames timed.
    frames: u64,
    /// From the first pass's start to the last one's end, so the uploads and
    /// copies between them too: mean, cheapest, and the recent mean. Null
    /// when no frame had a time for every pass.
    ms_per_frame: ?f64,
    best_ms: ?f64,
    recent_ms: ?f64,
    /// Passes in the last frame, every name together.
    pass_count: u32,
    /// The most expensive first.
    passes: []const GpuPassTime,
};

/// The budgets `project.json` can set (`perf`).
pub const Budget = enum { frame, memory, download };

/// One of them, and what a bench measured of it
/// (docs/PROJECT_FORMAT.md → "Performance budget").
pub const BudgetReading = struct {
    budget: Budget,
    /// Milliseconds of a frame, megabytes of the others.
    used: f64,
    allowed: f64,
    over: bool,
    /// Measured without a picture, so the graphics card's part is not in it.
    without_picture: bool = false,
    /// What was measured and what is allowed, in a sentence.
    says: []const u8,
    /// What to do about it; "" where it is not passed.
    next: []const u8,
};

pub const BenchResult = struct {
    frames: u32,
    ms_per_frame: f64,
    worst_frame_ms: f64,
    /// Milliseconds of each frame in which the game was ready to go on and
    /// other programs had the processor: every time here has it in it, but for
    /// the budgets'. 0 where the system does not count it.
    other_programs_ms: f64 = 0,
    systems: []const BenchSystem,
    entities: u32,
    draw_calls: u32,
    allocations_per_frame: f64,
    /// Blocks of Lua memory the scripts asked for (a table is two or three):
    /// what the collector has to clean up. From a pool, so not allocations.
    script_blocks_per_frame: f64 = 0,
    /// The baseline's frame time, or null when there is none (or no compare).
    baseline_ms_per_frame: ?f64,
    /// True when something regressed past the threshold.
    regressed: bool,
    /// The worst regression as a ratio (0.31 = 31 % slower), 0 when none.
    regression_ratio: f64,
    /// Which system regressed worst; "" when it was the whole frame or none.
    regressed_system: []const u8,
    /// The Chrome trace written, as the request named it (borrowed from the
    /// request); "" when none was asked for.
    chrome_trace: []const u8 = "",
    /// Milliseconds the op spent loading the scene it benched — a named
    /// `scene`, or the default one when none was open — from reading the
    /// file to the world standing. Null when it benched the world that was
    /// already open (the editor's live one is never reloaded from disk).
    load_ms: ?f64 = null,
    /// Mean render per frame when the request rendered (also the `render`
    /// row of `systems`); 0 otherwise.
    render_ms_per_frame: f64 = 0,
    /// The rendered frames' GPU time, pass by pass; null when nothing
    /// rendered or the GPU cannot time a pass.
    gpu: ?GpuTimes = null,
    /// What the effects of the last render took of it, by name.
    effects: EffectCosts = .{},
    /// Triangles the last render drew; 0 when nothing rendered.
    triangles: u64 = 0,
    /// What the renderer held on the GPU then: textures with their mips, and
    /// vertex and index buffers. 0 when nothing rendered.
    texture_bytes: u64 = 0,
    mesh_bytes: u64 = 0,
    /// How the textures' levels stood then (docs/ASSETS.md → "Streamed
    /// textures"); null when nothing rendered.
    textures: ?TextureUse = null,
    /// Runs measured (`BenchRequest.runs`); every timing above is its best.
    runs: u32 = 1,
    /// Whether the baseline was an answer here (`bench.judge`); null when
    /// nothing was compared.
    verdict: ?BaselineVerdict = null,
    /// One sentence on the baseline — another machine and what differs, a
    /// refusal and why, a note — allocated with the caller's allocator (free
    /// with `Session.freeBenchResult`); "" when there is nothing to say.
    baseline_note: []const u8 = "",
    /// The count that grew past the baseline (`allocations`, `draw_calls`);
    /// "" when none did. A count is exact on every machine.
    regressed_counter: []const u8 = "",
    /// The baseline's counts, when one was read.
    baseline_allocations_per_frame: ?f64 = null,
    baseline_script_blocks_per_frame: ?f64 = null,
    baseline_draw_calls: ?u32 = null,
    /// What was measured against the project's budgets: the frame always, the
    /// memory and the download where `project.json` sets them.
    budgets: []const BudgetReading = &.{},
};

/// Whether a baseline could answer a compare here (`bench.Verdict`).
pub const BaselineVerdict = enum {
    /// Same machine and build: counts and timings compared.
    compared,
    /// Another machine: counts compared, timings printed only.
    counts_only,
    /// Another build mode or scenario: nothing compared (a failure).
    refused,
};

/// Most runs one `bench` measures: each is a whole scenario of frames on the
/// owner thread, whose frame loop waits.
pub const max_bench_runs: u32 = 20;

/// Most frames one `bench` run measures — `max_step_frames`' ten minutes of
/// game time, for the same reason — whether a request or a baseline file (in a
/// project somebody cloned) asked for them.
pub const max_bench_frames: u32 = max_step_frames;

/// One system's line in `get_perf`.
pub const PerfSystem = struct {
    name: []const u8,
    /// Mean per frame since Play: `Session.timings`, the number `get_timings`
    /// and the status strip's perf line answer.
    ms_per_frame: f64,
    /// The newest frame's.
    last_ms: f64,
    /// Mean over the sustained window (the last second at 60 Hz).
    window_ms: f64,
};

/// A sustained breach of the frame budget, with what it could name
/// (docs/TESTING.md → "The perf monitor").
pub const PerfWarning = struct {
    /// Monotonic for the session: a reader tells new from seen by it.
    seq: u64,
    /// The frame it fired on.
    frame: u64,
    /// The system with the most time in the over-budget frames.
    system: []const u8,
    /// Mean cost of those frames, the system's share, and the line.
    frame_ms: f64,
    system_ms: f64,
    budget_ms: f64,
    /// Over-budget frames in the window, and the window's length.
    over_frames: u32,
    window_frames: u32,
    /// The offending entity, when one could be named.
    entity: ?Entity,
    entity_name: []const u8,
    /// What was measured about it: `scripts/slow.lua`, `412 particles`.
    detail: []const u8,
    /// The whole warning in one sentence.
    summary: []const u8,
};

/// `get_perf`: what the editor's perf overlay shows. Free with
/// `Session.freePerfResult`.
pub const PerfResult = struct {
    /// The line (`project.json` `perf.budget_ms`).
    budget_ms: f64,
    playing: bool,
    /// Frames since Play, and their mean and worst tick (`get_timings`).
    frames: u64,
    ms_per_frame: f64,
    worst_frame_ms: f64,
    /// The newest frame's cost: its tick plus the render billed to it.
    last_frame_ms: f64,
    /// Frames in the sustained window, and how many of them were over.
    window_frames: u32,
    over_budget_frames: u32,
    systems: []const PerfSystem,
    entities: u32,
    draw_calls: u32,
    triangles: u64,
    allocations_per_frame: f64,
    /// The session's live heap and its peak (docs/TESTING.md → "What is counted").
    memory_bytes: u64,
    peak_memory_bytes: u64,
    /// Bytes by memory category, indexed like `harness.perf.MemoryCategory`
    /// (GPU textures, meshes, ECS, Lua heap, audio): what the memory budget
    /// is held against.
    memory: [5]u64 = @splat(0),
    /// The project's memory budget in bytes; 0 when it names none.
    memory_budget_bytes: u64 = 0,
    /// Frames of the sustained window whose memory was over that budget.
    memory_over_frames: u32 = 0,
    /// The GPU's time, pass by pass, since Play; null until something timed
    /// a frame (the editor does while the perf overlay is open).
    gpu: ?GpuTimes = null,
    /// What the effects of the last picture took of it, by name
    /// (docs/EFFECTS.md → "Budgets").
    effects: EffectCosts = .{},
    /// Every warning since the last Stop or scene load, oldest first.
    warnings: []const PerfWarning,
    /// The crowds' GPU-driven counts (docs/SCALE.md → "Drawing"), a frame
    /// behind the picture: instances drawn as meshes, as cards, and culled;
    /// and of the culled, the ones in the camera's frustum that the scene's
    /// opaque geometry hid (docs/SCALE.md → "Occlusion"). Drawn as a crowd's
    /// mid-distance mesh: `crowd_lod_meshes` (docs/SCALE.md → "A mid-distance
    /// mesh"), not in `crowd_meshes`.
    crowd_meshes: u64 = 0,
    crowd_lod_meshes: u64 = 0,
    crowd_cards: u64 = 0,
    crowd_culled: u64 = 0,
    crowd_occluded: u64 = 0,
    /// What the textures take, and how far their levels are from what the
    /// picture asks for (docs/ASSETS.md → "Streamed textures"); null until a
    /// host rendered and said so.
    textures: ?TextureUse = null,
};

/// Save the LIVE world (mid-play state included) as `snapshots/<name>.json`.
pub const SnapshotRequest = struct {
    /// Snapshot name without a path or an extension.
    name: []const u8,
};

/// Re-run a recorded `.replay` (docs/TESTING.md → "Replays"). The run happens
/// in a **second `Session`** on the same project, so the world you are looking
/// at is never touched — reproducing a bug costs you nothing you had open.
pub const ReplayRequest = struct {
    /// The `.replay` file, project-relative (or absolute under the root),
    /// exactly like a scene path: `bug.replay` is `<project>/bug.replay`
    /// wherever it was run from.
    path: []const u8,
    /// The command line's `run --replay`: an absolute path anywhere. The MCP
    /// tool reads inside the project only (a UNC path is an SMB connection).
    allow_outside_project: bool = false,
    /// Stop at this frame instead of the last one the file mentions.
    until: ?u64 = null,
    /// Also return the state digest of every frame (`zigame run --digest`).
    /// Off by default: 600 numbers are for a diff, not for a reader.
    digests: bool = false,
    /// Play it on this zigame, whatever version recorded it. Otherwise the
    /// version that did plays it, when it is on this machine.
    this_engine: bool = false,
};

/// What a replay run found. Free with `Session.freeReplayResult`.
pub const ReplayResult = struct {
    /// Frames stepped (the last frame reached, plus one).
    frames: u64,
    /// The FIRST frame whose digest disagreed with the recording — the first
    /// useful fact about any non-deterministic bug — or null when none did.
    diverged_frame: ?u64,
    /// What this run computed at `diverged_frame`.
    diverged_digest: ?u64,
    /// What the recording says it should have been at `diverged_frame`.
    expected_digest: ?u64,
    /// The state digest at the end of the run.
    final_digest: u64,
    /// The digest of every frame, oldest first, when `digests` was asked for
    /// (each is taken BEFORE that frame is stepped, so `digests[0]` is the
    /// state the replay started from); empty otherwise.
    digests: []const u64,
    /// The recording was made against different `project.json` / scene bytes.
    /// A warning, never a refusal: a replay of an older build is still the
    /// best evidence there is.
    project_changed: bool,
    /// Rows the injector refused (an action this build no longer has). Named
    /// in the log, one line each.
    skipped_inputs: u32,
    /// The zigame that made the recording, when that is another one than this;
    /// "" when it is this one, or the file does not say.
    recorded_on: []const u8 = "",
    /// With `recorded_on`: the zigame that played it now.
    played_on: []const u8 = "",
    /// With `recorded_on`: the two in words, and what fetches the version that
    /// plays it as it was recorded when that is not here.
    note: []const u8 = "",

    /// True when every digest checkpoint in the file matched.
    pub fn reproduced(self: ReplayResult) bool {
        return self.diverged_frame == null;
    }
};

/// One file in `snapshots/`, from its header alone.
pub const SnapshotSummary = struct {
    /// The name `snapshot` / `load_snapshot` take (no path, no extension).
    name: []const u8,
    /// The scene the snapshot was taken from ("" when it names none).
    scene: []const u8,
    /// The simulation frame it was taken on.
    frame: u64,
    /// The state digest recorded in the header.
    digest: u64,
    /// Seconds since the epoch (the file's mtime), 0 when unknown.
    written_at: i64,
    /// Why the file could not be read, or "" when it is a good snapshot. A
    /// damaged file is LISTED with its reason, never an error: the point of
    /// the list is to see what is there.
    reason: []const u8,
};

/// One file in `replays/`, from its header alone.
pub const ReplaySummary = struct {
    /// The file name without `.replay` — what `replay` takes.
    name: []const u8,
    /// Frames the recording covers (the last frame any row mentions, plus one).
    frames: u64,
    /// The scene it was recorded against ("" when it names none).
    scene: []const u8,
    /// The project seed the run used.
    seed: u64,
    /// Seconds since the epoch (the file's mtime), 0 when unknown.
    written_at: i64,
    /// Why the file could not be read, or "" when it is a good replay.
    reason: []const u8,
    /// The zigame that recorded it, when that is another one than this.
    recorded_on: []const u8 = "",
};

/// **One line of Lua against the live world** — a watch expression
/// (`Enemy.Transform.position.y`, `vars.coins`) or, for the person's console,
/// a statement (docs/SCRIPTING.md → "The console").
pub const EvalRequest = struct {
    /// A Lua expression or statement.
    source: []const u8,
    /// Let the line change the game. **Only the person's console sets it**: the
    /// agent's `eval` tool, the CLI and every watch run read-only, where no
    /// path to a write exists and one attempted is an error.
    allow_writes: bool = false,
};

/// What a line produced. Free with `Session.freeEvalResult`.
pub const EvalResult = struct {
    /// The rendered values: `0.5`, `"Player"`, `(0, 0.6, 2)`, `{a = 1}`,
    /// `nil`; `""` for a statement or on an error.
    value: []const u8,
    /// The Lua error (`console:1: …`); `""` when the line ran.
    err: []const u8,
    /// A write changed the world (a component, a spawn, a variable).
    changed: bool = false,
    /// Of those changes, how many were recorded as play-mode edits the Keep
    /// card offers back at Stop (only while playing or paused).
    kept: u32 = 0,
};

/// **The agent's Lua** (docs/SCRIPTING.md → "The agent's Lua", the rule
/// as amended 2026-09-27): a chunk run in the live session's sandboxed state
/// with the scripts' own API, answering what it returned and what it changed.
/// `eval` stays the read-only watch language; this is the writing door.
pub const RunLuaRequest = struct {
    /// Lua statements (`return` answers); a lone expression answers itself.
    source: []const u8,
    /// While the game plays: change the running game only, so Stop throws the
    /// change away (a test's set-up). Ignored when stopped.
    running_only: bool = false,
    /// The agent's chunk that fails keeps what it had changed, instead of
    /// being taken back (`ops/lua_take_back.zig`). A person's own door always
    /// keeps it.
    keep_changes: bool = false,
    /// A checkpoint of its own when the chunk changed the STOPPED world
    /// (`edit:` for the command line). Null for the agent — the turn's
    /// checkpoint carries the change — and for a `/lua` row, which makes its own.
    checkpoint: ?CheckpointKind = null,
};

/// What happened to one entity (or one of its components) in a chunk.
pub const LuaChangeKind = enum { set, remove, spawned, destroyed };

/// One thing a chunk changed. Strings live in the result's arena.
pub const LuaChange = struct {
    entity: Entity,
    /// The entity's name — as it was, for a destroyed one.
    name: []const u8,
    kind: LuaChangeKind,
    /// The component set, added or removed; "" for `spawned` / `destroyed`.
    component: []const u8,
};

/// Where a chunk's changes to a PLAYING world went.
pub const LuaKept = enum {
    /// Stopped, or nothing changed: the world is the scene.
    none,
    /// The agent's door: a component changed on an entity that was
    /// there at Play changed in the scene Stop restores too.
    scene,
    /// The person's door (a `/lua` typed while playing): play-mode edits the
    /// Keep card offers back at Stop, like the console's.
    keep_card,
    /// `running_only`: the running game's alone; Stop throws them away.
    running_only,
};

/// What a chunk did. Owns an arena; free with `deinit`.
pub const RunLuaResult = struct {
    arena: *std.heap.ArenaAllocator,
    /// What the chunk returned, as JSON (`null` for nothing, a list for several).
    value_json: []const u8 = "null",
    /// Why it has no answer ("" when it has one): the Lua error with its line
    /// (`run_lua:3: …`), the budget, the memory cap. What the chunk changed
    /// before it failed was taken back (`taken_back`), or it is in `changes`.
    err: []const u8 = "",
    /// How many changes to the scene a chunk that failed had made when all it
    /// did was taken back; null when nothing was: it finished, or it keeps
    /// what it did (`keep_changes`, a person's door).
    taken_back: ?u32 = null,
    /// The calls of that chunk whose effect is out of the game's hands and
    /// stays: a save on the disk, a sound. And in words what could not be put
    /// back: "the bodies' speeds".
    not_taken_back: []const []const u8 = &.{},
    /// Everything it changed, by entity (the World read before and after).
    changes: []const LuaChange = &.{},
    /// While playing: where the changes went.
    kept_as: LuaKept = .none,
    /// While playing: how many changes went where `kept_as` says.
    kept: u32 = 0,
    /// While playing: how many stayed in the running game only — an entity
    /// spawned or destroyed, or one the game made after Play (4).
    running_only: u32 = 0,
    /// The checkpoint's sha, or "" (none asked, nothing changed, playing).
    commit: []const u8 = "",
    files_changed: u32 = 0,
    /// Why the checkpoint failed; the world has the change either way.
    checkpoint_error: ?Error = null,

    /// Whether the chunk changed anything.
    pub fn changed(self: *const RunLuaResult) bool {
        return self.changes.len > 0;
    }

    /// Free the answer (its arena).
    pub fn deinit(self: *RunLuaResult) void {
        const child = self.arena.child_allocator;
        self.arena.deinit();
        child.destroy(self.arena);
        self.* = undefined;
    }
};
