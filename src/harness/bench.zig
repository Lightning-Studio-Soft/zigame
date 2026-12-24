//! The performance harness (docs/TESTING.md → "Performance").
//!
//! `SystemTimings` is a plain accumulator the Session fills while it ticks: one
//! nanosecond counter per system, plus the counts a frame budget is really made
//! of (entities, draw calls, allocations). `zigame bench` runs N headless frames
//! and prints the split; `--compare` reads `bench/baseline.json` from the
//! project and fails when a system regressed by more than `regression_ratio`.
//!
//! Why a fixed enum of systems rather than a string map: the split has to be
//! free enough to leave on in every run (it is what the editor's perf line will
//! read), and a name lookup per system per frame is not free. Adding a system
//! means adding an enum tag — a compile error everywhere it matters, which is
//! the point.
const std = @import("std");
const builtin = @import("builtin");

/// The project logger: `err` is not counted as a test failure (util/log.zig).
const log = @import("../util/log.zig").scoped(.bench);
const frame_spans = @import("frame_spans.zig");
const trace = @import("../util/trace.zig");
const formats = @import("../project/formats.zig");
/// Which machine a baseline was recorded on (docs/TESTING.md).
pub const machine = @import("machine.zig");

/// The systems a frame is split into, in the order every report lists them.
/// The TICK runs `ui` first (docs/ARCHITECTURE.md → the tick order); a
/// timeline records the order they really ran in (`frame_spans.Span.sequence`).
pub const System = enum {
    physics,
    /// The data-only behaviours and their reactions (`components/behaviours.zig`).
    behaviours,
    scripts,
    animation,
    particles,
    audio,
    render,
    ui,
    /// The crowds' steps on the job system (docs/SCALE.md).
    crowd,

    pub fn name(self: System) []const u8 {
        return @tagName(self);
    }

    /// The system a report line names, or null.
    pub fn parse(text: []const u8) ?System {
        return std.meta.stringToEnum(System, text);
    }
};

/// A frame time budget a test asserts against (`t.expect_frame_ms(16)`).
pub const FrameBudget = struct {
    /// Worst single frame allowed, in milliseconds.
    max_ms: f64,
    /// Frames measured against it.
    frames: u64 = 0,
    /// Frames over budget.
    over: u64 = 0,
    /// The worst frame seen.
    worst_ms: f64 = 0,
    /// The frame number of the worst one.
    worst_frame: u64 = 0,

    pub fn observe(self: *FrameBudget, frame: u64, milliseconds: f64) void {
        self.frames += 1;
        if (milliseconds > self.worst_ms) {
            self.worst_ms = milliseconds;
            self.worst_frame = frame;
        }
        if (milliseconds > self.max_ms) self.over += 1;
    }

    pub fn ok(self: *const FrameBudget) bool {
        return self.over == 0;
    }
};

