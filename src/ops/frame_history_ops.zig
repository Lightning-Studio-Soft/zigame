//! **The last ten minutes of a game a person plays** (docs/TESTING.md → "The
//! last ten minutes"): the Session's half of `harness/frame_history.zig`. The
//! editor and `zigame run` ask for it (`keep`); no other host has one, and to
//! those it is one null check a frame.
//!
//! `stepEnded` and `hostFrameEnded` hand it each frame, `tell` gives the
//! report what stood out, `reportOf` opens one frame, and `besideRecording`
//! puts it all in a file beside a recording.
const std = @import("std");
const api = @import("api.zig");
const components = @import("../components/mod.zig");
const harness = @import("../harness/harness.zig");
const words = @import("../harness/frame_history_words.zig");
const left_out = @import("../history/left_out.zig");
const log = @import("../util/log.zig").scoped(.ops);
const Session = @import("ops.zig").Session;

const frame_report_ops = @import("frame_report_ops.zig");
const bench_ops = @import("bench_ops.zig");

const Allocator = std.mem.Allocator;
const perf = harness.perf;
const report = harness.frame_report;
const frame_history = harness.frame_history;
const History = frame_history.History;
const Hitch = frame_history.Hitch;

/// Keep the last ten minutes from here on: 1.3 MB until the session closes,
/// the host's own and no part of what the game holds.
pub fn keep(self: *Session) error{OutOfMemory}!void {
    if (self.frame_history == null) self.frame_history = try History.create(self.host_allocator);
}

/// Take it from the session: it notes no more, and the caller destroys it.
pub fn take(self: *Session) ?*History {
    defer self.frame_history = null;
    return self.frame_history;
}

/// How long other programs have had the processor so far while this session
/// was ready to go on. 0 where nobody keeps its frames, where they are not a
/// person's play, and where the system does not say (`work_clock.zig`).
pub fn waited(self: *Session) u64 {
    const history = self.frame_history orelse return 0;
    if (history.by_hand or !self.perf.enabled) return 0;
    if (history.work == null) history.work = .init(self.perfClock());
    return history.work.?.waited();
}

/// The host begins to make a picture, and has waited for the swapchain
/// before: that is no part of what a frame takes. `noteRender` ends it.
pub fn pictureBegins(self: *Session) void {
    // A screenshot in between is none of the host's pictures.
    self.screens_drawn_ns = 0;
    const history = self.frame_history orelse return;
    history.picture_began = if (self.play_state == .playing) waited(self) else null;
}

/// The picture is made: what other programs took of it goes to the frame that
/// ends next (`takePicture`), as its own time does.
pub fn pictureEnds(self: *Session) void {
    const history = self.frame_history orelse return;
    const began = history.picture_began orelse return;
    history.picture_began = null;
    history.picture_others_ns += waited(self) -| began;
}

pub fn takePicture(self: *Session) u64 {
    const history = self.frame_history orelse return 0;
    defer history.picture_others_ns = 0;
    return history.picture_others_ns;
}

/// The end of a step that has a history to go to. `after_ns`: what was done
/// after the step's own time was taken, the loading of a level above all.
pub fn stepEnded(self: *Session, sample: *const perf.Sample, after_ns: u64) void {
    const history = self.frame_history orelse return;
    if (history.by_hand) {
        pictureDrawn(self, 0, false);
        history.open = sample.*;
        history.open_after_ns = after_ns;
        return;
    }
    // A bench or a play test is not the person's play, and a window's frame
    // is noted whole, when it ends.
    if (!self.perf.enabled or self.perf.inHostFrame()) return;
    note(self, history, sample, after_ns, self.host_times_gpu);
}

/// A window's frame ended: its steps, its picture and all between them.
pub fn hostFrameEnded(self: *Session) void {
    const history = self.frame_history orelse return;
    if (!self.perf.enabled) return;
    const sample = self.perf.latest() orelse return;
    note(self, history, sample, 0, self.host_times_gpu);
}

