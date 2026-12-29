//! **"Why is it slow?", asked of a game** (docs/TESTING.md → "Why is it
//! slow?"): what a session and its renderer measured, as the facts
//! `harness/frame_report.zig` judges.
//!
//! Two answers:
//!
//! - **As it plays** (`frames` 0, no replay): what the session measured on its
//!   way. The game is not run for it. Its picture is drawn a few times out of
//!   sight when nobody is timing the graphics card.
//! - **A run** (`frames`, or a replay): the game played twice, in a session
//!   nobody sees (`replay_run.zig`). The first time finds its slowest second,
//!   drawing as it goes. A run from the same start is the same run, so the
//!   second goes back there, measures it, draws that moment with and without
//!   what could be behind it (`frame_trial.zig`), and sees which lines the
//!   dearest scripts are in.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const replay_run = @import("replay_run.zig");
const report_run = @import("report_run.zig");
const frame_trial = @import("frame_trial.zig");
const frame_history_ops = @import("frame_history_ops.zig");
const perf_ops = @import("perf_ops.zig");
const memory_report_ops = @import("memory_report_ops.zig");
const held_shapes = @import("../physics/held_shapes.zig");
const components = @import("../components/mod.zig");
const shown_shapes = @import("../animation/shown_shapes.zig");
const particles = @import("../particles/particles.zig");
const harness = @import("../harness/harness.zig");
const Window = @import("../harness/frame_window.zig").Window;
const words = @import("../harness/frame_report_words.zig");
const parts = harness.parts;

const log = @import("../util/log.zig").scoped(.ops);
const report = harness.frame_report;
const bench = harness.bench;
const Allocator = std.mem.Allocator;
const Entity = api.Entity;
const Session = ops_mod.Session;
const World = @import("../ecs/world.zig").World;
const ScriptRuntime = @import("../scripting/runtime.zig").ScriptRuntime;
const Replay = harness.replay.Replay;
const Run = report_run.Run;
const History = harness.frame_history.History;

/// The stretch a run measures: a second of the game.
const window_frames = harness.perf.window_frames;

/// Pictures drawn on the way to the slowest second, at most: a long replay
/// draws one frame in several.
const most_pictures = 1200;

/// Pictures drawn before the one of a frame that is played again.
const warm_pictures = 8;

/// How often what stood out is played again, for as long as it is slow. On a
/// busy computer one frame in fifty waits for a thread that was not let run,
/// so of a few hundred some do it twice, and hardly any three times.
const most_replays = 2;

/// A second this much slower than the run's middle one is where to look. Any
/// is as good as another when none is; the last one it is then.
const stands_out = 1.15;

/// Frames of a run the scripts' lines are watched for, each several times
/// slower. As a game plays, `findItsLine`.
const line_frames = 10;

/// What is tried without: more takes longer than anyone waits.
const most_lights_tried = 4;
const most_models_tried = 5;
const most_looks_tried = 2;

/// Script files a report is made from one by one, the dearest.
const most_scripts = 24;

fn fail(comptime what: []const u8, detail: []const u8, mapped: api.Error) api.Error {
    log.err(what ++ ": {s}", .{detail});
    return mapped;
}

/// The `perfReport` op: `Session.ops()` calls it through the vtable.
pub fn opPerfReport(ctx: *anyopaque, allocator: Allocator, request: api.PerfReportRequest) api.Error!api.PerfReport {
    const self: *Session = @ptrCast(@alignCast(ctx));
    if (request.frames > api.max_bench_frames) return fail("perf", "at most 36000 frames", error.InvalidField);
    if (request.width > api.max_render_side or request.height > api.max_render_side) {
        return fail("perf", "the picture is at most 8192 pixels on a side (the GPU's texture limit)", error.InvalidField);
    }
    const holder = try api.newArena(allocator);
    errdefer api.freeArena(holder);
    const arena = holder.allocator();
    var scratch: std.heap.ArenaAllocator = .init(self.host_allocator);
    defer scratch.deinit();
    if (request.frames != 0 or request.replay.len != 0) return .{ .arena = holder, .report = try run(self, arena, scratch.allocator(), &request) };
    if (request.frame) |number| {
        return .{ .arena = holder, .report = try frame_history_ops.openFrame(arena, self.frame_history, number, perf_ops.budgetOf(&self.project)) };
    }
    const found = try report.judge(arena, &try live(self, arena, request.only_look, 0));
    // For whoever asks again: the game itself is not stepped for them.
    if (!request.only_look) _ = try findItsLine(self, &found);
    return .{ .arena = holder, .report = found };
}

/// The report of a game as it plays, with nothing done for it, and with the
/// stutters of the frames from `place` in the history on.
pub fn lookSince(self: *Session, arena: Allocator, place: u64) api.Error!report.Report {
    return report.judge(arena, &try live(self, arena, true, place));
}

/// **Have the line looked for that the script which leads spends its time
/// on**, when nobody knows it yet. From its next call on the script's lines
/// are watched, which takes several times as long, until it has done what it
/// does in a frame. Those frames are in none of the numbers a report has.
/// What comes before it now and then does not count: a frame that stood out,
/// and other programs. True: asked again soon, the report names the line.
pub fn findItsLine(self: *Session, found: *const report.Report) error{OutOfMemory}!bool {
    const first = for (found.findings) |*finding| {
        if (finding.kind != .hitch and finding.kind != .other_programs) break finding;
    } else return false;
    if (first.kind != .script or first.side != .cpu or first.line != null or self.play_state == .stopped) return false;
    const scripts = self.scripts orelse return false;
    return scripts.lookForLinesOf(first.name, @intFromFloat(first.ms * std.time.ns_per_ms));
}

// ─── As it plays ───────────────────────────────────────────────────────────