/// Nanoseconds spent per system, plus the per-frame counts.
pub const SystemTimings = struct {
    /// Total nanoseconds per system over `frames`.
    totals: [systemCount()]u64 = @splat(0),
    /// Nanoseconds of the frame being measured, per system.
    current: [systemCount()]u64 = @splat(0),
    /// Frames folded in.
    frames: u64 = 0,
    /// Total frame nanoseconds (the sum is not the whole frame: the gaps are
    /// the loop itself, and a report that hides them lies).
    frame_total_ns: u64 = 0,
    /// The worst frame, in nanoseconds.
    worst_frame_ns: u64 = 0,
    /// The worst frame counting only the systems, in nanoseconds — the same
    /// frame minus the loop overhead around it. It is the honest number for a
    /// budget, because it is the only part a game's own code controls.
    worst_simulation_ns: u64 = 0,
    /// Entities in the world at the last folded frame.
    entities: u32 = 0,
    /// Draw calls the renderer reported for the last frame (0 headless).
    draw_calls: u32 = 0,
    /// Allocations counted over the whole run (see `CountingAllocator`).
    allocations: u64 = 0,
    /// Allocations counted in the frame being measured. `endFrame` folds it
    /// into `allocations` and clears it, exactly as `current` folds into
    /// `totals` — so a frame is measured from zero and nothing an earlier
    /// frame did, or anything that happened between two frames, can leak into
    /// it.
    frame_allocations: u64 = 0,
    /// The most any single frame allocated. The mean cannot answer "did any
    /// frame allocate?", and that is the question worth asking: the FIRST
    /// frame of a run loads every script and builds every physics body, so a
    /// project whose steady state allocates nothing still has a non-zero mean.
    /// `worst_frame_allocations == 0` is the strong statement, and it is what
    /// the tests assert.
    worst_frame_allocations: u64 = 0,
    /// Blocks of Lua memory the scripts and their bindings asked for over the
    /// run: what the collector cleans up. Not allocations: they come from the
    /// script runtime's pool (docs/TESTING.md → "What is counted").
    script_blocks: u64 = 0,
    /// The same in the frame being measured, folded by `endFrame`.
    frame_script_blocks: u64 = 0,
    /// **Where each system of each frame ran**, when a host asked for a
    /// timeline (`zigame bench --chrome-trace`, `zigame run --chrome-trace`).
    /// The accumulator above only sums; this keeps every frame. Null — the
    /// default — records nothing and costs nothing. Owned by whoever attached
    /// it (it allocates once, up front, so a frame stays allocation-free);
    /// `reset` keeps it attached, so a Stop or a scene load in the middle of a
    /// run continues the same timeline.
    spans: ?*frame_spans.FrameSpans = null,
    /// **Tracy's view of the tick** (`util/trace.zig`, `-Dtracy=true`): a
    /// `tick` zone from `beginFrame` to `endFrame`, and inside it one zone per
    /// system, opened when the previous lap closed and named by the lap that
    /// closes it — so the zones are exactly the laps, with no code in the
    /// tick itself. Zero bytes and no calls when the binary has no Tracy.
    trace_zone: trace.Zone = .{},
    trace_frame: trace.Zone = .{},
    trace_open: if (trace.enabled) bool else void = if (trace.enabled) false else {},

    pub fn systemCount() usize {
        return @typeInfo(System).@"enum".field_names.len;
    }

    /// Add `nanoseconds` to the current frame's `system` bucket.
    pub fn add(self: *SystemTimings, system: System, nanoseconds: u64) void {
        self.current[@backingInt(system)] += nanoseconds;
    }

    /// Open frame `number` (the Session's frame, the one its events carry),
    /// whose whole-frame stopwatch is `frame_clock`. Only the timeline needs
    /// it: the accumulator is told the frame's length by `endFrame`.
    pub fn beginFrame(self: *SystemTimings, number: u64, frame_clock: *const Stopwatch) void {
        if (self.spans) |ring| ring.begin(number, frame_clock.started);
        if (trace.enabled) {
            self.trace_frame = trace.zone(@src(), "tick");
            self.trace_zone = trace.zone(@src(), "system");
            self.trace_open = true;
        }
    }

    /// **`system` ran from `clock`'s last lap until now**: add that to its
    /// bucket and, when a timeline is attached, record where it ran. Lap ONE
    /// stopwatch through the tick, system after system, and the spans are
    /// disjoint and in tick order by construction — a system timed on a clock
    /// of its own while another clock keeps running is counted twice, which is
    /// how physics came to include the UI's slice (docs/TESTING.md → "A
    /// timeline: the Chrome trace").
    pub fn lap(self: *SystemTimings, system: System, clock: *Stopwatch) void {
        const started = clock.started;
        const nanoseconds = clock.lap();
        self.add(system, nanoseconds);
        if (self.spans) |ring| ring.record(system, started, nanoseconds);
        if (trace.enabled and self.trace_open) {
            self.trace_zone.name(system.name());
            self.trace_zone.end();
            self.trace_zone = trace.zone(@src(), "system");
        }
    }

    /// Add `count` heap allocations to the frame being measured. The Session
    /// calls it once per tick with the delta its `CountingAllocator` saw while
    /// the systems ran (docs/TESTING.md → "What is counted").
    pub fn addAllocations(self: *SystemTimings, count: u64) void {
        self.frame_allocations += count;
    }

    /// Add `count` blocks of script memory to the frame being measured.
    pub fn addScriptBlocks(self: *SystemTimings, count: u64) void {
        self.frame_script_blocks += count;
    }

    /// **The host rendered a frame that took `nanoseconds`** — billed to the
    /// frame the tick closes next, the way every other system's slice is: it
    /// goes into `current[render]` and `endFrame` folds it. The render runs
    /// OUTSIDE the tick (after it, in the editor's and `zigame run`'s loops),
    /// so it is never on the frame clock and never a timeline span; this is
    /// how `msPerFrame(.render)` and the perf overlay get a number for it
    /// (docs/TESTING.md → "Performance"). A host only bills a render while the
    /// world is playing (`ops.Session.noteRender`): a paused editor renders 60
    /// frames a second that no tick would ever close.
    pub fn addRender(self: *SystemTimings, nanoseconds: u64) void {
        self.add(.render, nanoseconds);
    }

    /// Close the frame: fold `current` into `totals` and reset it.
    pub fn endFrame(self: *SystemTimings, frame_nanoseconds: u64) void {
        if (self.spans) |ring| ring.end(frame_nanoseconds, self.frame_allocations);
        if (trace.enabled and self.trace_open) {
            // What ran after the last system: the loop's own bookkeeping.
            self.trace_zone.name("loop");
            self.trace_zone.end();
            self.trace_frame.end();
            self.trace_open = false;
            trace.frameMark();
        }
        var simulation: u64 = 0;
        for (&self.totals, self.current, 0..) |*total, value, index| {
            total.* += value;
            // The render is billed here too (`addRender`), but it is not the
            // SIMULATION: `worstSimulationMs` stays "the systems a game's own
            // code controls", as its doc comment has always said.
            if (index != @backingInt(System.render)) simulation += value;
        }
        if (simulation > self.worst_simulation_ns) self.worst_simulation_ns = simulation;
        self.current = @splat(0);
        self.allocations += self.frame_allocations;
        if (self.frame_allocations > self.worst_frame_allocations) self.worst_frame_allocations = self.frame_allocations;
        self.frame_allocations = 0;
        self.script_blocks += self.frame_script_blocks;
        self.frame_script_blocks = 0;
        self.frames += 1;
        self.frame_total_ns += frame_nanoseconds;
        if (frame_nanoseconds > self.worst_frame_ns) self.worst_frame_ns = frame_nanoseconds;
    }

    /// Close a frame that is no measure of the game: it is in a timeline
    /// where one is kept, and in nothing that is added up.
    pub fn leaveOut(self: *SystemTimings, frame_nanoseconds: u64) void {
        const before = self.*;
        self.endFrame(frame_nanoseconds);
        inline for (.{
            "totals",      "frames",                  "frame_total_ns", "worst_frame_ns", "worst_simulation_ns",
            "allocations", "worst_frame_allocations", "script_blocks",
        }) |field| @field(self, field) = @field(before, field);
    }

    /// Forget every measurement. An attached timeline stays attached.
    pub fn reset(self: *SystemTimings) void {
        // Between frames (never inside one), so no Tracy zone is open here.
        self.* = .{ .spans = self.spans };
    }

    /// Milliseconds per frame for one system.
    pub fn msPerFrame(self: *const SystemTimings, system: System) f64 {
        if (self.frames == 0) return 0;
        return nsToMs(self.totals[@backingInt(system)]) / @as(f64, @floatFromInt(self.frames));
    }

    /// Milliseconds per frame over the whole loop.
    pub fn frameMs(self: *const SystemTimings) f64 {
        if (self.frames == 0) return 0;
        return nsToMs(self.frame_total_ns) / @as(f64, @floatFromInt(self.frames));
    }

    pub fn worstFrameMs(self: *const SystemTimings) f64 {
        return nsToMs(self.worst_frame_ns);
    }

    /// The worst frame's systems only: no loop overhead, and no render (the
    /// renderer runs outside the tick entirely). This is what a frame budget
    /// should be asserted against — see `timingTrust` for when it may be
    /// asserted at all.
    pub fn worstSimulationMs(self: *const SystemTimings) f64 {
        return nsToMs(self.worst_simulation_ns);
    }

    /// Allocations per frame (the number that catches a system allocating in
    /// the hot loop).
    pub fn allocationsPerFrame(self: *const SystemTimings) f64 {
        if (self.frames == 0) return 0;
        return @as(f64, @floatFromInt(self.allocations)) / @as(f64, @floatFromInt(self.frames));
    }

    /// Blocks of script memory per frame.
    pub fn scriptBlocksPerFrame(self: *const SystemTimings) f64 {
        if (self.frames == 0) return 0;
        return @as(f64, @floatFromInt(self.script_blocks)) / @as(f64, @floatFromInt(self.frames));
    }
};

