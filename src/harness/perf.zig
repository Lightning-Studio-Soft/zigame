//! **The perf monitor** — the recent frames the editor's perf overlay draws,
//! the budget line they are drawn against, and the rule that turns a red line
//! into ONE warning with the offending system and entity (docs/TESTING.md →
//! "The perf monitor").
//!
//! `bench.SystemTimings` only ACCUMULATES: after a minute of play it knows
//! scripts cost so much on average, not whether the last second went over the
//! budget or which script did it. The monitor keeps the last
//! `history_capacity` frames as `Sample`s — every system's slice, the tick's own
//! frame, the render the host billed to it, the allocations, and the script
//! instance whose calls took longest — in a fixed ring inside the `Session`,
//! so recording one costs no allocation.
//!
//! **The budget line.** A frame is over budget when its COST — the tick's frame
//! plus the render billed to it — is above `budget_ms` (the project's
//! `perf.budget_ms`, 16.6 ms by default: a 60 Hz frame).
//!
//! **A single hitch is not a warning.** The monitor looks at the last
//! `window_frames` (60 — a second at 60 Hz) and raises a warning when at least
//! `warn_frames` (45, three quarters) of them are over; after that it is
//! LATCHED, and says nothing more until the window has recovered to
//! `rearm_frames` (15) or fewer. So one stall, a burst of ten slow frames or a
//! noisy machine's jitter never warns, and a script that is slow on every
//! frame for a minute warns exactly once. What other programs took of a frame
//! (`Sample.others_ns`) does not count.
//!
//! **Attribution** is over the over-budget frames of the window: the system
//! with the most nanoseconds in them is the one named, and for scripts the
//! instance that was the slowest most expensively across them. The `Session`
//! turns that into a `Warning` with the entity's name and what was measured
//! about it (`ops.Session.raisePerfWarning`); this file is pure and knows no
//! world.
//!
//! Wall-clock warnings are deliberately NOT in the event trace: the trace is
//! the deterministic record a replay and a play test compare, and a clock is
//! not. The agent reads them through `get_perf`.
const std = @import("std");
const gpu_timings = @import("gpu_timings.zig");
const frame_history = @import("frame_history.zig");
const picture_work = @import("picture_work.zig");
const bench = @import("bench.zig");

pub const System = bench.System;
/// An entity id (`ecs.Entity`).
pub const Entity = @import("../ecs/sparse_set.zig").Entity;

/// How many systems a frame is split into.
pub const system_count = @typeInfo(System).@"enum".field_names.len;

/// The project's budget when `project.json` names none: a 60 Hz frame, with
/// the sliver under 16.67 ms that the status strip's perf line has always
/// used.
pub const default_budget_ms: f64 = 16.6;
/// Frames the overlay's graph keeps: two seconds at 60 Hz.
pub const history_capacity: usize = 120;
/// **The sustained window**: the last second at 60 Hz.
pub const window_frames: usize = 60;
/// Over-budget frames in the window that raise a warning: three quarters.
pub const warn_frames: u32 = 45;
/// …and the most the window may hold again before a new warning can fire.
pub const rearm_frames: u32 = 15;
/// Warnings kept for `get_perf` and the chat; older ones are dropped.
pub const max_warnings: usize = 8;
/// Longest entity name a warning keeps (the event trace's own cap).
pub const max_name_bytes: usize = 48;
/// Longest "what was measured about it" a warning keeps.
pub const max_detail_bytes: usize = 96;

/// **The order the overlay stacks and lists the systems in**, costliest-first
/// in a typical game. It is also the order the chart's colours are assigned
/// in, which is what their colour-blind check was run on,
/// so it is a contract, not a sort.
pub const display_order = [_]System{ .scripts, .physics, .render, .ui, .particles, .animation, .behaviours, .audio, .crowd };