/// A step that is no measure of the game (`perf.Monitor.leaveOut`) ended, or
/// the window's frame it was in.
pub fn leftOut(self: *Session) void {
    const history = self.frame_history orelse return;
    if (self.perf.inHostFrame()) return;
    history.passOver(&self.render_stats.made, luaBytes(self), &self.event_log);
}

fn luaBytes(self: *const Session) u64 {
    return if (self.scripts) |scripts| scripts.limiter.used else 0;
}

/// The picture of a run's step was drawn, and the frame is whole (`by_hand`).
/// `timed`: the graphics card's side is the newest in `gpu_timings`.
pub fn pictureDrawn(self: *Session, cpu_ns: u64, timed: bool) void {
    const history = self.frame_history orelse return;
    var sample = history.open orelse return;
    history.open = null;
    sample.systems[@backingInt(perf.System.render)] = cpu_ns;
    note(self, history, &sample, history.open_after_ns, timed);
}

fn note(self: *Session, history: *History, sample: *const perf.Sample, after_ns: u64, timed: bool) void {
    const hitch: ?*Hitch = history.note(&.{
        .sample = sample,
        .picture = if (timed) self.gpu_timings.newest else .{},
        .after_ns = after_ns,
        .at_ns = self.perfClock().now(),
        .made = &self.render_stats.made,
        .lua_bytes = luaBytes(self),
        .log = &self.event_log,
        .budget_ms = self.perf.budget_ms,
    });
    for (self.parts.rows.items) |*part| if (part.frame_ns != 0) history.parts.insert(part.kind);
    const stood_out = hitch orelse return;
    nameScript(self, stood_out);
    if (stood_out.system == .render) return namePart(&self.picture_parts, stood_out);
    // Those are the last step's, and a frame may have had none.
    if (sample.steps != 0) namePart(&self.parts, stood_out);
}

/// What of the system that took the most is timed for itself.
fn namePart(timed: *const harness.parts.Parts, hitch: *Hitch) void {
    for (timed.rows.items) |*part| {
        if (part.kind.system() == hitch.system and part.frame_ns != 0) hitch.parts.insert(part.kind);
    }
    const dearest = timed.dearest(hitch.system) orelse return;
    const ms = perf.nsToMs(dearest.frame_ns);
    if (ms * 2 < hitch.system_ms) return;
    hitch.part = dearest.kind;
    hitch.part_name = dearest.name;
    hitch.part_ms = ms;
}

/// Whose script it was, while its entity is still there: a level that was
/// loaded in the same frame took it along.
fn nameScript(self: *const Session, hitch: *Hitch) void {
    const entity = hitch.script orelse return;
    for (hitch.what()) |*happened| if (happened.kind == .scene) return;
    const script = self.world.getComponent(entity, components.ScriptComponent) orelse return;
    hitch.script_path = .ofFile(script.getPath());
    hitch.script_name = .of(self.world.getName(entity) orelse "");
}

// ─── What a report is told ──────────────────────────────────────────────────

/// The hitches whose frames are still kept, the worst first: the game's own,
/// then the first frames after Play, which nobody plays through, and last
/// those the game had no part in.
pub fn worst(arena: Allocator, history: *const History) error{OutOfMemory}![]const *const Hitch {
    return worstSince(arena, history, 0);
}

/// The same of the frames from `place` on.
fn worstSince(arena: Allocator, history: *const History, place: u64) error{OutOfMemory}![]const *const Hitch {
    var found: std.ArrayList(*const Hitch) = .empty;
    var back: u64 = 0;
    while (history.hitchBack(back)) |hitch| : (back += 1) if (hitch.place >= place) try found.append(arena, hitch);
    std.mem.sort(*const Hitch, found.items, {}, struct {
        fn worse(_: void, left: *const Hitch, right: *const Hitch) bool {
            return if (rank(left) == rank(right)) left.ms > right.ms else rank(left) < rank(right);
        }
        fn rank(hitch: *const Hitch) u2 {
            return if (!words.ours(hitch)) 2 else @intFromBool(hitch.atStart());
        }
    }.worse);
    return found.items;
}

/// What stood out, in words, in the order of `worst`.
pub fn tell(arena: Allocator, history: *const History) error{OutOfMemory}!report.Hitches {
    return tellSince(arena, history, 0);
}