fn nsToMs(nanoseconds: u64) f64 {
    return @as(f64, @floatFromInt(nanoseconds)) / 1_000_000.0;
}

/// **What the harness reads the time from.** The real clock by default; a
/// test hands a `Session` (`setPerfClock`) and a script runtime a `virtual` one
/// so a frame's cost is a number it chose rather than whatever the machine was
/// doing — which is how a perf warning is asserted exactly, on any runner
/// (docs/TESTING.md → "Performance" → "The perf monitor").
pub const Clock = union(enum) {
    /// `std.Io.Timestamp` at `.awake`: the only clock on this toolchain;
    /// `Io.Clock` has no `.monotonic`, so `.awake` is what a benchmark
    /// measures against (zig-toolchain skill, master facts).
    real: std.Io,
    /// Any monotonic nanosecond count a caller supplies.
    virtual: Virtual,

    pub const Virtual = struct {
        ctx: *anyopaque,
        read: *const fn (ctx: *anyopaque) i96,
        /// How much of that other programs had the processor for, so far
        /// (`work_clock.zig`). Null: nobody counts it.
        waited: ?*const fn (ctx: *anyopaque) u64 = null,
    };

    /// Nanoseconds on this clock.
    pub fn now(self: Clock) i96 {
        return switch (self) {
            .real => |io| std.Io.Timestamp.now(io, .awake).nanoseconds,
            .virtual => |clock| clock.read(clock.ctx),
        };
    }
};

/// A wall clock for one system's slice of a frame.
pub const Stopwatch = struct {
    clock: Clock,
    /// The clock reading the current lap started at (nanoseconds).
    started: i96,

    /// A stopwatch on the real clock.
    pub fn start(io: std.Io) Stopwatch {
        return startOn(.{ .real = io });
    }

    /// A stopwatch on any clock (a test's virtual one).
    pub fn startOn(clock: Clock) Stopwatch {
        return .{ .clock = clock, .started = clock.now() };
    }

    /// Nanoseconds since `start` (never negative, even if the clock steps back).
    pub fn lap(self: *Stopwatch) u64 {
        const now = self.clock.now();
        const delta = now - self.started;
        self.started = now;
        if (delta <= 0) return 0;
        return @intCast(delta);
    }
};

/// Counts every allocation made through it — the "allocations per frame" number
/// that turns "it feels slow" into "the particle system allocates 4,000 times".
///
/// A **fresh block** is what it counts: an `alloc`, and a `remap` that had to
/// move the memory to grow it (that one really did hand out a new block and
/// copy into it). An in-place `resize`/`remap` is not counted, because nothing
/// was allocated — which is exactly why a growing `ArrayList` shows up here
/// only on the frames it actually reallocates on.
///
/// **Single-threaded.** The counter is a plain `u64`, so the allocator this
/// wraps must not be shared with a background thread; `ops.Session` keeps the
/// file watcher on the unwrapped allocator for that reason.
pub const CountingAllocator = struct {
    child: std.mem.Allocator,
    count: u64 = 0,
    bytes: u64 = 0,
    /// **Bytes allocated through it and not yet freed** — the "memory" the
    /// perf overlay and `get_perf` show: the ECS world, Lua's heap, the
    /// physics world's Zig bookkeeping, the audio engine's Zig side. Not
    /// Jolt's C++ heap, miniaudio's device thread or the GPU (docs/TESTING.md
    /// → "What is counted"). Saturating: a block allocated with the host's
    /// allocator and freed through this one (a Session's teardown does that)
    /// must not wrap it.
    live_bytes: u64 = 0,
    /// The most `live_bytes` has ever been.
    peak_bytes: u64 = 0,

    fn grew(self: *CountingAllocator, old_len: usize, new_len: usize) void {
        self.live_bytes = (self.live_bytes -| old_len) + new_len;
        if (self.live_bytes > self.peak_bytes) self.peak_bytes = self.live_bytes;
    }

    pub fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const result = self.child.rawAlloc(len, alignment, ret_addr);
        if (result != null) {
            self.count += 1;
            self.bytes += len;
            self.grew(0, len);
        }
        return result;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const resized = self.child.rawResize(memory, alignment, new_len, ret_addr);
        if (resized) self.grew(memory.len, new_len);
        return resized;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const result = self.child.rawRemap(memory, alignment, new_len, ret_addr);
        if (result != null) self.grew(memory.len, new_len);
        if (result) |moved| {
            // Same address: the allocator grew the block where it stood and
            // nothing was allocated. A different one is a new block plus a
            // copy, which is an allocation by any measure that matters.
            if (moved != memory.ptr) {
                self.count += 1;
                self.bytes += new_len;
            }
        }
        return result;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
        self.live_bytes -|= memory.len;
    }
};