comptime {
    // Every system exactly once.
    var seen: [system_count]bool = @splat(false);
    for (display_order) |system| {
        if (seen[@backingInt(system)]) @compileError("a system is listed twice in perf.display_order");
        seen[@backingInt(system)] = true;
    }
    for (seen) |listed| {
        if (!listed) @compileError("a system is missing from perf.display_order");
    }
}

/// **Where the memory is**, split the way the perf overlay shows it against
/// the project's memory budget (`project.json` → `perf.memory_budget_mb`).
pub const MemoryCategory = enum {
    /// Every texture the renderer's asset cache holds on the GPU, mips included.
    gpu_textures,
    /// Every vertex and index buffer the renderer holds: primitives and models.
    meshes,
    /// The ECS: every component store, the names and the hierarchy.
    ecs,
    /// The Lua heap every script shares (the sandbox's memory limiter).
    lua,
    /// Decoded sound the audio engine holds, each clip once.
    audio,

    /// The overlay's name for it.
    pub fn label(self: MemoryCategory) []const u8 {
        return switch (self) {
            .gpu_textures => "GPU textures",
            .meshes => "meshes",
            .ecs => "ECS",
            .lua => "Lua heap",
            .audio => "audio",
        };
    }
};

/// How many memory categories there are.
pub const memory_category_count = @typeInfo(MemoryCategory).@"enum".field_names.len;

/// Bytes per `MemoryCategory`, at one moment.
pub const MemoryUsage = struct {
    bytes: [memory_category_count]u64 = @splat(0),

    pub fn of(self: MemoryUsage, category: MemoryCategory) u64 {
        return self.bytes[@backingInt(category)];
    }

    pub fn set(self: *MemoryUsage, category: MemoryCategory, value: u64) void {
        self.bytes[@backingInt(category)] = value;
    }

    /// Every category together: what the budget is held against.
    pub fn total(self: MemoryUsage) u64 {
        var sum: u64 = 0;
        for (self.bytes) |value| sum +|= value;
        return sum;
    }

    /// The category holding the most (the first in declaration order on a tie).
    pub fn largest(self: MemoryUsage) MemoryCategory {
        var best: MemoryCategory = .gpu_textures;
        inline for (@typeInfo(MemoryCategory).@"enum".field_names) |field_name| {
            const category = @field(MemoryCategory, field_name);
            if (self.of(category) > self.of(best)) best = category;
        }
        return best;
    }
};

/// **What the textures take, and how far their levels are from what the
/// picture asks for** (docs/ASSETS.md → "Streamed textures"), as of the last
/// render.
pub const TextureUse = struct {
    /// How a material's pictures are held: in blocks (`bc`), or at 32 bits a
    /// texel, as in a browser and on a graphics card without them.
    blocks: enum { none, bc } = .none,
    /// Whether levels come and go; without it every texture is whole.
    streaming: bool = false,
    /// What all of them may take (`project.json` → `rendering.textures`), and
    /// what they do take.
    budget_bytes: u64 = 0,
    held_bytes: u64 = 0,
    /// The textures whose levels come and go, and what those levels take that
    /// the draws ask for, behind the camera too.
    streamed: u32 = 0,
    wanted_bytes: u64 = 0,
    /// What of the budget is not for those: what the other textures take, and
    /// a little that stays free for the moment one is there twice.
    fixed_bytes: u64 = 0,
    /// What of the screen's own there is no room for.
    short_bytes: u64 = 0,
    /// Textures the screen shows with fewer levels than it asks for, for now.
    blurred: u32 = 0,
    /// Textures with larger levels on their way.
    loading: u32 = 0,
    loading_bytes: u64 = 0,
    /// How often one got larger levels, and gave some back, since the start.
    raised: u64 = 0,
    lowered: u64 = 0,

    /// Whether the draws ask for more than there is room for: then levels go
    /// where others come.
    pub fn isFull(self: *const TextureUse) bool {
        return self.streaming and self.streamed != 0 and self.fixed_bytes + self.wanted_bytes > self.budget_bytes;
    }

    /// One line, as `zigame bench` prints it; nothing when none is streamed.
    pub fn print(self: *const TextureUse, out: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.streamed == 0) return;
        const mb = 1e-6;
        try out.print("  textures     {d:.1} MB of {d:.1}: {d} streamed, {d:.1} MB asked for", .{ as(self.held_bytes) * mb, as(self.budget_bytes) * mb, self.streamed, as(self.wanted_bytes) * mb });
        if (self.short_bytes > 0) try out.print(", {d:.1} MB short", .{as(self.short_bytes) * mb});
        if (self.blurred > 0) try out.print(", {d} blurred", .{self.blurred});
        if (self.loading > 0) try out.print(", {d} on their way", .{self.loading});
        try out.writeAll("\n");
    }

    fn as(bytes: u64) f64 {
        return @floatFromInt(bytes);
    }
};