/// `since`: the place in the history its stutters are told from.
fn live(self: *Session, arena: Allocator, only_look: bool, since: u64) api.Error!report.Facts {
    const monitor = &self.perf;
    const width = std.math.clamp(self.ui_width, 1, api.max_render_side);
    const height = std.math.clamp(self.ui_height, 1, api.max_render_side);
    const samples = try arena.alloc(harness.perf.Sample, monitor.windowLen());
    for (samples, monitor.len - samples.len..) |*sample, index| sample.* = monitor.at(index).*;
    const window = Window.of(samples, monitor.len == samples.len, perf_ops.budgetOf(&self.project));
    if (window.frames == 0) return .{ .budget_ms = perf_ops.budgetOf(&self.project), .width = width, .height = height };
    if (!only_look) timeThisMoment(self, width, height);
    const picture: report.Picture = if (self.renderer) |renderer| renderer.describeFrame(arena, self, width, height) catch .{} else .{};
    var facts = try gather(arena, self, &.{ .picture = &picture, .source = .live, .window = &window, .width = width, .height = height });
    // Who holds the memory is a walk over all of it, scripts and all: not for
    // whoever only looks, and not of a game that keeps its budget.
    if (!only_look and overMemory(&facts)) facts.held = try memory_report_ops.whoHolds(arena, self, self.renderer, width, height, 0);
    if (self.frame_history) |history| facts.hitches = try frame_history_ops.tellSince(arena, history, since);
    if (self.scripts) |scripts| try nameLines(arena, scripts, &facts);
    return facts;
}

fn overMemory(facts: *const report.Facts) bool {
    return if (facts.memory_budget_bytes) |budget| facts.memory_bytes > budget else false;
}

/// Have the graphics card's side of the moment the game is at, when its host
/// is not timing its pictures (`Session.host_times_gpu`), or has just begun.
fn timeThisMoment(self: *Session, width: u32, height: u32) void {
    if (self.play_state == .stopped or hostTimes(self)) return;
    const renderer = self.renderer orelse return;
    if (renderer.vtable.renderFrame == null) return;
    const found = report_run.quickestPicture(self, renderer, width, height) catch |err| return log.warn("perf: the picture was not timed: {s}", .{@errorName(err)});
    self.gpu_timings.reset();
    if (found) |*frame| self.gpu_timings.note(frame);
    // Its screens are no picture of the host's.
    _ = perf_ops.takeScreensDrawn(self);
}

/// Whether the host has timed more pictures than may have been drawn cold.
fn hostTimes(self: *const Session) bool {
    return self.host_times_gpu and self.gpu_timings.frames > harness.steady.first_frames;
}

// ─── A run ─────────────────────────────────────────────────────────────────

fn run(self: *Session, arena: Allocator, scratch: Allocator, request: *const api.PerfReportRequest) api.Error!report.Report {
    var recording: ?Replay = if (request.replay.len == 0) null else try replay_run.read("perf", self, request.replay, request.allow_outside_project);
    defer if (recording) |*recorded| recorded.deinit();
    const recorded: ?*const Replay = if (recording) |*found| found else null;
    const length = report_run.lengthOf(request.frames, recorded);

    // The physics engines count every world of this process as one.
    const others_physics = held_shapes.heapBytes() orelse 0;
    var game = try Run.open(self, .of(request, recorded));
    defer game.deinit();
    try frame_history_ops.keep(game.session);
    game.session.frame_history.?.by_hand = true;
    const slowest = try findSlowest(&game, scratch, length);
    frame_history_ops.pictureDrawn(game.session, 0, false);
    const history = frame_history_ops.take(game.session).?;
    defer history.destroy(self.host_allocator);
    try playAgain(&game, history, length, request.frame);
    if (request.frame) |number| return frame_history_ops.openFrame(arena, history, number, perf_ops.budgetOf(&self.project));
    const hitches = try frame_history_ops.tell(arena, history);

    const first = slowest.end -| window_frames;
    var facts = try lookAt(&game, arena, scratch, first, slowest.end);
    if (overMemory(&facts)) facts.held = try memory_report_ops.whoHolds(arena, game.session, game.renderer, game.width, game.height, others_physics);
    facts.worst_ms = slowest.longest(history);
    facts.stretch = .{ .first = first, .last = slowest.end - 1, .of = length };
    facts.hitches = hitches;
    return report.judge(arena, &facts);
}

const Slowest = struct {
    /// The frame its slowest second ends with.
    end: u64,
    /// The longest frame for each picture, and the steps between two of them.
    longest_ns: []const u64,
    stride: u64,

    /// The longest of them all that nothing else held up.
    fn longest(self: *const Slowest, history: *const History) f64 {
        var most: u64 = 0;
        for (self.longest_ns, 0..) |ns, index| if (!history.heldUpIn(index * self.stride, self.stride)) {
            most = @max(most, ns);
        };
        return msOf(most);
    }
};

/// Steps from one picture of a run to the next.
fn strideOf(length: u64) u64 {
    return @max(1, length / most_pictures);
}

/// **The frames that stood out, played again**, with the pictures they had
/// and a few before them, so that nothing is cold. A run is the same every
/// time: a frame that is quick then was held up, and the game is not why.
fn playAgain(again: *Run, history: *History, length: u64, only: ?u64) api.Error!void {
    for (0..most_replays) |_| {
        if (history.nextDoubt(0, only) == null) return;
        try replay(again, history, length, only);
    }
}