/// Whether wall-clock numbers measured here mean anything.
///
/// They do not on a shared CI runner: the VM is contended and a scheduling
/// stall of tens of milliseconds lands inside whichever frame was unlucky. We
/// watched exactly that — 90.54 ms on one Windows CI run of the platformer and
/// under 50 ms on the next, on identical code — which is not a budget breach,
/// it is noise wearing a budget's clothes. A perf assertion that fires at
/// random is worse than no perf assertion, because people learn to re-run it.
///
/// So: measure everywhere, **assert** only where the clock can be trusted, and
/// print the number either way so nothing is hidden.
pub const TimingTrust = enum {
    /// A developer's machine: assert.
    trusted,
    /// `CI` is set. Measure and report; do not fail on it.
    untrusted_ci,
    /// `ZIGAME_NO_PERF_ASSERTS` is set: someone said so explicitly.
    untrusted_disabled,
    /// The baseline was recorded on another machine (`judge`): its clock is
    /// not this one's, so its timings are information here, never a verdict.
    untrusted_machine,
    /// This BUILD's clock measures its allocator (`slow_allocator_build`).
    untrusted_build,

    /// One line naming why, for the log when an assertion is skipped.
    pub fn reason(self: TimingTrust) []const u8 {
        return switch (self) {
            .trusted => "",
            .untrusted_ci => "CI is set, and a shared runner's clock is not a budget",
            .untrusted_disabled => "ZIGAME_NO_PERF_ASSERTS is set",
            .untrusted_machine => "the baseline was recorded on another machine",
            .untrusted_build => "a Debug build on macOS unwinds a stack trace through DWARF on every allocation",
        };
    }
};

/// **A Debug build on macOS: every allocation is timed with its stack trace.**
/// Zig's Debug allocator (`init.gpa`) records a trace per allocation, and on
/// Apple silicon std unwinds it through the binary's DWARF call-frame info
/// rather than the frame pointers; the tests' own did too, until their runner
/// took the frame pointers (`debug` in tools/test_runner/runner.zig). Measured on an M5
/// (2026-11-11): the core suite took 31.6 min against Linux's 12.4, a play
/// test's frame 125.9 ms against a 50 ms budget, and Knockabout's play test
/// outran the 60 s watchdog. A frame time there measures the allocator, so it
/// is reported and never asserted; ReleaseFast/ReleaseSafe are unaffected.
pub const slow_allocator_build = builtin.mode == .debug and builtin.os.tag.isDarwin();

/// Read the environment (and the build) for whether frame budgets may be
/// asserted here. `CI` is the variable every CI system sets, GitHub Actions
/// included.
pub fn timingTrust() TimingTrust {
    if (isSet("ZIGAME_NO_PERF_ASSERTS")) return .untrusted_disabled;
    if (isSet("CI")) return .untrusted_ci;
    if (slow_allocator_build) return .untrusted_build;
    return .trusted;
}

/// **Whether a wall-clock target may be asserted here, and why not.** The
/// same rule as `timingTrust` plus `ZIGAME_BUSY`, which a stream running
/// builds in parallel sets (docs/TESTING.md): measured and printed, never failed on. The one
/// place core code asks it; `reason` is empty when trusted.
pub const ClockVerdict = struct {
    trusted: bool,
    reason: []const u8,
};

/// See `ClockVerdict`.
pub fn clockVerdict() ClockVerdict {
    if (isSet("ZIGAME_BUSY")) return .{ .trusted = false, .reason = "another build is running on this machine (ZIGAME_BUSY)" };
    const trust = timingTrust();
    return .{ .trusted = trust == .trusted, .reason = trust.reason() };
}

/// True when the variable exists and is neither empty nor "0"/"false".
fn isSet(comptime name: [:0]const u8) bool {
    const raw = std.c.getenv(name) orelse return false;
    const text = std.mem.span(raw);
    if (text.len == 0) return false;
    if (std.mem.eql(u8, text, "0")) return false;
    if (std.ascii.eqlIgnoreCase(text, "false")) return false;
    return true;
}

/// A recorded run, as `bench/baseline.json` stores it.
pub const Baseline = struct {
    /// Milliseconds per frame over the whole loop.
    ms_per_frame: f64 = 0,
    /// Per-system milliseconds per frame, indexed by `System`.
    systems: [SystemTimings.systemCount()]f64 = @splat(0),
    entities: u32 = 0,
    frames: u32 = 0,
    /// Heap allocations per frame. A COUNT, not a clock: it is identical on
    /// every machine and every run, which is what makes it the one number a
    /// shared CI runner can gate exactly.
    allocations_per_frame: f64 = 0,
    /// Blocks of Lua memory per frame: a count too, and null in a file
    /// written before it was measured (then it is not compared).
    script_blocks_per_frame: ?f64 = null,
    /// Draw calls in the last measured frame. A count, for the same reason.
    draw_calls: u32 = 0,
    /// **Where and how it was measured** — the machine, the build, the
    /// scenario — or null for a file written before baselines carried one
    /// (compared as it always was, with a note to re-record it).
    header: ?Header = null,

    pub fn system(self: *const Baseline, which: System) f64 {
        return self.systems[@backingInt(which)];
    }
};

