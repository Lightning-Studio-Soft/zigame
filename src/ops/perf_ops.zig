//! **The perf monitor's half of the `Session`** (docs/TESTING.md → "The perf
//! monitor"): what every stepped frame hands the
//! monitor, what a sustained breach becomes once the world is asked who did
//! it, and the three ops over it — `get_perf`, `get_perf_settings`,
//! `set_perf_settings`. `Session` wires them into its vtable and its tick;
//! the editor's overlay, its chat card, the CLI and the MCP tools are all one
//! of these calls or read the same monitor.
const std = @import("std");
const gpu_times = @import("gpu_times.zig");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const frame_history_ops = @import("frame_history_ops.zig");
const harness = @import("../harness/harness.zig");
const components = @import("../components/mod.zig");
const particles = @import("../particles/particles.zig");
const manifest_mod = @import("../project/manifest.zig");
const perf_settings = @import("../project/perf_settings.zig");
const project_mod = @import("../project/project.zig");
const log = @import("../util/log.zig").scoped(.perf);

const Session = ops_mod.Session;
const perf = harness.perf;
const bench = harness.bench;
const Entity = api.Entity;
const Allocator = std.mem.Allocator;
const bench_mod = harness.bench;
const perf_mod = harness.perf;

/// The budget `project.json` names, or the default.
pub fn budgetOf(project: *const project_mod.Project) f64 {
    const settings = project.manifest().perf orelse return perf_settings.default_budget_ms;
    return settings.budget_ms;
}

/// What effects may take of the graphics card's time in one picture, in
/// milliseconds; 0 is no limit.
pub fn effectsBudgetOf(project: *const project_mod.Project) f32 {
    const settings: perf_settings.Settings = project.manifest().perf orelse .{};
    return @floatCast(settings.effectsMs());
}

/// The memory budget `project.json` names, in bytes; 0 when it names none.
pub fn memoryBudgetOf(project: *const project_mod.Project) u64 {
    const settings = project.manifest().perf orelse return 0;
    return perf.mbToBytes(settings.memory_budget_mb orelse 0);
}

/// **Where the session's memory is right now**, by `perf.MemoryCategory`:
/// what the renderer last reported with a render (`Session.noteRender` —
/// textures and meshes live on the GPU, where only the renderer can count
/// them), the world's storage, the Lua heap every script shares and the
/// audio engine's decoded clips. No allocation; a walk over the component
/// stores and the playing sounds.
pub fn memoryUsage(session: *const Session) perf.MemoryUsage {
    var usage: perf.MemoryUsage = .{};
    usage.set(.gpu_textures, session.render_stats.texture_bytes);
    usage.set(.meshes, session.render_stats.mesh_bytes);
    usage.set(.ecs, session.world.storageBytes());
    if (session.scripts) |scripts| usage.set(.lua, scripts.limiter.used);
    if (session.audio) |sound| usage.set(.audio, sound.memoryBytes());
    return usage;
}

/// **One stepped frame, as the monitor keeps it**: the slices the tick just
/// measured (still in `timings.current`, so it is taken BEFORE `endFrame`),
/// the render the host billed to this frame, the tick's own length, the
/// frame's allocations and the script that cost the most in it.
pub fn sampleFrame(session: *const Session, frame: u64, tick_ns: u64) perf.Sample {
    var sample: perf.Sample = .{
        .frame = frame,
        .systems = session.timings.current,
        .tick_ns = tick_ns,
        .allocations = session.timings.frame_allocations,
    };
    if (session.scripts) |scripts| {
        if (scripts.slowest()) |slowest| {
            sample.script_entity = slowest.entity;
            sample.script_ns = slowest.ns;
        }
    }
    if (session.perf.enabled) sample.memory = memoryUsage(session);
    return sample;
}

/// Hand the monitor a frame; a verdict — the frame budget's, the memory
/// budget's, or both — becomes a warning.
pub fn observe(session: *Session, sample: perf.Sample) void {
    if (session.perf.observe(sample)) |verdict| raise(session, verdict);
    // A host frame still open is judged whole, at its end.
    if (session.perf.inHostFrame()) return;
    if (session.perf.observeMemory()) |verdict| raise(session, verdict);
}

/// **Name who did it**, keep the warning and say it once in the log.
fn raise(session: *Session, verdict: perf.Verdict) void {
    var warning = perf.Warning{ .verdict = verdict };
    attribute(session, &warning);
    const stored = session.perf.record(warning);
    var line_buffer: [320]u8 = undefined;
    var line = std.Io.Writer.fixed(&line_buffer);
    perf.writeHeadline(&line, stored) catch {};
    if (stored.name().len > 0 or stored.detail().len > 0) {
        line.writeAll(" — ") catch {};
        perf.writeOffender(&line, stored) catch {};
    }
    log.warn("{s}", .{line.buffered()});
}