/// **What a host's render of one frame cost**, as it reports it
/// (`ops.Session.noteRender`): the CPU time of the render call — the frame
/// graph encoded and submitted, not the GPU's own execution, which runs
/// asynchronously and is not on any clock here — and the counts the renderer
/// knows.
pub const RenderStats = struct {
    ns: u64 = 0,
    /// How the textures stand; null when the host says nothing.
    textures: ?TextureUse = null,
    /// The part of `ns` before the host waited for the GPU to finish, read
    /// from `Session.workClock`. Null: it never waits (a window), so `ns` is
    /// all of it.
    encode_ns: ?u64 = null,
    /// What the host made for later pictures before it began this one (`gpu/lit_ahead.zig`), on `Session.perfClock`:
    /// whoever times the whole call takes it off, since in a game it is made beside the frames.
    aside_ns: u64 = 0,
    /// Draw commands the renderer issued for the scene: one per mesh draw, one
    /// per sprite run and one per particle emitter run (shadow and
    /// post-processing passes are not counted).
    draw_calls: u32 = 0,
    /// Triangles those mesh draws covered, instances included.
    triangles: u64 = 0,
    /// The entity whose meshes had the most triangles, and how many.
    heaviest_entity: ?Entity = null,
    heaviest_triangles: u64 = 0,
    /// What the renderer holds on the GPU (`MemoryCategory.gpu_textures` and
    /// `.meshes`): the host reports it with the render, since only the
    /// renderer knows.
    texture_bytes: u64 = 0,
    mesh_bytes: u64 = 0,
    /// A GPU-driven crowd's instances (docs/SCALE.md → "Drawing"), as last
    /// read back from its cull pass — a frame behind the picture: drawn as
    /// meshes, drawn as impostor cards, and looked at but not drawn; and of
    /// those, the ones in the camera's frustum that the occluders hid. Drawn
    /// as a crowd's mid-distance mesh (docs/SCALE.md -> "A mid-distance
    /// mesh"): `crowd_lod_meshes`, not in `crowd_meshes`.
    crowd_meshes: u64 = 0,
    crowd_lod_meshes: u64 = 0,
    crowd_cards: u64 = 0,
    crowd_culled: u64 = 0,
    crowd_occluded: u64 = 0,
    /// What the renderer has made since it began: a frame that made some took
    /// longer for it (docs/TESTING.md → "The last ten minutes").
    made: frame_history.Made = .{},
    /// What of `ns` is timed for itself (`picture_work.zig`).
    work: picture_work.Times = .initFill(0),
    /// The newest frame whose passes the GPU has timed, a frame or two behind
    /// the picture (docs/TESTING.md → "GPU time, pass by pass"); null when
    /// nothing timed one. The renderer's own: read before the next render.
    gpu: ?*const gpu_timings.Frame = null,
};