fn replay(again: *Run, history: *History, length: u64, only: ?u64) api.Error!void {
    const session = again.session;
    try frame_history_ops.keep(session);
    const second = session.frame_history.?;
    second.by_hand = true;
    defer if (frame_history_ops.take(session)) |taken| taken.destroy(session.host_allocator);
    try again.begin();
    try again.warmUp();
    const stride = strideOf(length);
    while (history.nextDoubt(again.frame, only)) |doubt| {
        while (again.frame <= doubt.last_place) {
            if (again.frame <= doubt.first_place) second.expectAsBefore(doubt);
            const near = again.frame + warm_pictures * stride >= doubt.first_place;
            _ = try again.step();
            if (near and (again.frame % stride == 0 or again.frame == length)) _ = try again.draw();
        }
        frame_history_ops.pictureDrawn(session, 0, false);
        history.settle(doubt, second, perf_ops.budgetOf(&session.project));
    }
}

/// Play `length` frames, and say which second of them was the slowest. One
/// long frame does not make it that: it is told as a stutter.
fn findSlowest(first: *Run, scratch: Allocator, length: u64) api.Error!Slowest {
    try first.begin();
    try first.warmUp();
    const stride = strideOf(length);
    // What one picture owes of the steps that were played for it.
    const owed = report.stepsOwed(perf_ops.budgetOf(&first.session.project));
    var costs: std.ArrayList(u64) = .empty;
    var longest: std.ArrayList(u64) = .empty;
    while (first.frame < length) {
        var ticks_ns: u64 = 0;
        var slowest_tick_ns: u64 = 0;
        const steps: usize = @intCast(@min(stride, length - first.frame));
        for (0..steps) |_| {
            const tick_ns = try first.step();
            ticks_ns += tick_ns;
            slowest_tick_ns = @max(slowest_tick_ns, tick_ns);
        }
        const drawing = try first.draw();
        const gpu_ns = drawing.gpu_ns orelse 0;
        const step_ns = ticks_ns / steps;
        try longest.append(scratch, @max(slowest_tick_ns + step_ns * (owed - 1) + drawing.cpu_ns, gpu_ns));
        try costs.append(scratch, @max(step_ns * owed + drawing.cpu_ns, gpu_ns));
    }
    const span: usize = @intCast(std.math.clamp(window_frames / stride, 1, costs.items.len));
    const seconds = try scratch.alloc(f64, costs.items.len - span + 1);
    var counts: [harness.steady.frames]bool = undefined;
    var dearest: usize = 0;
    for (seconds, 0..) |*second, start| {
        const frames = costs.items[start..][0..span];
        harness.steady.mark(frames, start == 0, counts[0..span]);
        second.* = harness.steady.mean(frames, counts[0..span]);
        if (second.* > seconds[dearest]) dearest = start;
    }
    const most = seconds[dearest];
    std.mem.sort(f64, seconds, {}, std.sort.asc(f64));
    const last = seconds.len - 1;
    const chosen = if (most > seconds[last / 2] * stands_out) dearest else last;
    return .{ .end = @min((chosen + span) * stride, length), .longest_ns = longest.items, .stride = stride };
}

/// Play up to `from`, measure until `end`, and look closely at that moment.
fn lookAt(again: *Run, arena: Allocator, scratch: Allocator, from: u64, end: u64) api.Error!report.Facts {
    try again.begin();
    while (again.frame < from) _ = try again.step();
    try again.warmUp();
    const session = again.session;
    session.gpu_timings.reset();
    session.parts.reset();
    session.picture_parts.reset();
    if (session.scripts) |scripts| scripts.costs.reset();
    const samples = try scratch.alloc(harness.perf.Sample, @intCast(end - from));
    for (samples) |*sample| {
        const waited_before = again.work.waited();
        _ = try again.step();
        const waited_between = again.work.waited();
        _ = try again.draw();
        sample.* = again.last;
        sample.picture_others_ns = again.work.waited() - waited_between;
        sample.others_ns = waited_between - waited_before + sample.picture_others_ns;
    }
    const window = Window.of(samples, from == 0 and samples.len > 1, perf_ops.budgetOf(&session.project));
    var picture = report.Picture{};
    if (again.renderer) |renderer| picture = renderer.describeFrame(arena, session, again.width, again.height) catch |err| return fail("perf: what the picture was made of", @errorName(err), error.RenderFailed);
    const drawn_size: [2]u32 = if (again.renderer == null) .{ 0, 0 } else .{ again.width, again.height };
    var facts = try gather(arena, session, &.{ .picture = &picture, .source = .run, .window = &window, .width = drawn_size[0], .height = drawn_size[1] });
    if (again.renderer) |renderer| {
        const stage = frame_trial.Stage{ .session = session, .renderer = renderer, .width = again.width, .height = again.height };
        tryOut(scratch, &stage, &facts, &picture) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return fail("perf: with and without", @errorName(err), error.RenderFailed),
        };
    }
    try findLines(again, arena, &facts);
    return facts;
}