/// The same of the frames from `place` on.
pub fn tellSince(arena: Allocator, history: *const History, place: u64) error{OutOfMemory}!report.Hitches {
    const found = try worstSince(arena, history, place);
    const told = try arena.alloc(report.Hitch, found.len);
    for (told, found) |*out, hitch| out.* = try hitchOf(arena, history, hitch);
    return .{
        .list = told,
        .more = history.moreHitches(place),
        .seconds = history.secondsSince(place),
        .usual_ms = usualNow(history, place),
        .of_run = if (history.by_hand) history.total else null,
    };
}

/// What a frame takes as a rule by now: the middle one of the last hundred or
/// so. `History.usualMs`, which finds what stands out, begins at the budget and
/// follows slowly.
fn usualNow(history: *const History, place: u64) f64 {
    var last: [121]f64 = undefined;
    var count: usize = 0;
    var next = history.total;
    while (next > place and count < last.len) : (count += 1) {
        next -= 1;
        last[count] = (history.at(next) orelse break).ms();
    }
    if (count == 0) return 0;
    std.mem.sort(f64, last[0..count], {}, std.sort.asc(f64));
    return last[count / 2];
}

fn hitchOf(arena: Allocator, history: *const History, hitch: *const Hitch) error{OutOfMemory}!report.Hitch {
    const around: words.Around = .{ .in_run = history.by_hand, .alone = isAlone(history, hitch) };
    return .{
        .frame = hitch.number,
        .ms = hitch.ms,
        .usual_ms = hitch.usual_ms,
        .side = if (hitch.on_gpu) .gpu else .cpu,
        .seconds_ago = secondsAgo(history, hitch.place),
        .cause = try words.cause(arena, hitch),
        .unsure = around.unsure(hitch),
        .next = try words.hitchNext(arena, hitch, around),
        .at_start = hitch.atStart(),
        .ours = words.ours(hitch),
        .others_ms = hitch.others_ms,
    };
}

/// Whether no other frame that is kept had the same behind it. A game that
/// stops for something of its own does it again.
fn isAlone(history: *const History, hitch: *const Hitch) bool {
    var back: u64 = 0;
    while (history.hitchBack(back)) |other| : (back += 1) {
        if (other != hitch and !other.held_up and words.sameBehind(hitch, other)) return false;
    }
    return true;
}

/// A run is over in moments: when a frame of it was played says nothing.
fn secondsAgo(history: *const History, place: u64) ?f64 {
    return if (history.by_hand) null else history.secondsAgo(place);
}

/// One frame opened: what it took and on what, against the ones around it.
/// Null when the one at `place` is not kept any more.
pub fn reportOf(arena: Allocator, history: *const History, place: u64, budget_ms: f64) error{OutOfMemory}!?report.Report {
    const frame = history.at(place) orelse return null;
    const hitch = history.hitchAt(place);
    var systems: [perf.system_count]report.System = undefined;
    var count: usize = 0;
    for (std.enums.values(perf.System)) |system| {
        const ms = frame.systemMs(system);
        if (ms <= 0) continue;
        systems[count] = .{ .system = system, .ms = ms };
        count += 1;
    }
    return try report.ofFrame(arena, &.{
        .number = if (hitch != null and hitch.?.place == place) hitch.?.number else frame.number,
        .seconds_ago = secondsAgo(history, place),
        .cpu_ms = frame.cpuMs(),
        .gpu_ms = frame.gpuMs(),
        .usual_ms = if (hitch) |found| found.usual_ms else history.usualMs(frame.drawn()),
        .budget_ms = budget_ms,
        .systems = systems[0..count],
        .parts = history.parts,
        .hitch = if (hitch) |found| try hitchOf(arena, history, found) else null,
    });
}

/// What a request for a frame that is gone is told: its number, and how many
/// are kept.
pub const not_kept = "perf: frame {d} is not kept: the last {d} are. `hitches` has the numbers of those that stood out, and any other opens in a run (`frames` with `frame`)";