/// One frame, as the monitor keeps it.
pub const Sample = struct {
    /// The Session's frame number (frame 0 is the moment Play started).
    frame: u64 = 0,
    /// Nanoseconds per system, indexed by `System`. `render` is whatever the
    /// host billed to this frame (`SystemTimings.addRender`).
    systems: [system_count]u64 = @splat(0),
    /// The tick's own frame: the systems plus the loop around them.
    tick_ns: u64 = 0,
    /// Heap allocations the frame's systems made.
    allocations: u64 = 0,
    /// The script instance whose calls took longest this frame, and how long.
    script_entity: ?Entity = null,
    script_ns: u64 = 0,
    /// Where the memory was at the end of the frame (`Session.memoryUsage`).
    memory: MemoryUsage = .{},
    /// Fixed steps in this frame: 1 when every step is a frame; a window
    /// host's frame (`Monitor.beginHostFrame`) runs as many as it owes, 0
    /// included.
    steps: u32 = 1,
    /// Pictures the render was billed for: a display faster than the steps has
    /// several of them in one, and a step nobody looks at has none.
    pictures: u32 = 0,
    /// The host's own measure of its frame, everything it did between two
    /// pictures but wait for the swapchain (0: the host measured none, and
    /// the frame is its step plus the render billed to it).
    frame_ns: u64 = 0,
    /// How long of the frame the game was ready to go on and other programs
    /// had the processor. 0 where nobody counts it (`frame_history_ops.zig`).
    others_ns: u64 = 0,
    /// Of that, what they had while the picture was made.
    picture_others_ns: u64 = 0,
    /// Of the render, what the game's screens and labels were painted in
    /// (`Session.screens_drawn_ns`).
    screens_ns: u64 = 0,

    /// What the budget is held against: the host's frame when it measured
    /// one, else the tick plus the render.
    pub fn costNs(self: Sample) u64 {
        if (self.frame_ns != 0) return self.frame_ns;
        return self.tick_ns + self.systems[@backingInt(System.render)];
    }

    /// Fold one step's sample into this frame's: the slices, the tick and
    /// the allocations add up, the slowest script stays, and the frame
    /// number and the memory are the newest step's.
    pub fn fold(self: *Sample, step: Sample) void {
        for (&self.systems, step.systems) |*total, value| total.* += value;
        self.tick_ns += step.tick_ns;
        self.others_ns += step.others_ns;
        self.picture_others_ns += step.picture_others_ns;
        self.screens_ns += step.screens_ns;
        self.pictures += step.pictures;
        self.allocations += step.allocations;
        if (step.script_entity != null and (self.script_entity == null or step.script_ns > self.script_ns)) {
            self.script_entity = step.script_entity;
            self.script_ns = step.script_ns;
        }
        self.frame = step.frame;
        self.memory = step.memory;
        self.steps += step.steps;
    }

    pub fn costMs(self: Sample) f64 {
        return nsToMs(self.costNs());
    }

    pub fn systemNs(self: Sample, system: System) u64 {
        return self.systems[@backingInt(system)];
    }

    pub fn systemMs(self: Sample, system: System) f64 {
        return nsToMs(self.systemNs(system));
    }
};

/// What the monitor found when the window crossed the line.
pub const Verdict = struct {
    /// Which line was crossed: the frame budget, or the memory budget.
    kind: Kind = .frame,
    /// The system with the most time in the over-budget frames (a `frame`
    /// verdict; a `memory` one leaves it at `render` and names a category).
    system: System,
    /// Over-budget frames in the window, and the window's length.
    over: u32,
    window: u32,
    /// Mean cost of the over-budget frames, and the named system's share.
    frame_ms: f64,
    system_ms: f64,
    budget_ms: f64,
    /// The script that was slowest, most expensively, across those frames —
    /// named when `system` is `scripts` — and its mean per over-budget frame.
    script_entity: ?Entity = null,
    script_ms: f64 = 0,
    /// The frame the warning fired on.
    frame: u64 = 0,
    /// A `memory` verdict: the newest over-budget frame's memory, the budget,
    /// and the category holding the most.
    memory: MemoryUsage = .{},
    memory_budget_bytes: u64 = 0,
    memory_category: MemoryCategory = .gpu_textures,

    pub const Kind = enum { frame, memory };

    /// What the warning is about, in one word: the system, or `memory`.
    pub fn subject(self: *const Verdict) []const u8 {
        return switch (self.kind) {
            .frame => self.system.name(),
            .memory => "memory",
        };
    }
};