/// A scene path or a sentence in a baseline's header.
pub const LongText = machine.FixedText(256);

/// **What a baseline measured**: the scene, how many frames, the render size
/// (0 × 0 headless) and how many runs it kept the best of (`keepBest`). A
/// compare measures exactly this or refuses (`judge`): 300 frames against a
/// 600-frame baseline moves the mean by the first frame's share alone.
pub const Scenario = struct {
    /// The project-relative scene that was benched.
    scene: LongText = .{},
    frames: u32 = 0,
    render_width: u32 = 0,
    render_height: u32 = 0,
    /// Runs measured, each timing kept at its best (1: a single run).
    runs: u32 = 1,

    /// Whether every frame was also rendered (so the GPU is part of it).
    pub fn rendered(self: *const Scenario) bool {
        return self.render_width > 0 and self.render_height > 0;
    }
};

/// A baseline's header (docs/TESTING.md).
pub const Header = struct {
    /// The machine and build that measured it.
    machine: machine.Identity = .{},
    scenario: Scenario = .{},
    /// When, in UTC (`2026-09-26T14:03:11Z`).
    recorded: machine.Text = .{},
    /// Why it was (re-)recorded: the same line the commit that checked it in
    /// carries. Empty when nobody said.
    reason: LongText = .{},
};

/// The format version a baseline header is written with; a newer one is
/// refused rather than half-read.
pub const baseline_format: u32 = formats.released(.baseline);

/// Where a project keeps its baseline.
pub const baseline_path = "bench/baseline.json";

/// A run slower than `baseline * (1 + regression_ratio)` fails `--compare`.
pub const regression_ratio: f64 = 0.20;

// ─── What a proportional threshold must ignore ───────────────────────────────
//
// A ratio on its own is a bad rule, and CI proved it: physics went from
// 0.051 ms to 0.064 ms between two back-to-back runs of identical code — a
// 13 µs difference, 26 % — and failed the build. Three floors, and a candidate
// has to clear ALL of them before its ratio is allowed to mean anything.

/// Absolute floor: a system this cheap cannot be measured against a 20 %
/// threshold, because the clock's own jitter is bigger than the budget.
pub const regression_floor_ms: f64 = 0.05;

/// Relative floor: a system smaller than this fraction of the baseline FRAME
/// cannot matter however large its ratio looks. It is what makes the rule
/// travel between machines — on a runner whose frame is 6.5 ms, a 0.05 ms
/// system is 0.8 % of the work and gating on it is superstition, while the same
/// 0.05 ms on a 0.5 ms frame is a tenth of everything and worth watching.
pub const regression_floor_fraction: f64 = 0.02;

/// Delta floor: ignore any change smaller than this in absolute terms, whatever
/// the ratio says. Doubling 20 µs is still 20 µs.
pub const regression_delta_floor_ms: f64 = 0.1;

/// The smallest baseline value worth comparing at all, given the frame it sits
/// in. Exposed because the report and the tests both want to say it out loud.
pub fn comparisonFloorMs(baseline_frame_ms: f64) f64 {
    return @max(regression_floor_ms, baseline_frame_ms * regression_floor_fraction);
}

/// The measured run as a `Baseline` value.
pub fn toBaseline(timings: *const SystemTimings) Baseline {
    var result = Baseline{
        .ms_per_frame = timings.frameMs(),
        .entities = timings.entities,
        .frames = @intCast(@min(timings.frames, std.math.maxInt(u32))),
        .allocations_per_frame = timings.allocationsPerFrame(),
        .script_blocks_per_frame = timings.scriptBlocksPerFrame(),
        .draw_calls = timings.draw_calls,
    };
    inline for (@typeInfo(System).@"enum".field_names, 0..) |field_name, index| {
        result.systems[index] = timings.msPerFrame(@field(System, field_name));
    }
    return result;
}

/// Encode a baseline as the JSON the project stores. Caller frees.
pub fn encodeBaseline(allocator: std.mem.Allocator, baseline: Baseline) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    writeBaseline(&json, baseline) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeBaseline(json: *std.json.Stringify, baseline: Baseline) !void {
    try json.beginObject();
    if (baseline.header) |header| try writeHeader(json, &header);
    try json.objectField("ms_per_frame");
    try json.write(baseline.ms_per_frame);
    try json.objectField("entities");
    try json.write(baseline.entities);
    try json.objectField("frames");
    try json.write(baseline.frames);
    try json.objectField("allocations_per_frame");
    try json.write(baseline.allocations_per_frame);
    if (baseline.script_blocks_per_frame) |blocks| {
        try json.objectField("script_blocks_per_frame");
        try json.write(blocks);
    }
    try json.objectField("draw_calls");
    try json.write(baseline.draw_calls);
    try json.objectField("systems");
    try json.beginObject();
    inline for (@typeInfo(System).@"enum".field_names, 0..) |field_name, index| {
        try json.objectField(field_name);
        try json.write(baseline.systems[index]);
    }
    try json.endObject();
    try json.endObject();
}

/// The header first, so a person opening the file reads where the numbers
/// came from before the numbers.
fn writeHeader(json: *std.json.Stringify, header: *const Header) !void {
    try formats.write(json, .baseline);
    try json.objectField("recorded");
    try json.write(header.recorded.slice());
    try json.objectField("reason");
    try json.write(header.reason.slice());
    try json.objectField("machine");
    try json.beginObject();
    inline for (@typeInfo(machine.Field).@"enum".field_names) |field_name| {
        try json.objectField(field_name);
        const field = @field(machine.Field, field_name);
        if (header.machine.text(field)) |text| try json.write(text.slice()) else try json.write(header.machine.cores);
    }
    try json.endObject();
    try json.objectField("scenario");
    try json.beginObject();
    try json.objectField("scene");
    try json.write(header.scenario.scene.slice());
    try json.objectField("frames");
    try json.write(header.scenario.frames);
    try json.objectField("render");
    if (header.scenario.rendered()) {
        try json.beginArray();
        try json.write(header.scenario.render_width);
        try json.write(header.scenario.render_height);
        try json.endArray();
    } else try json.write(null);
    try json.objectField("runs");
    try json.write(header.scenario.runs);
    try json.endObject();
}