/// What can be said about the offender, system by system. The monitor names
/// the system; only the world knows which entity was behind it.
pub fn attribute(session: *Session, warning: *perf.Warning) void {
    const world = &session.world;
    var detail_buffer: [perf.max_detail_bytes]u8 = undefined;
    if (warning.verdict.kind == .memory) {
        // No one entity holds a category; the split is what can be said.
        const usage = warning.verdict.memory;
        var memory_buffer: [perf.max_detail_bytes]u8 = undefined;
        warning.setDetail(std.fmt.bufPrint(&memory_buffer, "textures {d:.1} · meshes {d:.1} · ECS {d:.1} · Lua {d:.1} · audio {d:.1} MB", .{
            perf.bytesToMb(usage.of(.gpu_textures)),
            perf.bytesToMb(usage.of(.meshes)),
            perf.bytesToMb(usage.of(.ecs)),
            perf.bytesToMb(usage.of(.lua)),
            perf.bytesToMb(usage.of(.audio)),
        }) catch "");
        return;
    }
    switch (warning.verdict.system) {
        // The script that was the slowest, most expensively, across the slow
        // frames (`ScriptRuntime.slowest`, one per frame).
        .scripts => {
            const entity = warning.verdict.script_entity orelse return;
            warning.entity = entity;
            warning.setName(world.getName(entity) orelse "");
            const path = if (world.getComponent(entity, components.ScriptComponent)) |script| script.getPath() else "";
            warning.setDetail(std.fmt.bufPrint(&detail_buffer, "{s}{s}{d:.1} ms a frame", .{
                path,
                if (path.len > 0) " · " else "",
                warning.verdict.script_ms,
            }) catch path);
        },
        // The emitter with the most live particles right now.
        .particles => {
            var busiest: ?Entity = null;
            var most: u32 = 0;
            for (world.entitiesWith(components.ParticleEmitter)) |entity| {
                const alive = particles.system.aliveCount(world, entity);
                if (busiest == null or alive > most) {
                    busiest = entity;
                    most = alive;
                }
            }
            const entity = busiest orelse return;
            warning.entity = entity;
            warning.setName(world.getName(entity) orelse "");
            warning.setDetail(std.fmt.bufPrint(&detail_buffer, "{d} particles", .{most}) catch "");
        },
        // No single body is "the slow one" in a broad phase; the count is
        // what moves the cost.
        .physics => {
            const bodies = world.entitiesWith(components.RigidBody).len;
            // Who finds their own way walks in the same lap of the clock.
            const walkers = if (session.nav.isNeeded(world)) world.entitiesWith(components.NavAgent).len else 0;
            const text = if (walkers == 0)
                std.fmt.bufPrint(&detail_buffer, "{d} rigid bodies", .{bodies})
            else
                std.fmt.bufPrint(&detail_buffer, "{d} rigid bodies · {d:.1} ms a tick of it navigation, {d} agents", .{ bodies, @as(f64, @floatFromInt(session.nav.time.last_ns)) / 1e6, walkers });
            warning.setDetail(text catch "");
        },
        // The mesh with the most triangles, when there is one still in the
        // world, and the frame's counts either way.
        .render => {
            const stats = session.render_stats;
            if (stats.heaviest_entity) |entity| {
                if (world.isAlive(entity)) {
                    warning.entity = entity;
                    warning.setName(world.getName(entity) orelse "");
                    warning.setDetail(std.fmt.bufPrint(&detail_buffer, "{d} of {d} triangles · {d} draw calls", .{
                        stats.heaviest_triangles,
                        stats.triangles,
                        stats.draw_calls,
                    }) catch "");
                    return;
                }
            }
            warning.setDetail(std.fmt.bufPrint(&detail_buffer, "{d} draw calls · {d} triangles", .{ stats.draw_calls, stats.triangles }) catch "");
        },
        .animation => warning.setDetail(std.fmt.bufPrint(&detail_buffer, "{d} animators", .{
            world.entitiesWith(components.Animator).len,
        }) catch ""),
        .ui => if (session.screens.front()) |front| {
            warning.setDetail(std.fmt.bufPrint(&detail_buffer, "screen {s}", .{front.name()}) catch "");
        },
        // The crowd with the most live units.
        .crowd => {
            var busiest: ?Entity = null;
            var most: u32 = 0;
            for (session.crowds.instances.values()) |instance| {
                const alive = instance.sim.aliveCount();
                if (busiest == null or alive > most) {
                    busiest = instance.entity;
                    most = alive;
                }
            }
            const entity = busiest orelse return;
            warning.entity = entity;
            warning.setName(world.getName(entity) orelse "");
            warning.setDetail(std.fmt.bufPrint(&detail_buffer, "{d} units", .{most}) catch "");
        },
        .behaviours, .audio => {},
    }
}