/// A warning the Session raised: the verdict plus what it could name.
pub const Warning = struct {
    /// Monotonic across Stops and scene loads: how the chat tells a warning it
    /// has shown from one it has not.
    seq: u64 = 0,
    verdict: Verdict,
    /// The offending entity, when one can be named.
    entity: ?Entity = null,
    name_bytes: [max_name_bytes]u8 = @splat(0),
    name_len: u8 = 0,
    detail_bytes: [max_detail_bytes]u8 = @splat(0),
    detail_len: u8 = 0,

    /// The entity's name, or "".
    pub fn name(self: *const Warning) []const u8 {
        return self.name_bytes[0..self.name_len];
    }

    /// What was measured about the offender: `scripts/slow.lua`, `412
    /// particles`, `38 bodies`; "" when nothing more can be said.
    pub fn detail(self: *const Warning) []const u8 {
        return self.detail_bytes[0..self.detail_len];
    }

    pub fn setName(self: *Warning, text: []const u8) void {
        const kept = clip(text, max_name_bytes);
        @memcpy(self.name_bytes[0..kept.len], kept);
        self.name_len = @intCast(kept.len);
    }

    pub fn setDetail(self: *Warning, text: []const u8) void {
        const kept = clip(text, max_detail_bytes);
        @memcpy(self.detail_bytes[0..kept.len], kept);
        self.detail_len = @intCast(kept.len);
    }
};