/// Draw the moment without each light and each model that could be behind it.
fn tryOut(scratch: Allocator, stage: *const frame_trial.Stage, facts: *report.Facts, picture: *const report.Picture) anyerror!void {
    std.mem.sort(report.Light, picture.lights, {}, lightDearer);
    std.mem.sort(report.Drawn, picture.drawn, {}, drawnDearer);
    const lights = picture.lights[0..@min(picture.lights.len, most_lights_tried)];
    // The ground, or a crowd, is in every picture: nothing takes it out.
    var room: [most_models_tried]*report.Drawn = undefined;
    const models = dearestOf(picture.drawn, &room, canGo);
    const suspects = try scratch.alloc(frame_trial.Suspect, lights.len + models.len);
    for (lights, suspects[0..lights.len]) |*light, *suspect| suspect.* = .{ .kind = .light, .members = light.members };
    for (models, suspects[lights.len..]) |model, *suspect| suspect.* = .{ .kind = .model, .members = model.members };
    try frame_trial.measure(scratch, stage, suspects);
    for (lights, suspects[0..lights.len]) |*light, *suspect| {
        // Its shadow is timed for itself; put out, it also lights nothing.
        if (suspect.ms <= light.ms) continue;
        light.ms = suspect.ms;
        light.how = .without;
    }
    for (models, suspects[lights.len..]) |model, *suspect| {
        model.ms = suspect.ms;
        model.how = .without;
    }
    shareModels(facts, picture.drawn);

    // What the dearest of them are dear for: how they look, or how much of
    // them there is. Each is timed once more beside its looks, for the share:
    // a graphics card changes its clock from one trial to the next.
    std.mem.sort(report.Drawn, picture.drawn, {}, drawnDearer);
    var place: [most_looks_tried]*report.Drawn = undefined;
    const dearest = dearestOf(picture.drawn, &place, hasLooks);
    const looks = try scratch.alloc([5]frame_trial.Suspect, dearest.len);
    for (looks, dearest) |*suspect, drawn| suspect.* = .{
        .{ .kind = .model, .members = if (canGo(drawn)) drawn.members else &.{} },
        .{ .kind = .material, .members = if (canGo(drawn)) drawn.members else &.{} },
        .{ .kind = .texture, .members = if (canGo(drawn) and hasOwnTexture(drawn)) drawn.members else &.{} },
        .{ .kind = .depth, .members = if (drawn.deep) drawn.members else &.{} },
        .{ .kind = .wear, .members = if (drawn.worn) drawn.members else &.{} },
    };
    try frame_trial.measure(scratch, stage, @ptrCast(looks));
    for (looks, dearest) |*timed, drawn| {
        const whole, const material, const texture, const depth, const wear = timed.*;
        if (!canGo(drawn)) {
            // Its time is a share, so nothing of its looks can be more.
            drawn.depth_ms = @min(depth.ms, drawn.ms);
            drawn.wear_ms = @min(wear.ms, drawn.ms);
            continue;
        }
        if (whole.ms <= 0) continue;
        drawn.material_ms = drawn.ms * @min(material.ms / whole.ms, 1);
        drawn.texture_ms = drawn.ms * @min(texture.ms / whole.ms, 1);
        drawn.depth_ms = drawn.ms * @min(depth.ms / whole.ms, 1);
        drawn.wear_ms = drawn.ms * @min(wear.ms / whole.ms, 1);
    }
}

/// The first of `sorted` that `wanted` says yes to, as many as `room` holds.
fn dearestOf(sorted: []report.Drawn, room: []*report.Drawn, comptime wanted: fn (*const report.Drawn) bool) []*report.Drawn {
    var len: usize = 0;
    for (sorted) |*drawn| {
        if (len == room.len) break;
        if (!wanted(drawn)) continue;
        room[len] = drawn;
        len += 1;
    }
    return room[0..len];
}

fn canGo(drawn: *const report.Drawn) bool {
    return drawn.sort == .model and drawn.members.len != 0;
}

/// A model that was timed, or a ground whose surface is more than its maps.
fn hasLooks(drawn: *const report.Drawn) bool {
    if (drawn.ms <= 0) return false;
    return drawn.how == .without or (!canGo(drawn) and drawn.members.len != 0);
}

/// Whether it wears a picture that can be taken off: one inside a model file
/// stays with the model.
fn hasOwnTexture(model: *const report.Drawn) bool {
    return model.texture.len != 0 and !std.mem.startsWith(u8, model.mesh, model.texture);
}

fn lightDearer(_: void, left: report.Light, right: report.Light) bool {
    if (left.ms != right.ms) return left.ms > right.ms;
    return left.members.len > right.members.len;
}

fn drawnDearer(_: void, left: report.Drawn, right: report.Drawn) bool {
    return left.ms > right.ms;
}

/// The scripts a run finds the lines of: the dearest. There is no room for the
/// lines of hundreds, and what the rest take is not what is asked about.
const scripts_watched = 16;

/// Watch which lines the scripts are in, over a few frames more.
fn findLines(again: *Run, arena: Allocator, facts: *report.Facts) api.Error!void {
    const scripts = again.session.scripts orelse return;
    var places: std.ArrayList(u32) = .empty;
    for (facts.scripts[0..@min(facts.scripts.len, scripts_watched)]) |*script| {
        try places.append(arena, scripts.costs.find(script.path) orelse continue);
    }
    if (places.items.len == 0) return;
    try scripts.lookForLines(line_frames, places.items);
    for (0..line_frames) |_| _ = try again.step();
    return nameLines(arena, scripts, facts);
}

/// The dearest line of each script, from the last look at them.
fn nameLines(arena: Allocator, scripts: *const ScriptRuntime, facts: *report.Facts) error{OutOfMemory}!void {
    const finder = scripts.foundLines() orelse return;
    const found = try arena.dupe(report.Script, facts.scripts);
    for (found[0..@min(found.len, scripts_watched)]) |*script| {
        const line = finder.top(scripts.costs.find(script.path) orelse continue) orelse continue;
        script.line = .{ .path = try arena.dupe(u8, line.path), .line = line.line, .share = line.share };
    }
    facts.scripts = found;
}

// ─── The facts ─────────────────────────────────────────────────────────────

/// Whose last second it is: a run's, all of which was measured for this, or
/// that of a game that goes on.
const Source = enum { run, live };

/// What there is to gather from, beside the session.
const Seen = struct {
    picture: *const report.Picture,
    source: Source,
    window: *const Window,
    /// The picture's size.
    width: u32,
    height: u32,
};