/// Read a baseline written by `encodeBaseline`. An unknown system name is
/// ignored (an older baseline still compares on the systems it knows); a
/// header from a newer format is `error.UnsupportedVersion`. A baseline sits
/// in a project people clone, so no number in it can panic the reader: every
/// count saturates (`asCount`).
pub fn parseBaseline(allocator: std.mem.Allocator, text: []const u8) !Baseline {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.Malformed;
    const document = formats.today(parsed.arena.allocator(), .baseline, parsed.value) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NoNumber => error.Malformed,
        error.NewerFile => error.UnsupportedVersion,
    };
    if (document != .object) return error.Malformed;
    const object = document.object;
    var baseline = Baseline{};
    if (object.get("ms_per_frame")) |value| baseline.ms_per_frame = asFloat(value);
    if (object.get("entities")) |value| baseline.entities = asCount(value);
    if (object.get("frames")) |value| baseline.frames = asCount(value);
    if (object.get("allocations_per_frame")) |value| baseline.allocations_per_frame = asFloat(value);
    if (object.get("script_blocks_per_frame")) |value| baseline.script_blocks_per_frame = asFloat(value);
    if (object.get("draw_calls")) |value| baseline.draw_calls = asCount(value);
    if (object.get("systems")) |systems| {
        if (systems != .object) return error.Malformed;
        var it = systems.object.iterator();
        while (it.next()) |entry| {
            const system = System.parse(entry.key_ptr.*) orelse continue;
            baseline.systems[@backingInt(system)] = asFloat(entry.value_ptr.*);
        }
    }
    // The first ones had no header, and no number to say so.
    if (parsed.value.object.contains(formats.formatOf(.baseline).member)) baseline.header = try parseHeader(object);
    return baseline;
}

fn parseHeader(object: std.json.ObjectMap) !Header {
    var header = Header{};
    if (object.get("recorded")) |value| header.recorded.set(asString(value));
    if (object.get("reason")) |value| header.reason.set(asString(value));
    if (object.get("machine")) |identity| {
        if (identity != .object) return error.Malformed;
        inline for (@typeInfo(machine.Field).@"enum".field_names) |field_name| {
            const field = @field(machine.Field, field_name);
            if (identity.object.get(field_name)) |value| switch (field) {
                .cores => header.machine.cores = asCount(value),
                else => @field(header.machine, field_name).set(asString(value)),
            };
        }
    }
    if (object.get("scenario")) |scenario| {
        if (scenario != .object) return error.Malformed;
        const fields = scenario.object;
        if (fields.get("scene")) |value| header.scenario.scene.set(asString(value));
        if (fields.get("frames")) |value| header.scenario.frames = asCount(value);
        if (fields.get("runs")) |value| header.scenario.runs = @max(1, asCount(value));
        if (fields.get("render")) |value| switch (value) {
            .array => |size| if (size.items.len == 2) {
                header.scenario.render_width = asCount(size.items[0]);
                header.scenario.render_height = asCount(size.items[1]);
            } else return error.Malformed,
            .null => {},
            else => return error.Malformed,
        };
    }
    return header;
}

/// A finite, non-negative number, or 0: what a timing or a mean count may be.
fn asFloat(value: std.json.Value) f64 {
    const number: f64 = switch (value) {
        .float => |float| float,
        .integer => |integer| @floatFromInt(integer),
        // std.json reads a number past i64 (and a non-finite one) as digits.
        .number_string => |digits| std.fmt.parseFloat(f64, digits) catch 0,
        else => 0,
    };
    if (!std.math.isFinite(number)) return 0;
    return @max(0, number);
}

/// A whole count, saturated to `u32` (a `1e300` in a hand-edited file is the
/// largest count, not a panic).
fn asCount(value: std.json.Value) u32 {
    return std.math.lossyCast(u32, asFloat(value));
}

fn asString(value: std.json.Value) []const u8 {
    return switch (value) {
        .string => |text| text,
        else => "",
    };
}

// ─── Is this baseline an answer here? ────────────────────────────────────────

/// **What a compare against a baseline may conclude** (`judge`).
pub const Verdict = enum {
    /// The same machine and build (or a baseline from before headers):
    /// counts gate, and timings gate where the clock is trusted.
    compared,
    /// Another machine: the counts gate — they are the simulation's, the same
    /// everywhere — and the timings are printed, never failed on.
    counts_only,
    /// Another build mode or another scenario: nothing is compared, because
    /// every number would be an answer to a different question.
    refused,
};

/// The part of a scenario a compare disagreed with.
pub const ScenarioField = enum {
    scene,
    frames,
    render,
    runs,

    /// The part in words, for the note.
    pub fn phrase(self: ScenarioField) []const u8 {
        return switch (self) {
            .scene => "the scene",
            .frames => "the frame count",
            .render => "the render size",
            .runs => "the number of runs",
        };
    }
};