/// The monitor itself: a ring of samples, the budget, the latch and the
/// warnings. Plain data, no allocation; the Session owns one.
pub const Monitor = struct {
    /// The line (the project's `perf.budget_ms`). Survives `reset`.
    budget_ms: f64 = default_budget_ms,
    /// The memory line (the project's `perf.memory_budget_mb`, in bytes); 0
    /// holds memory to nothing. Survives `reset`.
    memory_budget_bytes: u64 = 0,
    /// False while a caller measures frames that are not a person's play — a
    /// `bench`, a `run_tests` — so they neither fill the graph nor warn.
    enabled: bool = true,
    history: [history_capacity]Sample = @splat(.{}),
    /// Index of the oldest kept sample.
    head: usize = 0,
    /// Samples kept, at most `history_capacity`.
    len: usize = 0,
    /// A warning is out and the window has not recovered yet.
    latched: bool = false,
    /// The same for the memory budget: its own latch, so a game that is both
    /// slow and big warns once about each.
    memory_latched: bool = false,
    warnings: [max_warnings]Warning = undefined,
    warning_count: usize = 0,
    /// The next warning's `seq`. Never reset: see `Warning.seq`.
    next_seq: u64 = 1,
    /// **A window host's frame, open** (`beginHostFrame` .. `endHostFrame`).
    host_frame: ?Sample = null,
    /// It is no measure of the game (`leaveOut`).
    left_out: bool = false,

    /// Forget every frame, the latch and the warnings: a Stop or a scene load.
    /// The budget, `enabled`, the warning numbering and an open host frame
    /// carry over.
    pub fn reset(self: *Monitor) void {
        self.* = .{
            .budget_ms = self.budget_ms,
            .memory_budget_bytes = self.memory_budget_bytes,
            .enabled = self.enabled,
            .next_seq = self.next_seq,
            .host_frame = if (self.host_frame) |open| Sample{ .steps = 0, .frame = open.frame } else null,
            .left_out = self.left_out,
        };
    }

    /// **A window host's frame begins** (docs/TESTING.md → "The perf
    /// monitor"). Until `endHostFrame` the steps it runs are folded into one
    /// sample.
    pub fn beginHostFrame(self: *Monitor) void {
        self.host_frame = .{ .steps = 0 };
        self.left_out = false;
    }

    /// **The frame that ends is not kept**: something was done in it that the
    /// game does not do by itself. Of a window's frame, all its steps.
    pub fn leaveOut(self: *Monitor) void {
        self.left_out = self.host_frame != null;
    }

    /// **A window host's frame ends**: `frame_ns` is everything it did
    /// between two pictures but wait for the swapchain, `render_ns` its
    /// drawing. Null when no frame was open.
    pub fn endHostFrame(self: *Monitor, frame_ns: u64, render_ns: u64) ?Verdict {
        var frame = self.host_frame orelse return null;
        self.host_frame = null;
        if (self.left_out) return null;
        if (frame.steps == 0) {
            // A frame that drew without stepping (a display faster than
            // 60 Hz): the newest step's number and memory.
            if (self.latest()) |newest| {
                frame.frame = newest.frame;
                frame.memory = newest.memory;
            }
        }
        // The render billed to the steps is the frame before's: this one's
        // is the host's own measure.
        frame.systems[@backingInt(System.render)] = render_ns;
        frame.frame_ns = frame_ns;
        return self.observe(frame);
    }

    /// Steps the open host frame has had. 0 without one: every step is a
    /// frame of its own.
    pub fn stepsOfFrame(self: *const Monitor) u32 {
        return if (self.host_frame) |*frame| frame.steps else 0;
    }

    /// Whether a host frame is open: a step's sample is folded into it, not
    /// judged on its own.
    pub fn inHostFrame(self: *const Monitor) bool {
        return self.host_frame != null;
    }

    /// Whether `sample`'s memory is over the memory budget (never, without one).
    pub fn overMemory(self: *const Monitor, sample: Sample) bool {
        return self.memory_budget_bytes > 0 and sample.memory.total() > self.memory_budget_bytes;
    }

    /// Frames in the window whose memory was over the memory budget.
    pub fn memoryOverInWindow(self: *const Monitor) u32 {
        var over: u32 = 0;
        const start = self.len - self.windowLen();
        for (start..self.len) |index| {
            if (self.overMemory(self.at(index).*)) over += 1;
        }
        return over;
    }

    /// **The memory budget's rule, after `observe` took the frame**: the same
    /// window, the same three quarters and the same latch as the frame budget
    /// (a load that spikes for a second never warns; a level that sits over
    /// the line does, once), naming the category holding the most in the
    /// newest frame.
    pub fn observeMemory(self: *Monitor) ?Verdict {
        if (!self.enabled or self.memory_budget_bytes == 0) return null;
        const newest = self.latest() orelse return null;
        const over = self.memoryOverInWindow();
        if (self.memory_latched) {
            if (over <= rearm_frames) self.memory_latched = false;
            return null;
        }
        if (over < warn_frames) return null;
        self.memory_latched = true;
        return .{
            .kind = .memory,
            .system = .render,
            .over = over,
            .window = @intCast(self.windowLen()),
            .frame_ms = 0,
            .system_ms = 0,
            .budget_ms = self.budget_ms,
            .frame = newest.frame,
            .memory = newest.memory,
            .memory_budget_bytes = self.memory_budget_bytes,
            .memory_category = newest.memory.largest(),
        };
    }

    /// The budget in nanoseconds.
    pub fn budgetNs(self: *const Monitor) u64 {
        if (!(self.budget_ms > 0)) return 0;
        return @intFromFloat(self.budget_ms * 1_000_000.0);
    }

    pub fn overBudget(self: *const Monitor, sample: Sample) bool {
        return sample.costNs() > self.budgetNs();
    }

    /// Whether the game alone is over it. What other programs took of a frame
    /// is nobody's in the game, and a warning says who it was.
    fn overByItself(self: *const Monitor, sample: *const Sample) bool {
        return sample.costNs() -| sample.others_ns > self.budgetNs();
    }

    /// The `index`-th kept sample, oldest first.
    pub fn at(self: *const Monitor, index: usize) *const Sample {
        std.debug.assert(index < self.len);
        return &self.history[(self.head + index) % history_capacity];
    }

    /// The newest sample, or null before the first frame.
    pub fn latest(self: *const Monitor) ?*const Sample {
        if (self.len == 0) return null;
        return self.at(self.len - 1);
    }

    /// How many of the kept samples the sustained window covers.
    pub fn windowLen(self: *const Monitor) usize {
        return @min(self.len, window_frames);
    }

    /// Over-budget frames in the window.
    pub fn overInWindow(self: *const Monitor) u32 {
        var over: u32 = 0;
        const start = self.len - self.windowLen();
        for (start..self.len) |index| {
            if (self.overBudget(self.at(index).*)) over += 1;
        }
        return over;
    }

    /// `system`'s mean over the sustained window, in milliseconds (0 before
    /// the first frame).
    pub fn windowMeanMs(self: *const Monitor, system: System) f64 {
        const window = self.windowLen();
        if (window == 0) return 0;
        var total: u64 = 0;
        for (self.len - window..self.len) |index| total += self.at(index).systemNs(system);
        return nsToMs(total) / @as(f64, @floatFromInt(window));
    }

    /// The costliest kept frame, in nanoseconds (what the graph scales to).
    pub fn maxCostNs(self: *const Monitor) u64 {
        var worst: u64 = 0;
        for (0..self.len) |index| worst = @max(worst, self.at(index).costNs());
        return worst;
    }

    /// **Take one frame.** Answers a verdict on the frame the window crosses
    /// the line (and then not again until it has recovered), else null.
    pub fn observe(self: *Monitor, frame: Sample) ?Verdict {
        if (!self.enabled) return null;
        if (self.host_frame) |*open| {
            open.fold(frame);
            return null;
        }
        self.push(frame);
        var over: u32 = 0;
        for (self.len - self.windowLen()..self.len) |index| over += @intFromBool(self.overByItself(self.at(index)));
        if (self.latched) {
            if (over <= rearm_frames) self.latched = false;
            return null;
        }
        if (over < warn_frames) return null;
        self.latched = true;
        return self.judge(over);
    }

    fn push(self: *Monitor, frame: Sample) void {
        if (self.len < history_capacity) {
            self.history[(self.head + self.len) % history_capacity] = frame;
            self.len += 1;
            return;
        }
        self.history[self.head] = frame;
        self.head = (self.head + 1) % history_capacity;
    }

    /// The verdict over the window's over-budget frames.
    fn judge(self: *const Monitor, over: u32) Verdict {
        var sums: [system_count]u64 = @splat(0);
        var cost: u64 = 0;
        // Each over-budget frame names at most one script: at most a window's
        // worth of distinct entities.
        var offenders: [window_frames]Offender = undefined;
        var offender_count: usize = 0;
        const window = self.windowLen();
        const start = self.len - window;
        for (start..self.len) |index| {
            const frame = self.at(index).*;
            if (!self.overByItself(&frame)) continue;
            cost += frame.costNs();
            for (&sums, frame.systems) |*sum, value| sum.* += value;
            const entity = frame.script_entity orelse continue;
            for (offenders[0..offender_count]) |*known| {
                if (known.entity == entity) {
                    known.ns += frame.script_ns;
                    break;
                }
            } else {
                offenders[offender_count] = .{ .entity = entity, .ns = frame.script_ns };
                offender_count += 1;
            }
        }
        // Ties go to the earlier system in `display_order`, so the answer does
        // not depend on the enum's declaration order.
        var dominant: System = display_order[0];
        for (display_order[1..]) |system| {
            if (sums[@backingInt(system)] > sums[@backingInt(dominant)]) dominant = system;
        }
        var script: ?Offender = null;
        for (offenders[0..offender_count]) |candidate| {
            if (script == null or candidate.ns > script.?.ns) script = candidate;
        }
        const frames: f64 = @floatFromInt(@max(over, 1));
        return .{
            .system = dominant,
            .over = over,
            .window = @intCast(window),
            .frame_ms = nsToMs(cost) / frames,
            .system_ms = nsToMs(sums[@backingInt(dominant)]) / frames,
            .budget_ms = self.budget_ms,
            .script_entity = if (script) |found| found.entity else null,
            .script_ms = if (script) |found| nsToMs(found.ns) / frames else 0,
            .frame = if (self.latest()) |newest| newest.frame else 0,
        };
    }

    const Offender = struct { entity: Entity, ns: u64 };

    /// Keep `warning`, numbered; the oldest goes when the list is full.
    /// Returns the stored copy.
    pub fn record(self: *Monitor, warning: Warning) *const Warning {
        if (self.warning_count == max_warnings) {
            std.mem.copyForwards(Warning, self.warnings[0 .. max_warnings - 1], self.warnings[1..max_warnings]);
            self.warning_count -= 1;
        }
        var stored = warning;
        stored.seq = self.next_seq;
        self.next_seq += 1;
        self.warnings[self.warning_count] = stored;
        self.warning_count += 1;
        return &self.warnings[self.warning_count - 1];
    }

    /// The warnings raised since the last Stop or scene load, oldest first.
    pub fn warningList(self: *const Monitor) []const Warning {
        return self.warnings[0..self.warning_count];
    }
};