/// The answer to a request for one frame (`PerfReportRequest.frame`).
pub fn openFrame(arena: Allocator, kept: ?*const History, number: u64, budget_ms: f64) api.Error!report.Report {
    const history = kept orelse {
        log.err("perf: no frames are kept here: play the game in the editor, or ask for a run (`frames` or `replay`)", .{});
        return error.NotFound;
    };
    const place = history.placeOf(number) orelse {
        log.err(not_kept, .{ number, history.total - history.first() });
        return error.NotFound;
    };
    return (try reportOf(arena, history, place, budget_ms)).?;
}

// ─── Beside a recording ─────────────────────────────────────────────────────

pub const Beside = struct {
    path: []const u8,
    text: []const u8,
};

/// A recording begins with the next frame: what was played before it is none
/// of its own (`besideRecording`).
pub fn recordingBegins(self: *Session) void {
    if (self.frame_history) |history| history.recorded_from = history.total;
}

/// What goes beside the recording at `replay_path`: that file is what the
/// player pressed, this what they saw and on which machine. It has the
/// report, every hitch with its frame (a number of the recording), and the
/// slowest frame of each two seconds. Null: no frames of it were kept.
pub fn besideRecording(self: *Session, arena: Allocator, replay_path: []const u8) api.Error!?Beside {
    const history = self.frame_history orelse return null;
    if (history.total <= history.recorded_from) return null;
    const found = try frame_report_ops.lookSince(self, arena, history.recorded_from);
    var out: std.Io.Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    writeBeside(self, history, arena, &json, &found) catch return error.OutOfMemory;
    const stem = if (std.mem.endsWith(u8, replay_path, ".replay")) replay_path[0 .. replay_path.len - ".replay".len] else replay_path;
    return .{ .path = try std.mem.concat(arena, u8, &.{ stem, frame_history.beside_extension }), .text = out.written() };
}

comptime {
    std.debug.assert(std.mem.eql(u8, left_out.frames_line, "*" ++ frame_history.beside_extension));
}

/// The file beside a recording is in the project's folder now. It names this
/// computer: no checkpoint takes it, and no `git add` of the person's own.
pub fn leaveOut(self: *const Session, arena: Allocator) error{OutOfMemory}!void {
    left_out.ensure(arena, self.io, self.project.root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A project without a repository has no checkpoints either.
        error.GitFailed => {},
        error.IoFailed => log.warn("git was not told to leave {s} out", .{left_out.frames_line}),
    };
}

fn writeBeside(self: *const Session, history: *const History, arena: Allocator, json: *std.json.Stringify, found: *const report.Report) !void {
    try json.beginObject();
    try report.writeJson(json, arena, found, .{ .tables = true, .hitches = frame_history.kept_hitches });
    try json.objectField("machine");
    try json.beginObject();
    const machine = bench_ops.identity(self);
    inline for (.{ "engine", "build", "os", "cpu", "gpu", "driver" }) |field| {
        const text = @field(machine, field).slice();
        if (text.len != 0) {
            try json.objectField(field);
            try json.write(text);
        }
    }
    try json.objectField("cores");
    try json.write(machine.cores);
    try json.endObject();
    try json.objectField("slowest_ms_of_every_2_seconds");
    try json.write(try history.slowestSince(arena, history.recorded_from));
    try json.endObject();
}

/// What `zigame run` says when it is over: nothing when the game was smooth,
/// and why it was not when that was no fault of the game's.
pub fn sayStutters(self: *Session, arena: Allocator, out: *std.Io.Writer) (error{OutOfMemory} || std.Io.Writer.Error)!void {
    const history = self.frame_history orelse return;
    const hitches = try tell(arena, history);
    const seen = report.seenHitches(&hitches, self.perf.budget_ms);
    const first = seen.worst orelse {
        if (seen.held_up != 0) try out.print("{s}\n", .{try words.smooth(arena, &hitches, &seen, self.perf.budget_ms)});
        return;
    };
    try out.print("{s}\n{s}\nNext: {s}\n", .{ try words.stutters(arena, &hitches, seen.times, first), try words.hitchWhat(arena, first), first.next });
}

test {
    _ = @import("frame_history_ops_tests.zig");
}