/// What a session measured, with who is behind each part. Everything in it is
/// `arena`'s: the session may be gone when it is read.
fn gather(arena: Allocator, session: *Session, seen: *const Seen) error{OutOfMemory}!report.Facts {
    const picture = seen.picture;
    const window = seen.window;
    const source = seen.source;
    const usage = perf_ops.memoryUsage(session);
    var facts = report.Facts{
        .budget_ms = perf_ops.budgetOf(&session.project),
        .steps_a_frame = window.owed,
        .frames = window.frames,
        .tick_ms = window.tickMs(),
        .draw_ms = window.drawMs(),
        .worst_ms = window.worst_ms,
        .others_ms = window.othersMs(),
        .width = seen.width,
        .height = seen.height,
        .scene = picture.scene,
        .draw_calls = session.render_stats.draw_calls,
        .memory_bytes = usage.total(),
        .memory = usage,
        .memory_budget_bytes = switch (perf_ops.memoryBudgetOf(&session.project)) {
            0 => null,
            else => |bytes| bytes,
        },
        .lights = picture.lights,
        .drawn = picture.drawn,
        .textures = picture.textures,
        .decals = picture.decals,
        .under_decals = picture.under_decals,
        .apart = picture.apart,
    };
    if (session.project.manifest().rendering) |settings| {
        if (settings.resolution) |resolution| facts.scene.holds_rate = resolution.frame_rate > 0;
    }
    facts.systems = try systemFacts(arena, session, window);
    facts.parts = try partFacts(arena, session, picture, window);
    try addScripts(arena, session, window, &facts);
    // The host has just begun to time them: those may all be cold.
    const cold = source == .live and session.host_times_gpu and !hostTimes(session);
    if (!cold) {
        facts.gpu_ms = session.gpu_timings.recentMs();
        facts.passes = try passFacts(arena, &session.gpu_timings, source);
        timeLights(session, picture, facts.passes, source);
        timeDecals(facts.passes, picture.decals);
    }
    shareModels(&facts, picture.drawn);
    facts.emitters = try emitterFacts(arena, session, facts.passes);
    facts.effect_files = try effectFacts(arena, session, facts.passes);
    const effects = &session.effects.costs;
    facts.effects_held = .{ .budget_ms = effects.budget_ms, .share = effects.level, .left_out = effects.left_out };
    if (components.camera_mod.activeEntity(&session.world)) |camera| {
        if (session.world.getComponent(camera, components.PostProcess) != null) {
            facts.post_process = .{ .entity = camera, .name = try nameOf(arena, &session.world, camera) };
        }
    }
    if (components.environment_mod.owner(&session.world)) |entity| {
        facts.environment = .{ .entity = entity, .name = try nameOf(arena, &session.world, entity) };
    }
    if (components.clouds_mod.owner(&session.world)) |entity| {
        facts.clouds = .{ .entity = entity, .name = try nameOf(arena, &session.world, entity) };
    }
    if (components.weather_mod.owner(&session.world)) |entity| {
        facts.weather = .{ .entity = entity, .name = try nameOf(arena, &session.world, entity) };
    }
    return facts;
}

fn nameOf(arena: Allocator, world: *const World, entity: Entity) error{OutOfMemory}![]const u8 {
    if (world.getName(entity)) |name| return arena.dupe(u8, name);
    return std.fmt.allocPrint(arena, "entity {d}", .{entity});
}