// ─── The ops ────────────────────────────────────────────────────────────────

/// `get_perf`: the monitor and the accumulator as they stand, measuring
/// nothing. Strings are copied, so a caller on another thread (the mailbox)
/// owns what it got. Free with `freePerfResult`.
pub fn getPerf(session: *const Session, allocator: Allocator) api.Error!api.PerfResult {
    const timings = &session.timings;
    const monitor = &session.perf;
    const systems = try allocator.alloc(api.PerfSystem, perf.system_count);
    errdefer allocator.free(systems);
    const newest = monitor.latest();
    inline for (@typeInfo(perf.System).@"enum".field_names, 0..) |field_name, index| {
        const system = @field(perf.System, field_name);
        systems[index] = .{
            .name = field_name,
            .ms_per_frame = timings.msPerFrame(system),
            .last_ms = if (newest) |sample| sample.systemMs(system) else 0,
            .window_ms = monitor.windowMeanMs(system),
        };
    }
    const list = monitor.warningList();
    const warnings = try allocator.alloc(api.PerfWarning, list.len);
    var filled: usize = 0;
    errdefer {
        for (warnings[0..filled]) |warning| freeWarning(allocator, warning);
        allocator.free(warnings);
    }
    for (list) |*warning| {
        warnings[filled] = try copyWarning(allocator, warning);
        filled += 1;
    }
    return .{
        .budget_ms = monitor.budget_ms,
        .playing = session.play_state == .playing,
        .frames = timings.frames,
        .ms_per_frame = timings.frameMs(),
        .worst_frame_ms = timings.worstFrameMs(),
        .last_frame_ms = if (newest) |sample| sample.costMs() else 0,
        .window_frames = @intCast(monitor.windowLen()),
        .over_budget_frames = monitor.overInWindow(),
        .systems = systems,
        .entities = timings.entities,
        .draw_calls = session.render_stats.draw_calls,
        .triangles = session.render_stats.triangles,
        .allocations_per_frame = timings.allocationsPerFrame(),
        .memory_bytes = session.counting.live_bytes,
        .peak_memory_bytes = session.counting.peak_bytes,
        .memory = memoryUsage(session).bytes,
        .memory_budget_bytes = monitor.memory_budget_bytes,
        .memory_over_frames = monitor.memoryOverInWindow(),
        .gpu = try gpu_times.collect(allocator, &session.gpu_timings),
        .effects = session.effects.costs,
        .warnings = warnings,
        .crowd_meshes = session.render_stats.crowd_meshes,
        .crowd_lod_meshes = session.render_stats.crowd_lod_meshes,
        .crowd_cards = session.render_stats.crowd_cards,
        .crowd_culled = session.render_stats.crowd_culled,
        .crowd_occluded = session.render_stats.crowd_occluded,
        .textures = session.render_stats.textures,
    };
}

fn copyWarning(allocator: Allocator, warning: *const perf.Warning) error{OutOfMemory}!api.PerfWarning {
    const name = try allocator.dupe(u8, warning.name());
    errdefer allocator.free(name);
    const detail = try allocator.dupe(u8, warning.detail());
    errdefer allocator.free(detail);
    var summary: std.Io.Writer.Allocating = .init(allocator);
    errdefer summary.deinit();
    perf.writeHeadline(&summary.writer, warning) catch return error.OutOfMemory;
    const verdict = warning.verdict;
    return .{
        .seq = warning.seq,
        .frame = verdict.frame,
        .system = verdict.subject(),
        .frame_ms = verdict.frame_ms,
        .system_ms = verdict.system_ms,
        .budget_ms = verdict.budget_ms,
        .over_frames = verdict.over,
        .window_frames = verdict.window,
        .entity = warning.entity,
        .entity_name = name,
        .detail = detail,
        .summary = try summary.toOwnedSlice(),
    };
}

fn freeWarning(allocator: Allocator, warning: api.PerfWarning) void {
    allocator.free(warning.entity_name);
    allocator.free(warning.detail);
    allocator.free(warning.summary);
}