/// **The warning in one sentence**, the same words everywhere it is read —
/// the log line, the chat card's headline, the agent's prompt:
/// `scripts went over the 16.6 ms budget on 60 of the last 60 frames (21.3
/// ms a frame, scripts 20.9 ms)`.
pub fn writeHeadline(writer: *std.Io.Writer, warning: *const Warning) std.Io.Writer.Error!void {
    const verdict = warning.verdict;
    if (verdict.kind == .memory) {
        // `memory went over the 512.0 MB budget on 45 of the last 60 frames
        // (612.4 MB, GPU textures 480.2 MB)`.
        return writer.print("memory went over the {d:.1} MB budget on {d} of the last {d} frames ({d:.1} MB, {s} {d:.1} MB)", .{
            bytesToMb(verdict.memory_budget_bytes),
            verdict.over,
            verdict.window,
            bytesToMb(verdict.memory.total()),
            verdict.memory_category.label(),
            bytesToMb(verdict.memory.of(verdict.memory_category)),
        });
    }
    try writer.print("{s} went over the {d:.1} ms budget on {d} of the last {d} frames ({d:.1} ms a frame, {s} {d:.1} ms)", .{
        verdict.system.name(),
        verdict.budget_ms,
        verdict.over,
        verdict.window,
        verdict.frame_ms,
        verdict.system.name(),
        verdict.system_ms,
    });
}