fn msOf(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

fn spanOf(from: i96, to: i96) u64 {
    return @intCast(@max(to - from, 0));
}

/// The dearest script files one by one, and what the others come to.
fn addScripts(arena: Allocator, session: *const Session, window: *const Window, facts: *report.Facts) error{OutOfMemory}!void {
    const scripts = session.scripts orelse return;
    const recent = scripts.costs.recent();
    var out: std.ArrayList(report.Script) = .empty;
    for (scripts.costs.files.items) |*file| {
        const ms = window.ofFrame(recent.ms(file));
        if (ms <= 0) continue;
        try out.append(arena, .{
            .path = try arena.dupe(u8, file.path),
            .ms = ms,
            .who = if (file.dearest) |entity| .{ .entity = entity, .name = try nameOf(arena, &session.world, entity), .copies = file.entities } else .{},
            .dearest_ms = window.ofFrame(msOf(file.dearest_ns)),
        });
    }
    std.mem.sort(report.Script, out.items, {}, struct {
        fn dearer(_: void, left: report.Script, right: report.Script) bool {
            return left.ms > right.ms;
        }
    }.dearer);
    facts.scripts = out.items[0..@min(out.items.len, most_scripts)];
    const others = out.items[facts.scripts.len..];
    facts.other_scripts = .{ .files = @intCast(others.len), .most_ms = if (others.len == 0) 0 else others[0].ms };
    for (others) |*script| facts.other_scripts.ms += script.ms;
}

/// What is timed for itself inside a system, with who it works on.
fn partFacts(arena: Allocator, session: *Session, picture: *const report.Picture, window: *const Window) error{OutOfMemory}![]const report.Part {
    var out: std.ArrayList(report.Part) = .empty;
    for ([_]*const parts.Parts{ &session.parts, &session.picture_parts }) |timed| for (timed.rows.items) |*part| {
        // A frame has as many steps as it owes, and one picture.
        const ms = if (part.kind.system() == .render) timed.ms(part) else window.ofFrame(timed.ms(part));
        if (ms <= 0) continue;
        try out.append(arena, .{
            .kind = part.kind,
            .name = try arena.dupe(u8, part.name.slice()),
            .ms = ms,
            .named = try whoIsWorkedOn(arena, session, picture, part.kind),
            .textures = if (part.kind == .loading) session.render_stats.textures else null,
        });
    };
    return out.items;
}

fn passFacts(arena: Allocator, timings: *const harness.gpu_timings.Timings, source: Source) error{OutOfMemory}![]const report.Pass {
    var out: std.ArrayList(report.Pass) = .empty;
    for (timings.slice()) |*row| {
        // One the last frames did not have is no part of what is slow now.
        if (source == .live and row.seen + 1 < timings.frames) continue;
        const ms = switch (source) {
            .run => timings.steadyMs(row),
            .live => row.recentMs(),
        } orelse continue;
        try out.append(arena, .{ .name = try arena.dupe(u8, row.name.slice()), .ms = ms, .count = row.count, .fragments = row.fragments, .vertices = row.vertices });
    }
    return out.items;
}

/// Give each light the time of its own shadow's passes, and of finding their
/// casters its part by how many pictures it had. The blocks of the sun's map are the sun's.
fn timeLights(session: *const Session, picture: *const report.Picture, passes: []const report.Pass, source: Source) void {
    const timings = &session.gpu_timings;
    var pictures: u32 = 0;
    for (picture.lights) |*light| {
        var dearest_ms: f64 = 0;
        for (light.members) |entity| for (timings.owners()) |*row| {
            // One that is kept is drawn in some frames and not in others.
            if (row.owner != entity or (row.count == 0 and (source == .live or !light.shadow_kept))) continue;
            const ms = switch (source) {
                .run => timings.steadyOwnerMs(row) orelse continue,
                .live => row.recent_ns / std.time.ns_per_ms,
            };
            light.ms += ms;
            light.shadow_pictures += if (ms > 0) @max(row.count, 1) else row.count;
            if (ms <= dearest_ms) continue;
            dearest_ms = ms;
            light.who.entity = entity;
        };
        pictures += light.shadow_pictures;
        if (light.shadow_kept) continue;
        light.shadow_triangles = picture.casting_triangles * light.shadow_pictures;
        light.caster = picture.caster;
    }
    const finding_ms = msOfPass(passes, words.shadow_cull_pass);
    const blocks_ms = msOfPass(passes, words.sun_blocks_pass);
    for (picture.lights) |*light| {
        if (light.shadow_pictures != 0) light.ms += finding_ms * @as(f64, @floatFromInt(light.shadow_pictures)) / @as(f64, @floatFromInt(pictures));
        // Only one sun casts a shadow.
        if (light.shadow_pictures != 0 and light.kind == .sun) light.ms += blocks_ms;
        light.shadow_ms = light.ms;
    }
}

fn msOfPass(passes: []const report.Pass, name: []const u8) f64 {
    for (passes) |*pass| if (std.mem.eql(u8, pass.name, name)) return pass.ms;
    return 0;
}

/// What a pixel of a lit Decal is taken to cost, against one of a plain one:
/// all the light that falls there is worked out again. It only shares the
/// pass out between Decals of different names.
const lit_weight = 4;

/// Give the Decals of each name their share of the pass that draws them all,
/// by the pixels their boxes cover.
fn timeDecals(passes: []const report.Pass, all: []report.Decals) void {
    var pass_ms: f64 = 0;
    var shaded: f64 = 0;
    for (passes) |*pass| if (words.workOf(pass.name) == .decals) {
        pass_ms += pass.ms;
        shaded += @floatFromInt(pass.fragments);
    };
    var covered: f64 = 0;
    var weighed: f64 = 0;
    for (all) |*decals| {
        covered += @floatFromInt(decals.pixels);
        weighed += weightOf(decals);
    }
    if (weighed <= 0) return;
    for (all) |*decals| {
        decals.ms = pass_ms * weightOf(decals) / weighed;
        // Alone, the whole pass is theirs.
        decals.how = if (all.len == 1) .timed else .share;
        // The card's own count, where it has one: a box covers less than the
        // rectangle around it.
        if (shaded > 0) decals.pixels = @trunc(shaded * @as(f64, @floatFromInt(decals.pixels)) / covered);
    }
}

fn weightOf(decals: *const report.Decals) f64 {
    const lit = @as(f64, @floatFromInt(decals.lit)) / @as(f64, @floatFromInt(@max(decals.who.copies, 1)));
    return @as(f64, @floatFromInt(decals.pixels)) * (1 + (lit_weight - 1) * lit);
}

/// How much a thing covers is worked out from the box around it. Pixels are
/// nobody's only when there are more of them than that can be off by.
const box_error = 0.1;

/// What nobody took out of the picture gets its share of the passes that drew
/// the scene, by how much of the picture it covers and how many triangles it
/// has. The pixels nothing here covers are somebody's too, the sky's or
/// whoever's: their share is `undrawn_ms`, and no model is told to be it.
pub fn shareModels(facts: *report.Facts, drawn: []report.Drawn) void {
    var left_ms: f64 = 0;
    // The card's own count, where it has one: a scene without a sky does not
    // fill its picture.
    var shaded: f64 = 0;
    for (facts.passes) |*pass| if (words.workOf(pass.name) == .models) {
        left_ms += pass.ms;
        shaded = @max(shaded, @as(f64, @floatFromInt(pass.fragments)));
    };
    if (shaded == 0) shaded = @as(f64, @floatFromInt(@as(u64, facts.width) * facts.height)) * facts.fineness();
    var triangles: f64 = 0;
    var covered: f64 = 0;
    for (drawn) |*one| {
        if (one.how == .without) {
            left_ms -= one.ms;
            shaded -= @floatFromInt(one.pixels);
            continue;
        }
        triangles += @floatFromInt(one.triangles);
        covered += @floatFromInt(one.pixels);
    }
    const nobodys = if (shaded - covered > covered * box_error) shaded - covered else 0;
    const all = covered + nobodys + triangles * report.triangle_in_pixels;
    const each_ms = if (all <= 0) 0 else @max(left_ms, 0) / all;
    for (drawn) |*one| {
        if (one.how == .without) continue;
        one.how = .share;
        one.ms = each_ms * (@as(f64, @floatFromInt(one.pixels)) + @as(f64, @floatFromInt(one.triangles)) * report.triangle_in_pixels);
    }
    facts.undrawn_ms = each_ms * nobodys;
}

fn emitterFacts(arena: Allocator, session: *const Session, passes: []const report.Pass) error{OutOfMemory}![]const report.Emitter {
    const world = &session.world;
    var out: std.ArrayList(report.Emitter) = .empty;
    var alive: u64 = 0;
    for (world.entitiesWith(components.ParticleEmitter)) |entity| {
        const count = particlesOf(world, entity);
        if (count == 0) continue;
        alive += count;
        try out.append(arena, .{ .who = .{ .entity = entity, .name = try nameOf(arena, world, entity) }, .alive = count });
    }
    var drawn_ms: f64 = 0;
    for (passes) |*pass| if (words.workOf(pass.name) == .particles) {
        drawn_ms += pass.ms;
    };
    for (out.items) |*emitter| emitter.ms = drawn_ms * @as(f64, @floatFromInt(emitter.alive)) / @as(f64, @floatFromInt(alive));
    return out.items;
}

/// The effect files of the last picture, each with its share of the passes
/// that moved and drew them all: what it takes by the effects' own reckoning
/// (`effects/budget.zig`), which knows each one's particles, pixels and air.
fn effectFacts(arena: Allocator, session: *const Session, passes: []const report.Pass) error{OutOfMemory}![]const report.EffectFile {
    const costs = &session.effects.costs;
    var drawn_ms: f64 = 0;
    for (passes) |*pass| if (words.workOf(pass.name) == .effect_files) {
        drawn_ms += pass.ms;
    };
    var out: std.ArrayList(report.EffectFile) = .empty;
    for (costs.slice()) |*row| try out.append(arena, .{
        .name = try arena.dupe(u8, row.slice()),
        .copies = row.count,
        .ms = if (costs.ms > 0) drawn_ms * row.ms / costs.ms else 0,
    });
    return out.items;
}

/// Particles alive, or as many as there can be when the GPU keeps them.
fn particlesOf(world: *const World, entity: Entity) u32 {
    const emitter = world.getComponent(entity, components.ParticleEmitter) orelse return 0;
    if (emitter.simulation == .cpu) return particles.system.aliveCount(world, entity);
    const born = std.math.clamp(emitter.rate * emitter.lifetime, 0, @as(f32, @floatFromInt(emitter.max_particles)));
    return @intFromFloat(born);
}

fn systemFacts(arena: Allocator, session: *Session, window: *const Window) error{OutOfMemory}![]const report.System {
    var out: std.ArrayList(report.System) = .empty;
    for (std.enums.values(bench.System)) |system| {
        if (system == .render) continue;
        const ms = window.systemMs(system);
        const draw_ms = if (system == .ui) window.screensMs() else 0;
        if (ms <= 0 and draw_ms <= 0) continue;
        var row = report.System{ .system = system, .ms = ms, .draw_ms = draw_ms };
        const named = try whoKeepsBusy(arena, session, system);
        for (named) |*who| row.count += who.copies;
        row.named = named;
        try out.append(arena, row);
    }
    return out.items;
}

/// Who a system works on, the most first; `copies` counts them.
fn whoKeepsBusy(arena: Allocator, session: *Session, system: bench.System) error{OutOfMemory}![]const report.Named {
    const world = &session.world;
    var tally = Tally{ .arena = arena };
    switch (system) {
        .physics => if (session.physics) |simulation| {
            for (world.entitiesWith(components.RigidBody)) |entity| {
                if (simulation.isAwake(entity)) try tally.add(entity, world.getName(entity) orelse "bodies without a name", 1);
            }
        },
        .animation => for (world.entitiesWith(components.Animator)) |entity| {
            const animator = world.getComponent(entity, components.Animator) orelse continue;
            if (animator.playing) try tally.add(entity, world.getName(entity) orelse "models without a name", 1);
        },
        .particles => for (world.entitiesWith(components.ParticleEmitter)) |entity| {
            const alive = particles.system.aliveCount(world, entity);
            if (alive != 0) try tally.addOne(entity, world.getName(entity) orelse "an emitter without a name", alive);
        },
        .crowd => for (session.crowds.instances.values()) |instance| {
            try tally.addOne(instance.entity, world.getName(instance.entity) orelse "a crowd without a name", instance.sim.aliveCount());
        },
        // By what they are: the phase is a list of small systems.
        .behaviours => for (session.registry.allMetas()) |*meta| {
            if (!std.mem.eql(u8, meta.category, "Behaviour")) continue;
            const store = world.stores.get(meta.type_id) orelse continue;
            if (store.len() != 0) try tally.addOne(null, meta.name, @intCast(store.len()));
        },
        .ui => {
            for (session.screens.shown()) |screen| try tally.addOne(null, screen.name(), @intCast(screen.things()));
            const labels = world.entitiesWith(components.Label).len;
            if (labels != 0) try tally.addOne(null, words.scene_labels, @intCast(labels));
        },
        .audio => if (session.audio) |engine| {
            const playing = engine.soundCount() + engine.oneShotCount();
            if (playing != 0) try tally.addOne(null, "the scene", @intCast(playing));
        },
        .scripts, .render => {},
    }
    return tally.sorted();
}

/// Who a part of a system works on, the most first.
fn whoIsWorkedOn(arena: Allocator, session: *const Session, picture: *const report.Picture, kind: parts.Kind) error{OutOfMemory}![]const report.Named {
    const world = &session.world;
    var tally = Tally{ .arena = arena };
    switch (kind) {
        .ground, .drawn_ground => {
            for (world.entitiesWith(components.Planet)) |entity| try tally.add(entity, world.getName(entity) orelse "a Planet without a name", 1);
            for (world.entitiesWith(components.TerrainVolume)) |entity| try tally.add(entity, world.getName(entity) orelse "a TerrainVolume without a name", 1);
            for (world.entitiesWith(components.Terrain)) |entity| try tally.add(entity, world.getName(entity) orelse "a Terrain without a name", 1);
        },
        .cloth, .drawn_cloth => for (world.entitiesWith(components.Cloth)) |entity| {
            const cloth = world.getComponent(entity, components.Cloth) orelse continue;
            if (cloth.enabled) try tally.add(entity, world.getName(entity) orelse "one without a name", 1);
        },
        .ripples => for (session.waters.instances.values()) |instance| {
            if (!instance.field.still) try tally.add(instance.entity, world.getName(instance.entity) orelse "one without a name", 1);
        },
        .fights => for (world.entitiesWith(components.FightStage)) |entity| try tally.add(entity, world.getName(entity) orelse "one without a name", 1),
        .movers => for (world.entitiesWith(components.Mover)) |entity| {
            const mover = world.getComponent(entity, components.Mover) orelse continue;
            if (mover.enabled) try tally.add(entity, world.getName(entity) orelse "things without a name", 1);
        },
        .navigation => for (world.entitiesWith(components.NavAgent)) |entity| {
            const agent = world.getComponent(entity, components.NavAgent) orelse continue;
            if (agent.enabled) try tally.add(entity, world.getName(entity) orelse "agents without a name", 1);
        },
        .spinners => for (world.entitiesWith(components.Spinner)) |entity| {
            const spinner = world.getComponent(entity, components.Spinner) orelse continue;
            if (spinner.enabled) try tally.add(entity, world.getName(entity) orelse "things without a name", 1);
        },
        .drawn_particles => for (world.entitiesWith(components.ParticleEmitter)) |entity| {
            const alive = particles.system.aliveCount(world, entity);
            if (alive != 0) try tally.add(entity, world.getName(entity) orelse "emitters without a name", alive);
        },
        .waves => for (world.entitiesWith(components.Water)) |entity| {
            const water = world.getComponent(entity, components.Water) orelse continue;
            const side = std.math.clamp(water.resolution, 2, 256);
            try tally.add(entity, world.getName(entity) orelse "one without a name", side * side);
        },
        .poses => for (world.entitiesWith(components.MeshRenderer)) |entity| {
            const model = world.getComponent(entity, components.MeshRenderer) orelse continue;
            const moves = world.getComponent(entity, components.Animator) != null or world.getComponent(entity, components.Morph) != null or world.getComponent(entity, components.BlendShapes) != null or shown_shapes.of(world, entity) != null;
            if (moves and model.visible) try tally.add(entity, world.getName(entity) orelse "models without a name", 1);
        },
        .sprites => {
            for (world.entitiesWith(components.Sprite)) |entity| try tally.add(entity, world.getName(entity) orelse "sprites without a name", 1);
            for (picture.tiles) |*map| try tally.addOne(map.entity, map.name, map.copies);
        },
        .drawn_crowds => for (session.crowds.instances.values()) |instance| {
            try tally.addOne(instance.entity, world.getName(instance.entity) orelse "a crowd without a name", instance.sim.aliveCount());
        },
        .decals => for (world.entitiesWith(components.Decal)) |entity| try tally.add(entity, world.getName(entity) orelse "one without a name", 1),
        .probes => for (world.entitiesWith(components.ReflectionProbe)) |entity| {
            const probe = world.getComponent(entity, components.ReflectionProbe) orelse continue;
            if (probe.realtime) try tally.add(entity, world.getName(entity) orelse "one without a name", 1);
        },
        .effects, .drawn_effects => for (session.effects.instances.items) |instance| {
            if (!instance.over) try tally.addFile(instance.variant.name());
        },
        .air, .bounced_light => if (components.environment_mod.owner(world)) |entity| try tally.add(entity, world.getName(entity) orelse "one without a name", 1),
        // What comes in is told by how much of it there is.
        .native, .texts, .saving, .loading => {},
    }
    return tally.sorted();
}

/// Things added up by name: "Crate 1" to "Crate 40" are one row.
const Tally = struct {
    arena: Allocator,
    rows: std.StringArrayHashMapUnmanaged(report.Named) = .empty,

    fn add(self: *Tally, entity: Entity, name: []const u8, count: u32) error{OutOfMemory}!void {
        const slot = try self.rows.getOrPut(self.arena, report.stemOf(name));
        if (slot.found_existing) {
            slot.value_ptr.copies += count;
            slot.value_ptr.name = slot.key_ptr.*;
            return;
        }
        slot.value_ptr.* = .{ .entity = entity, .name = try self.arena.dupe(u8, name), .copies = count };
        slot.key_ptr.* = report.stemOf(slot.value_ptr.name);
    }

    /// One more that plays the file `name`: "hit_2" is not "hit".
    fn addFile(self: *Tally, name: []const u8) error{OutOfMemory}!void {
        const slot = try self.rows.getOrPut(self.arena, name);
        if (slot.found_existing) {
            slot.value_ptr.copies += 1;
            return;
        }
        slot.key_ptr.* = try self.arena.dupe(u8, name);
        slot.value_ptr.* = .{ .name = slot.key_ptr.* };
    }

    /// The same, one row for each.
    fn addOne(self: *Tally, entity: ?Entity, name: []const u8, count: u32) error{OutOfMemory}!void {
        const key = try std.fmt.allocPrint(self.arena, "{d}", .{self.rows.count()});
        try self.rows.put(self.arena, key, .{ .entity = entity, .name = try self.arena.dupe(u8, name), .copies = count });
    }

    fn sorted(self: *Tally) []const report.Named {
        std.mem.sort(report.Named, self.rows.values(), {}, struct {
            fn more(_: void, left: report.Named, right: report.Named) bool {
                return left.copies > right.copies;
            }
        }.more);
        return self.rows.values();
    }
};

test {
    _ = frame_trial;
    _ = @import("frame_report_ops_tests.zig");
    _ = @import("culprit_tests.zig");
    _ = @import("culprit_surface_tests.zig");
    _ = @import("frame_report_template_tests.zig");
}