/// Release a `get_perf` answer.
pub fn freePerfResult(allocator: Allocator, result: api.PerfResult) void {
    allocator.free(result.systems);
    if (result.gpu) |gpu| gpu_times.free(allocator, gpu);
    for (result.warnings) |warning| freeWarning(allocator, warning);
    allocator.free(result.warnings);
}

/// `get_perf_settings`: `project.json`'s `perf` with the default filled in.
pub fn getSettings(session: *const Session, allocator: Allocator) api.Error![]u8 {
    const bytes = session.project.readFile(allocator, manifest_mod.file_name, manifest_mod.max_bytes) catch return error.IoFailed;
    defer allocator.free(bytes);
    const parsed = manifest_mod.parse(allocator, bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidField,
    };
    defer parsed.deinit();
    const value: perf_settings.Settings = parsed.value.perf orelse .{};
    return value.json(allocator);
}

/// `set_perf_settings`: validate the patch against the whole manifest, write
/// it atomically, and move the live line at once — while playing too, since
/// the budget changes nothing about the simulation.
pub fn setSettings(session: *Session, json: []const u8) api.Error!void {
    const allocator = session.allocator;
    const patch = perf_settings.manifestPatch(allocator, json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.err("set_perf_settings: expected {s}", .{perf_settings.patch_text});
            return error.InvalidField;
        },
    };
    defer allocator.free(patch);
    const candidate = session.project.manifestWithPatch(allocator, patch) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidManifest, error.InvalidManifestKey => error.InvalidField,
        else => error.IoFailed,
    };
    defer allocator.free(candidate);
    const parsed = manifest_mod.parse(allocator, candidate) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.err("set_perf_settings: {s}", .{perf_settings.limits_text});
            return error.InvalidField;
        },
    };
    defer parsed.deinit();
    const settings: perf_settings.Settings = parsed.value.perf orelse .{};
    session.project.replaceManifest(candidate) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidManifest => error.InvalidField,
        else => error.IoFailed,
    };
    session.perf.budget_ms = settings.budget_ms;
    session.perf.memory_budget_bytes = perf.mbToBytes(settings.memory_budget_mb orelse 0);
    session.effects.budget_ms = @floatCast(settings.effectsMs());
    log.info("budgets saved to {s}", .{manifest_mod.file_name});
}

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

// ─── Performance (docs/TESTING.md → "The perf monitor") ─────────────

/// The clock frame times are read from (see `perf_clock`).
pub fn perfClock(self: *const Session) bench_mod.Clock {
    return self.perf_clock orelse .{ .real = self.io };
}

/// What times the parts of a system's slice (`harness/parts.zig`).
pub fn partTiming(self: *Session) harness.parts.Timing {
    return .{ .parts = &self.parts, .allocator = self.host_allocator, .clock = self.perfClock() };
}

/// Pictures a host has drawn since the last frame, whose time
/// `SystemTimings.addRender` holds too: how many, what they took, and what
/// painting the game's screens took of them.
pub const Billed = struct { pictures: u32 = 0, render_ns: u64 = 0, screens_ns: u64 = 0 };

/// They are this frame's.
pub fn takeBilled(self: *Session, sample: *perf_mod.Sample) void {
    sample.pictures += self.billed.pictures;
    sample.screens_ns += self.billed.screens_ns;
    self.billed = .{};
}

/// What painting the game's screens took of the picture just drawn: told
/// once, so that a picture without any has none.
pub fn takeScreensDrawn(self: *Session) u64 {
    defer self.screens_drawn_ns = 0;
    return self.screens_drawn_ns;
}

/// The clock the work of a frame is read from: `perfClock`, without what
/// other programs had the processor for while a bench measures
/// (`bench_ops.zig`).
pub fn workClock(self: *const Session) bench_mod.Clock {
    return self.work_clock orelse self.perfClock();
}

/// Time this session's frames and scripts on `clock` (null: the real
/// one). A test's seam: with a virtual clock a frame's cost, the budget
/// line and a warning are exact numbers on any machine.
pub fn setPerfClock(self: *Session, clock: ?bench_mod.Clock) void {
    self.perf_clock = clock;
    if (self.scripts) |scripts| scripts.clock = clock;
}

/// Whether this session's frame times may fail a compare: a test's
/// virtual clock is exact wherever it runs; the real one follows
/// `bench.timingTrust` (not on CI, not with ZIGAME_NO_PERF_ASSERTS).
pub fn timingTrust(self: *const Session) bench_mod.TimingTrust {
    return if (self.perf_clock != null) .trusted else bench_mod.timingTrust();
}