/// **Who**, in one line: `Tower · scripts/slow.lua`, `Sparks · 4096
/// particles`, `38 bodies`; "" when nothing can be named.
pub fn writeOffender(writer: *std.Io.Writer, warning: *const Warning) std.Io.Writer.Error!void {
    const name = warning.name();
    const detail = warning.detail();
    if (name.len > 0) try writer.writeAll(name);
    if (name.len > 0 and detail.len > 0) try writer.writeAll(" · ");
    if (detail.len > 0) try writer.writeAll(detail);
}

pub fn nsToMs(nanoseconds: u64) f64 {
    return @as(f64, @floatFromInt(nanoseconds)) / 1_000_000.0;
}

/// Bytes as mebibytes (the unit `memory_budget_mb` is in).
pub fn bytesToMb(bytes: u64) f64 {
    return @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
}

/// A memory budget in mebibytes as bytes (0 when there is none).
pub fn mbToBytes(megabytes: f64) u64 {
    if (!(megabytes > 0)) return 0;
    return @intFromFloat(megabytes * 1024.0 * 1024.0);
}

/// `text` cut to at most `max` bytes on a code-point boundary.
fn clip(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var cut = max;
    while (cut > 0 and (text[cut] & 0xC0) == 0x80) cut -= 1;
    return text[0..cut];
}

test {
    _ = @import("perf_tests.zig");
}