/// Why a baseline is or is not an answer here.
pub const Judgement = struct {
    verdict: Verdict = .compared,
    /// Machine fields that differ AND decide the verdict.
    machine: std.EnumSet(machine.Field) = .empty,
    /// Machine fields that differ and do not matter here: the engine version
    /// (it only moves in a release commit), the GPU of a headless scenario.
    noted: std.EnumSet(machine.Field) = .empty,
    /// The scenario field that differs, when refused over one.
    scenario: ?ScenarioField = null,
    /// The baseline carries no header: written before baselines had one.
    legacy: bool = false,
};

/// **Judge a baseline against this run** before a single number is read:
///
///   * no header — compared as it always was (`legacy`), with a note;
///   * another scenario (scene, frames, render size, runs) or another build
///     mode — `refused`: a Debug frame is several times a ReleaseFast one and
///     even its allocation count differs (the scale scene: 7,869 against
///     7,791 a frame), and 300 frames against 600 moves the mean by the first
///     frame's share alone;
///   * another OS, CPU or core count — `counts_only`; the GPU and its driver
///     count only when the scenario rendered (a headless bench never touches
///     them), and the engine version never does (it moves in release commits
///     only, so it is noted).
pub fn judge(baseline: *const Baseline, current: *const machine.Identity, scenario: *const Scenario) Judgement {
    var result = Judgement{};
    const header = baseline.header orelse {
        result.legacy = true;
        return result;
    };
    result.scenario = scenarioDifference(&header.scenario, scenario);
    const differs = header.machine.differences(current);
    var iterator = differs.iterator();
    while (iterator.next()) |field| {
        const decisive = switch (field) {
            .engine => false,
            .gpu, .driver => scenario.rendered(),
            .build, .os, .cpu, .cores => true,
        };
        if (decisive) result.machine.insert(field) else result.noted.insert(field);
    }
    result.verdict = if (result.scenario != null or result.machine.contains(.build))
        .refused
    else if (result.machine.count() > 0)
        .counts_only
    else
        .compared;
    return result;
}

fn scenarioDifference(recorded: *const Scenario, current: *const Scenario) ?ScenarioField {
    if (!recorded.scene.eql(&current.scene)) return .scene;
    if (recorded.frames != current.frames) return .frames;
    if (recorded.render_width != current.render_width or recorded.render_height != current.render_height) return .render;
    if (recorded.runs != current.runs) return .runs;
    return null;
}

/// **One sentence saying what `judgement` means**, naming each difference
/// with both values — what `zigame bench` prints and the tool answers as
/// `note`. Empty when there is nothing to say (the same machine, same
/// scenario, same engine).
pub fn describeJudgement(
    writer: *std.Io.Writer,
    judgement: Judgement,
    baseline: *const Baseline,
    current: *const machine.Identity,
    scenario: *const Scenario,
) std.Io.Writer.Error!void {
    if (judgement.legacy) {
        return writer.writeAll("this baseline records no machine, so nothing says it was measured here; re-record it with --write-baseline");
    }
    const header = if (baseline.header) |*recorded| recorded else return;
    switch (judgement.verdict) {
        .refused => {
            try writer.writeAll("refused: ");
            if (judgement.scenario) |field| {
                try writer.writeAll("the baseline measured ");
                try writeScenario(writer, &header.scenario);
                try writer.writeAll(" and this run measures ");
                try writeScenario(writer, scenario);
                try writer.print(" ({s} differs); nothing compared", .{field.phrase()});
            } else {
                try writer.print("the baseline was measured by a {s} zigame and this is {s}; nothing compared (build with -Doptimize={s})", .{
                    header.machine.build.slice(),
                    current.build.slice(),
                    header.machine.build.slice(),
                });
            }
        },
        .counts_only => {
            try writer.writeAll("recorded on another machine (");
            try writeFields(writer, judgement.machine, &header.machine, current);
            try writer.writeAll("): counts compared, timings printed and not gated; re-record on this machine with --write-baseline if it is the machine now");
        },
        .compared => {
            if (judgement.noted.count() == 0) return;
            try writer.writeAll("compared; noted (");
            try writeFields(writer, judgement.noted, &header.machine, current);
            try writer.writeAll(")");
        },
    }
}

fn writeScenario(writer: *std.Io.Writer, scenario: *const Scenario) std.Io.Writer.Error!void {
    try writer.print("{s} over {d} frames", .{ if (scenario.scene.len == 0) "the open scene" else scenario.scene.slice(), scenario.frames });
    if (scenario.rendered()) try writer.print(" at {d}x{d}", .{ scenario.render_width, scenario.render_height });
    try writer.print(", best of {d}", .{scenario.runs});
}

fn writeFields(writer: *std.Io.Writer, fields: std.EnumSet(machine.Field), recorded: *const machine.Identity, current: *const machine.Identity) std.Io.Writer.Error!void {
    var iterator = fields.iterator();
    var first = true;
    while (iterator.next()) |field| {
        if (!first) try writer.writeAll("; ");
        first = false;
        if (field == .cores) {
            try writer.print("cores: {d} -> {d}", .{ recorded.cores, current.cores });
        } else {
            try writer.print("{s}: \"{s}\" -> \"{s}\"", .{ field.name(), recorded.text(field).?.slice(), current.text(field).?.slice() });
        }
    }
}

/// **Fold one more run of the same scenario into `best`**: each timing kept
/// at its minimum, because noise — another process, a timer interrupt, a
/// frequency step — only ever ADDS time, so the fastest run is the closest to
/// what the code costs; and every count left as the first run's, because a
/// count is the simulation's and the first run is what a fresh process
/// measures (a second bench in one session allocates a few blocks fewer:
/// Lua's interned strings survive Stop). A regression moves every run, so it
/// moves the best one too.
pub fn keepBest(best: *Baseline, run: Baseline) void {
    best.ms_per_frame = @min(best.ms_per_frame, run.ms_per_frame);
    for (&best.systems, run.systems) |*kept, value| kept.* = @min(kept.*, value);
}