/// Say which GPU this host renders on (a bench baseline's header).
pub fn setHostGpu(self: *Session, name: []const u8, driver: []const u8) void {
    self.host_gpu.set(name);
    self.host_gpu_driver.set(driver);
}

/// **A window host's frame begins** (docs/TESTING.md → "The perf monitor"):
/// the steps until `endHostFrame` are one frame to the monitor, however many
/// the frame owed.
pub fn beginHostFrame(self: *Session) void {
    self.perf.beginHostFrame();
}

/// **…and ends**, measured by the host: everything it did between two
/// pictures but wait for the swapchain (`frame_ns`), and its drawing
/// (`render_ns`). A frame while the game is not playing is not judged.
pub fn endHostFrame(self: *Session, frame_ns: u64, render_ns: u64) void {
    endFrame(self, frame_ns, render_ns, self.play_state == .playing);
}

fn endFrame(self: *Session, frame_ns: u64, render_ns: u64, played: bool) void {
    const picture_others_ns = frame_history_ops.takePicture(self);
    if (!played) {
        self.perf.host_frame = null;
        return;
    }
    if (self.perf.host_frame) |*frame| {
        frame.others_ns += picture_others_ns;
        frame.picture_others_ns += picture_others_ns;
        takeBilled(self, frame);
    }
    if (self.perf.endHostFrame(frame_ns, render_ns)) |verdict| raise(self, verdict);
    if (self.perf.left_out) return frame_history_ops.leftOut(self);
    if (self.perf.observeMemory()) |verdict| raise(self, verdict);
    frame_history_ops.hostFrameEnded(self);
    // Play ended in it, and the monitor begins again with the next.
    if (self.play_state == .stopped) self.perf.reset();
}

/// **…and ends, in the editor**, whose window does much that is no part of the
/// game. The frame is the steps it ran, with a level they loaded
/// (`stepped_ns`), and the picture its pane drew of them. `played`: the game
/// was playing when they began. In the editor a level that is loaded ends
/// play, and that frame is the last of the game that was played.
pub fn endPreviewFrame(self: *Session, stepped_ns: u64, played: bool) void {
    if (!self.perf.inHostFrame()) return;
    const render_ns = self.billed.render_ns;
    endFrame(self, stepped_ns + render_ns, render_ns, played);
}

/// **The host rendered a frame** (the editor's preview, `zigame run`'s
/// window): its CPU time is billed to the frame that is open, or without one
/// to the next the tick closes — the `render` system of `timings` and of the
/// perf monitor — and its counts are kept for the overlay. Only while
/// PLAYING: a stopped or paused editor renders every display frame and ticks
/// none, and those renders would all land on the first frame after Play.
pub fn noteRender(self: *Session, stats: perf_mod.RenderStats) void {
    self.render_stats = stats;
    // The renderer's own frame: added up now, not kept past this call.
    if (stats.gpu) |frame| self.gpu_timings.note(frame);
    self.host_times_gpu = stats.gpu != null;
    self.render_stats.gpu = null;
    self.timings.draw_calls = stats.draw_calls;
    const screens_ns = takeScreensDrawn(self);
    if (self.play_state != .playing) return;
    self.timings.addRender(stats.ns);
    self.billed.pictures += 1;
    self.billed.render_ns += stats.ns;
    self.billed.screens_ns += screens_ns;
    notePictureWork(self, &stats.work);
    frame_history_ops.pictureEnds(self);
}

/// What of the picture just drawn is timed for itself (`picture_work.zig`).
pub fn notePictureWork(self: *Session, work: *const harness.picture_work.Times) void {
    self.picture_parts.beginStep(false);
    for (std.enums.values(harness.parts.Kind)) |kind| {
        const ns = work.get(kind);
        if (ns != 0) self.picture_parts.add(self.host_allocator, kind, "", ns);
    }
    self.picture_parts.endStep();
}

/// The `getPerf` op: `Session.ops()` calls it through the vtable.
pub fn opGetPerf(ctx: *anyopaque, allocator: Allocator) api.Error!api.PerfResult {
    return getPerf(from(ctx), allocator);
}

/// The `getPerfSettings` op: `Session.ops()` calls it through the vtable.
pub fn opGetPerfSettings(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
    return getSettings(from(ctx), allocator);
}

/// The `setPerfSettings` op: `Session.ops()` calls it through the vtable.
pub fn opSetPerfSettings(ctx: *anyopaque, json: []const u8) api.Error!void {
    return setSettings(from(ctx), json);
}