/// A number CI can gate exactly, because it is a count and not a clock.
pub const Counter = enum {
    allocations,
    script_blocks,
    draw_calls,

    pub fn name(self: Counter) []const u8 {
        return @tagName(self);
    }
};

/// What a `--compare` found.
pub const Comparison = struct {
    /// True when nothing that is ALLOWED to fail here did.
    ok: bool = true,
    /// The worst timing regression's ratio (0.31 = 31 % slower), 0 when none
    /// or when timings were only informational.
    worst_ratio: f64 = 0,
    /// Which system regressed worst, or null when the whole frame did.
    worst_system: ?System = null,
    /// The whole frame's ratio against the baseline, always filled in.
    frame_ratio: f64 = 0,
    /// The clock could not be trusted here, so timings were measured, reported
    /// and NOT allowed to fail. The counters still gate.
    timings_informational: bool = false,
    /// A deterministic counter grew. This fails on any machine.
    counter: ?Counter = null,
    /// The baseline describes different content (a different entity count), so
    /// the timing comparison would be apples to oranges and was skipped.
    stale_baseline: bool = false,
};

/// Compare a measured run against a baseline, using the environment to decide
/// whether the clock may fail a build (`timingTrust`).
pub fn compare(measured: Baseline, baseline: Baseline) Comparison {
    return compareWith(measured, baseline, timingTrust());
}

/// **The allocation gate's margin**: half an allocation a frame. A `remap`
/// that moves a block counts and one that grows in place does not, and which
/// it is depends on what the process allocated before (docs/TESTING.md →
/// "What is counted"), so two builds can differ by a few blocks over a run;
/// one more allocation a frame in the hot loop is twice this.
pub const allocation_margin: f64 = 0.5;

/// `compare` with the trust decision spelled out — what the tests call, so they
/// behave the same wherever they run.
///
/// Two kinds of number, treated differently on purpose:
///
///   * **counts** (allocations and script blocks per frame, draw calls) are produced by the
///     simulation, not the clock, and gate everywhere. A system that starts
///     allocating in the hot loop is caught here with no flake: draw calls
///     exactly, allocations within `allocation_margin` a frame.
///   * **timings** are wall clock. They gate on a machine whose clock means
///     something and are informational anywhere else — on a shared CI runner
///     the whole frame moved 25 % between two back-to-back runs of identical
///     code, so a threshold there measures the neighbours, not the change.
pub fn compareWith(measured: Baseline, baseline: Baseline, trust: TimingTrust) Comparison {
    var result = Comparison{ .timings_informational = trust != .trusted };

    // ─── Counts: everywhere ──────────────────────────────────────────────
    // `>` and not a ratio: these are integers in spirit, and one more
    // allocation per frame than the baseline recorded is one too many;
    // `allocation_margin` absorbs a block grown in place in one build and
    // moved in another.
    if (measured.allocations_per_frame > baseline.allocations_per_frame + allocation_margin) {
        result.ok = false;
        result.counter = .allocations;
    }
    if (measured.script_blocks_per_frame) |blocks| if (baseline.script_blocks_per_frame) |recorded| {
        if (blocks > recorded + allocation_margin) {
            result.ok = false;
            result.counter = .script_blocks;
        }
    };
    if (measured.draw_calls > baseline.draw_calls) {
        result.ok = false;
        result.counter = .draw_calls;
    }

    // ─── Timings ─────────────────────────────────────────────────────────
    if (baseline.entities != measured.entities) {
        // Different content: refuse to answer rather than answer wrongly.
        result.stale_baseline = true;
        log.warn(
            "bench --compare: the baseline was recorded with {d} entities and this run has {d}; timings not compared (re-record it with --write-baseline)",
            .{ baseline.entities, measured.entities },
        );
        return result;
    }
    if (baseline.ms_per_frame > 0) result.frame_ratio = measured.ms_per_frame / baseline.ms_per_frame - 1;

    var worst_ratio: f64 = 0;
    var worst_system: ?System = null;
    const floor = comparisonFloorMs(baseline.ms_per_frame);
    if (regressed(measured.ms_per_frame, baseline.ms_per_frame, regression_floor_ms)) {
        worst_ratio = result.frame_ratio;
    }
    inline for (@typeInfo(System).@"enum".field_names, 0..) |field_name, index| {
        if (regressed(measured.systems[index], baseline.systems[index], floor)) {
            const ratio = measured.systems[index] / baseline.systems[index] - 1;
            if (ratio > worst_ratio) {
                worst_ratio = ratio;
                worst_system = @field(System, field_name);
            }
        }
    }
    if (worst_ratio == 0) return result;

    if (result.timings_informational) {
        // Loud, because the number belongs in the log even though it is not
        // allowed to fail the run.
        log.info(
            "bench --compare: {s} is {d:.0}% slower than the baseline, not asserted here ({s}); the frame moved {d:.0}%",
            .{
                if (worst_system) |system| system.name() else "the frame",
                worst_ratio * 100,
                trust.reason(),
                result.frame_ratio * 100,
            },
        );
        return result;
    }
    result.ok = false;
    result.worst_ratio = worst_ratio;
    result.worst_system = worst_system;
    return result;
}

/// Whether `now` is enough slower than `before` to be worth calling a
/// regression: past the ratio, past the given floor, and past the absolute
/// delta floor. All three, or it is noise.
fn regressed(now: f64, before: f64, floor_ms: f64) bool {
    if (!(before > floor_ms)) return false;
    if (now - before < regression_delta_floor_ms) return false;
    return now / before - 1 > regression_ratio;
}

test {
    _ = @import("bench_tests.zig");
    _ = @import("baseline_header_tests.zig");
}
