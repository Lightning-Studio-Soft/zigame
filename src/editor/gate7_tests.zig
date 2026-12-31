//! **The Phase 7 gate, as a test.** (docs/TESTING.md)
//!
//! The gate reads: *on the sandbox template a non-developer places three crates
//! on the platform, rotates one 45° with snapping, duplicates it five times in a
//! row, parents the six under an empty called Pile, moves Pile as one, tunes the
//! ball's bounce while playing and keeps it, then undoes the last three steps
//! with `Ctrl+Z` and redoes one with `Ctrl+Y`.*
//!
//! It was performed by hand three times (2026-09-04 twice, 2026-09-05), each run
//! a PowerShell driver pushing real mouse and key events at a live editor and a
//! person reading 248 screenshots. That found nine real defects and cannot be
//! run again on every commit. A person's rule: **"we can't be manually testing
//! things, we need to write reproducible tests to make sure nothing breaks
//! later."** So the whole sequence lives here, driven through the same code a
//! hand drives:
//!
//!   a real mouse and real keys in a real dvui frame → the real `InspectDrawer`,
//!   the real `PreviewPane` and the real `ChatPane` over a real `Session` on a
//!   real git-backed sandbox project → **the scene file on disk and `git log`**
//!
//! Nothing is asserted from a return value: the positions come out of
//! `scenes/main.json` and the captions out of the project's own history, which
//! is what a person and the agent both read (AGENTS.md → a destructive op's
//! return value is not evidence).
//!
//! **What a headless frame cannot do**, and what stands in for it:
//!
//! - *the paid agent turn* ("what did I just do", answered from context) is out
//!   of scope; the test asserts the three lines the turn context is BUILT from
//!   instead — `ChatPane.withContext` prints `preview.direct_edits` verbatim,
//!   newest first, and `Shell.update`'s pointer hand-over is asserted too.
//! - *real DPI, real focus, a real GPU picture.* The harness runs at scale 1
//!   with no render target, so the preview draws "preparing preview…" where the
//!   picture goes; every geometric answer still comes from the same
//!   `PreviewScene` camera the renderer uses. Those three stay the live drive's
//!   job, and its only job (docs/TESTING.md).
//! - *the log ring.* Zig's test runner owns `std.options.logFn`, so engine
//!   error lines never reach `ops/log_buffer.zig` in a test build. The gate's
//!   "zero errors" clause is asserted from the STATUS STRIP — where a person
//!   sees a failure — after every step, plus the ring for anything pushed into
//!   it directly.
//!
//! Every step is named. A failure prints the step and returns
//! `error.GateStepFailed`, and there is one `test` per step reading the same
//! run, so a red suite says *which* part of the gate broke.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const harness_mod = @import("pane_test_harness.zig");
const preview_pane_mod = @import("preview_pane.zig");
const chat_pane_mod = @import("chat_pane.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const gizmo_mod = @import("gizmo.zig");
const context_mod = @import("context.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const log_buffer = @import("../ops/log_buffer.zig");
const blocking_io = @import("../util/blocking_io.zig");
const Transform = @import("../math/transform.zig").Transform;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const PreviewPane = preview_pane_mod.PreviewPane;
const ChatPane = chat_pane_mod.ChatPane;
const Entity = context_mod.Entity;
const Harness = harness_mod.Harness;
const Point = dvui.Point.Physical;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The window the gate is performed in, in logical pixels (the harness runs at
/// scale 1, so these are physical pixels too). Wide enough that the preview
/// keeps a picture beside the 360 px drawer: the gizmo sits over the centre of
/// the render target, and a mouse has to be able to reach it.
const window_width: u32 = 1400;
const window_height: u32 = 860;
/// The chat column's share, through the same `dvui.paned` the shell uses.
const split_ratio: f32 = 0.30;

/// Seconds a `quiesce` jumps the clock by — longer than `PendingCheckpoint`'s
/// quiet window, so a burst of edits becomes its checkpoint before the next
/// step starts. The live drive did this by moving the pointer off the picture
/// and waiting three seconds.
const quiet_jump: f64 = 1.0;

// ─── The step table ─────────────────────────────────────────────────────────

/// Every step of the gate, in order. One `test` per entry, so a red suite names
/// the step rather than the file.
pub const Step = enum {
    open_the_drawer,
    add_the_first_crate,
    raise_and_drop_the_first_crate,
    add_and_place_the_second_crate,
    add_and_place_the_third_crate,
    rotate_45_with_snapping,
    duplicate_five_times,
    add_an_empty,
    rename_it_pile_with_f2,
    filter_and_shift_click_six,
    drag_a_row_onto_pile,
    move_pile_as_one,
    tune_the_bounce_while_playing,
    keep_the_play_change,
    undo_three_times,
    redo_once,
    save_with_ctrl_s,
    the_agent_context,

    pub fn index(self: Step) usize {
        return @backingInt(self);
    }
};

const step_count = @typeInfo(Step).@"enum".field_names.len;

/// What one step did. Fixed storage: the table outlives the run's allocator, so
/// the per-step tests can read it after everything else has been freed.
const StepResult = struct {
    ran: bool = false,
    ok: bool = false,
    /// Wall time and frames drawn, printed by the summary test: a gate that
    /// takes minutes is a gate nobody runs.
    nanoseconds: u64 = 0,
    frames: u64 = 0,
    message: [192]u8 = @splat(0),
    message_len: usize = 0,

    fn note(self: *StepResult, text: []const u8) void {
        if (self.message_len > 0) return; // keep the first, most specific reason
        const length = @min(text.len, self.message.len);
        @memcpy(self.message[0..length], text[0..length]);
        self.message_len = length;
    }

    fn reason(self: *const StepResult) []const u8 {
        return self.message[0..self.message_len];
    }
};

/// The outcome of one whole run.
const RunOutcome = struct {
    steps: [step_count]StepResult = @splat(.{}),
    nanoseconds: u64 = 0,
    /// Wall time the test's own `git` reads took, and how many there were.
    git_nanoseconds: u64 = 0,
    git_calls: u64 = 0,
    /// The `.replay`-style input tape the run wrote.
    tape_events: usize = 0,
    tape_bytes: usize = 0,
    tape_dropped: usize = 0,
    /// The run could not start at all (no headless GPU, no git).
    skipped: bool = false,
    failure: ?anyerror = null,

    fn result(self: *const RunOutcome, which: Step) *const StepResult {
        return &self.steps[which.index()];
    }
};

// ─── The fixture ────────────────────────────────────────────────────────────

/// A git-backed sandbox project, a session over it, and the two panes the shell
/// draws — the whole editor except the title bar and the OS window.
const Gate = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    preview: PreviewPane,
    chat: ChatPane,
    ctx: context_mod.Context,
    harness: *Harness,
    ratio: f32 = split_ratio,
    now: f64 = 1.0,
    outcome: *RunOutcome,
    /// The step being performed, for the failure message.
    current: Step = .open_the_drawer,
    /// Frames drawn so far, for the timing report.
    frames: u64 = 0,
    /// Where every row of the tree is on screen, swept once per shape of the
    /// list rather than once per row (`RowMap`).
    rows: RowMap = .{},
    /// The band the tree's rows were found in last time. The list does not
    /// move, so every later sweep can start there instead of walking the whole
    /// panel: at ~10 ms a frame that is the difference between a sweep costing
    /// a second and costing a tenth of one.
    band_top: f32 = 0,
    band_bottom: f32 = 0,
    /// The same for the add palette's rows.
    palette: PaletteMap = .{},
    /// The `+` in the drawer's header, once found (it never moves).
    plus_button: ?Point = null,
    /// The tree's filter field, once found (it does not move either).
    filter_field: ?Point = null,
    /// Time spent inside `git` (the test's own reads; the checkpoints'
    /// three processes each are the session's). Reported, because on a
    /// Windows box a process spawn is most of what a gate costs.
    git_nanoseconds: u64 = 0,
    git_calls: u64 = 0,

    fn init(harness: *Harness, outcome: *RunOutcome) !Gate {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        // git on: the gate's evidence is the project's own history.
        var project = try Project.createWithOptions(allocator, root, "sandbox3d", "Gate7", .{ .git = true });
        project.deinit();
        // `blocking_io.io()` is the `Io` the editor's own session runs on
        // (`ProjectRuntime.start`), and it is what every `git` process is
        // spawned through, so the gate spawns them the way the editor does.
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        var chat = try ChatPane.initDemo(allocator, session);
        errdefer chat.deinit();
        return .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .preview = PreviewPane.init(
                allocator,
                harness.device.device,
                harness.device.queue,
                harness.device.instance,
                &harness.overlay.renderer,
                session,
            ),
            .chat = chat,
            .ctx = .{
                // Never dereferenced: the only two calls that would
                // (`setRelativeMouse`, on a right-drag) are camera gestures
                // this scenario does not make.
                .window = undefined,
                .now = 1.0,
                .dt = Session.fixed_dt,
                .settle_pass = true,
                .text_input_active = false,
                .fps = 60,
                .frame_ms = 16,
            },
            .harness = harness,
            .outcome = outcome,
        };
    }

    fn deinit(self: *Gate) void {
        self.preview.deinit();
        self.chat.deinit();
        self.session.deinit();
        // **A failed run leaves its evidence behind.** The project, its git
        // history and the `.replay`-style tape of every injected event are what
        // a person needs to see what the gate saw; deleting them turns a red
        // test into a sentence. A passing one is cleaned up as usual.
        if (self.outcome.failure != null) {
            std.debug.print("gate7: the failing run is kept at {s}\n", .{self.root});
        } else {
            self.tmp.cleanup();
        }
        allocator.free(self.root);
    }

    // ─── The frame ──────────────────────────────────────────────────────────

    /// The shell's layout, minus the title bar (which needs the OS window):
    /// chat | preview in the same `dvui.paned`, so each pane's rect is the rect
    /// it has in the editor — and then everything `game.runEditor` does between
    /// two frames, which is why it is at the END of the draw rather than after
    /// `Window.end` (the values it reads are settled either way, and this makes
    /// every `Harness` gesture helper work unchanged).
    pub fn draw(self: *Gate) void {
        // The same window frame `shell.Shell.draw` opens: two hairlines and a
        // padding that every edge in both panes is measured from, so a gate
        // that clicks by coordinate clicks where the editor draws.
        var root = ds.windowFrame(@src()).focused(true).draw();
        // …and claims the window chords there, before either pane draws
        // (`window_keys.claim`): Ctrl+S works wherever the pointer is.
        @import("window_keys.zig").claim(&self.ctx, &self.chat, &self.preview, root.data());

        var panes = dvui.paned(@src(), .{
            .direction = .horizontal,
            .collapsed_size = 0,
            .split_ratio = &self.ratio,
            .handle_size = 4,
        }, .{ .expand = .both, .background = false });
        self.ctx.composer_empty = self.chat.composerIsEmpty();
        if (panes.showFirst()) self.chat.draw(&self.ctx);
        if (panes.showSecond()) self.preview.draw(&self.ctx);
        panes.deinit();
        root.deinit();

        // `game.runEditor` steps 2 → 3: the text-input flag it reads off dvui,
        // the fixed simulation step, and `Shell.update`'s pointer hand-over.
        self.ctx.text_input_active = self.harness.window().textInputRequested() != null;
        self.session.tick(Session.fixed_dt);
        self.chat.direct_edits = &self.preview.direct_edits;
        self.chat.selection = &self.preview.drawer.state.selection;
        if (self.preview.takeKeepOffer()) |count| self.chat.offerKeepChanges(count);
        self.advance(Session.fixed_dt);
    }

    fn advance(self: *Gate, seconds: f64) void {
        self.now += seconds;
        self.ctx.now = self.now;
        self.frames += 1;
    }

    fn beginFrame(self: *Gate) !void {
        try self.harness.open();
    }

    fn endFrame(self: *Gate) !void {
        self.draw();
        try self.harness.close();
    }

    fn frame(self: *Gate) !void {
        try self.beginFrame();
        try self.endFrame();
    }

    /// `count` frames with nothing injected: dvui's layout is two-pass, so a
    /// widget is not where it belongs until the frame after it drew.
    fn settle(self: *Gate, count: usize) !void {
        for (0..count) |_| try self.frame();
    }

    /// Let the pending burst become its checkpoint: jump the clock past the
    /// quiet window and draw.
    fn quiesce(self: *Gate) !void {
        self.advance(quiet_jump);
        try self.settle(3);
    }

    /// Move, press, release on one point, in one frame, then settle.
    fn clickAt(self: *Gate, x: f32, y: f32) !void {
        try self.beginFrame();
        try self.harness.moveTo(x, y);
        try self.harness.press();
        try self.harness.release();
        try self.endFrame();
        try self.settle(2);
    }

    /// The same with a modifier held for the click only (Shift-click).
    fn clickAtMod(self: *Gate, x: f32, y: f32, mod: dvui.enums.Mod) !void {
        try self.beginFrame();
        try self.harness.holdMod(mod);
        try self.harness.moveTo(x, y);
        try self.harness.press();
        try self.harness.release();
        try self.harness.releaseMod(mod);
        try self.endFrame();
        try self.settle(2);
    }

    /// One key chord, then settle.
    fn key(self: *Gate, code: dvui.enums.Key, mod: dvui.enums.Mod) !void {
        try self.beginFrame();
        try self.harness.pressKeyMod(code, mod);
        try self.endFrame();
        try self.settle(2);
    }

    /// A press, `steps` frames of motion, two frames at rest, the release.
    fn dragTo(self: *Gate, from: Point, to: Point, steps: usize) !void {
        try self.harness.dragTo(self, from.x, from.y, to.x, to.y, steps);
    }

    /// The same with a modifier held for the whole gesture — what "Ctrl while
    /// dragging" means to the gizmo (`PreviewPane.snapping` is read off every
    /// mouse event's `mod`, and dvui stamps those from the last KEY event).
    fn dragToMod(self: *Gate, from: Point, to: Point, steps: usize, mod: dvui.enums.Mod) !void {
        try self.beginFrame();
        try self.harness.holdMod(mod);
        try self.endFrame();
        try self.harness.dragTo(self, from.x, from.y, to.x, to.y, steps);
        try self.beginFrame();
        try self.harness.releaseMod(mod);
        try self.endFrame();
    }

    // ─── Saying which step failed ───────────────────────────────────────────

    fn fail(self: *Gate, comptime format: []const u8, args: anytype) anyerror {
        var buffer: [192]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, format, args) catch "the step failed";
        self.outcome.steps[self.current.index()].note(text);
        std.debug.print("gate7 step {d} \"{s}\": {s}\n", .{
            self.current.index(),
            @tagName(self.current),
            text,
        });
        return error.GateStepFailed;
    }

    // ─── Reading the answer ─────────────────────────────────────────────────

    /// The status strip's current line — where a person sees a failure.
    fn notice(self: *const Gate) []const u8 {
        return self.preview.notice[0..self.preview.notice_len];
    }

    /// `git <args…>` in the project, stdout trimmed. Caller frees.
    fn git(self: *Gate, args: []const []const u8) ![]u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.append(allocator, "git");
        try argv.appendSlice(allocator, args);
        const started: std.Io.Timestamp = .now(blocking_io.io(), .awake);
        const run = try std.process.run(allocator, blocking_io.io(), .{
            .argv = argv.items,
            .cwd = .{ .path = self.root },
        });
        const ended: std.Io.Timestamp = .now(blocking_io.io(), .awake);
        self.git_nanoseconds += @intCast(@max(0, ended.nanoseconds - started.nanoseconds));
        self.git_calls += 1;
        defer allocator.free(run.stderr);
        errdefer allocator.free(run.stdout);
        if (!run.term.success()) return error.GitFailed;
        return run.stdout;
    }

    /// Every commit subject, newest first. Caller frees with `freeLines`.
    fn subjects(self: *Gate) ![][]u8 {
        const raw = try self.git(&.{ "log", "--format=%s" });
        defer allocator.free(raw);
        var lines: std.ArrayList([]u8) = .empty;
        errdefer {
            for (lines.items) |line| allocator.free(line);
            lines.deinit(allocator);
        }
        var walker = std.mem.splitScalar(u8, raw, '\n');
        while (walker.next()) |line| {
            const text = std.mem.trim(u8, line, " \r\t");
            if (text.len == 0) continue;
            try lines.append(allocator, try allocator.dupe(u8, text));
        }
        return lines.toOwnedSlice(allocator);
    }

    /// HEAD's subject. Caller frees.
    fn headSubject(self: *Gate) ![]u8 {
        const raw = try self.git(&.{ "log", "-1", "--format=%s" });
        defer allocator.free(raw);
        return allocator.dupe(u8, std.mem.trim(u8, raw, " \r\n"));
    }

    /// HEAD's subject must be exactly this.
    fn expectHead(self: *Gate, expected: []const u8) !void {
        const subject = try self.headSubject();
        defer allocator.free(subject);
        if (!std.mem.eql(u8, subject, expected)) {
            return self.fail("history says \"{s}\", the gate expects \"{s}\"", .{ subject, expected });
        }
    }

    /// HEAD's subject must start with `prefix` and end with `suffix` — for the
    /// captions that carry a measured number (a drag's metres).
    fn expectHeadAround(self: *Gate, prefix: []const u8, suffix: []const u8) !void {
        const subject = try self.headSubject();
        defer allocator.free(subject);
        if (!std.mem.startsWith(u8, subject, prefix) or !std.mem.endsWith(u8, subject, suffix)) {
            return self.fail("history says \"{s}\", the gate expects \"{s}…{s}\"", .{ subject, prefix, suffix });
        }
    }

    /// The open scene as it is on disk. Caller frees.
    fn sceneBytes(self: *Gate) ![]u8 {
        return self.session.project.readFile(allocator, "scenes/main.json", 4 * 1024 * 1024);
    }

    fn entityNamed(self: *Gate, name: []const u8) ?Entity {
        var iterator = self.session.world.entityIterator();
        while (iterator.next()) |entity| {
            const found = self.session.world.getName(entity) orelse continue;
            if (std.mem.eql(u8, found, name)) return entity;
        }
        return null;
    }

    fn needEntity(self: *Gate, name: []const u8) !Entity {
        return self.entityNamed(name) orelse self.fail("no entity called {s}", .{name});
    }

    fn worldPositionOf(self: *Gate, entity: Entity) math.Vec {
        return world_matrices.transformOf(&self.session.world, entity).position;
    }

    fn localOf(self: *Gate, entity: Entity) Transform {
        return (self.session.world.getComponent(entity, Transform) orelse &Transform.ident).*;
    }
};

fn freeLines(lines: [][]u8) void {
    for (lines) |line| allocator.free(line);
    allocator.free(lines);
}

// ─── Aiming ─────────────────────────────────────────────────────────────────

fn paneRect(gate: *Gate) !dvui.Rect.Physical {
    return gate.preview.content_rect orelse gate.fail("the preview never reported a rect", .{});
}

/// The drawer panel on screen: `InspectDrawer.draw` puts a `width`-wide panel
/// against the right edge of the preview's own area, fully out at `reveal = 1`.
fn drawerRect(gate: *Gate) !dvui.Rect.Physical {
    const rect = try paneRect(gate);
    const covered = inspect_drawer.width * gate.preview.drawer.reveal;
    return .{ .x = rect.x + rect.w - covered, .y = rect.y, .w = covered, .h = rect.h };
}

/// The camera the gizmo is drawn with, rebuilt exactly as
/// `PreviewPane.gizmoView` does — same matrices, same viewport, scale 1.
fn viewOf(gate: *Gate) !gizmo_mod.View {
    const rect = try paneRect(gate);
    const matrices = gate.preview.scene.cameraMatrices(rect.w / rect.h);
    return .{
        .view = matrices.view,
        .proj = matrices.proj,
        .width = rect.w,
        .height = rect.h,
        .scale = 1,
    };
}

/// Where the handles are: the world frame at the selection's composed centroid,
/// the same one `PreviewPane.gizmoFrame` builds while the space is `.world`.
fn frameOf(gate: *Gate, view: gizmo_mod.View) !gizmo_mod.Frame {
    const world = &gate.session.world;
    var total = math.vec3(0, 0, 0);
    var count: usize = 0;
    for (gate.preview.drawer.state.selection.slice()) |entity| {
        if (!world.hasComponent(entity, Transform)) continue;
        total += world_matrices.transformOf(world, entity).position;
        count += 1;
    }
    if (count == 0) return gate.fail("nothing is selected, so there is no gizmo to grab", .{});
    const origin = total / math.splat3(@as(f32, @floatFromInt(count)));
    return gizmo_mod.Frame.world(origin, view);
}

/// The two unit vectors a rotation ring is drawn on — `gizmo.ringBasis`, which
/// is private. Duplicated rather than exported: the copy is three lines and
/// `handlePoint` cross-checks every point it produces against the editor's own
/// `hitTest`, so a divergence shows up as "no point on the ring", by name.
fn ringBasis(axis: math.Vec) [2]math.Vec {
    const normal = math.normalize3(axis);
    const helper = if (@abs(normal[1]) < 0.9) math.vec3_up else math.vec3_right;
    const first = math.normalize3(math.cross3(helper, normal));
    const second = math.normalize3(math.cross3(normal, first));
    return .{ first, second };
}

/// **A pixel the editor's own hit test says is that handle.** Walking the
/// handle's geometry and then asking `gizmo.hitTest` is what makes this a test
/// of the drag rather than a test of the test's arithmetic: if the two ever
/// disagree the step fails with "no pixel of …", instead of pressing on air.
fn handlePoint(gate: *Gate, mode: gizmo_mod.Mode, want: gizmo_mod.Handle) !Point {
    const view = try viewOf(gate);
    const frame = try frameOf(gate, view);
    const rect = try paneRect(gate);
    const axis = switch (want) {
        .axis => |value| value,
        else => return gate.fail("only an axis handle can be aimed at", .{}),
    };

    if (mode == .rotate) {
        const radius = frame.px(gizmo_mod.ring_radius_px);
        const basis = ringBasis(frame.axisDir(axis));
        var degrees: f32 = 0;
        while (degrees < 360) : (degrees += 3) {
            const angle = math.toRadians(degrees);
            const point = frame.origin +
                basis[0] * math.splat3(@cos(angle) * radius) +
                basis[1] * math.splat3(@sin(angle) * radius);
            const projected = view.project(point) orelse continue;
            const hit = gizmo_mod.hitTest(mode, frame, view, projected.x, projected.y) orelse continue;
            if (!hit.eql(want)) continue;
            return .{ .x = rect.x + projected.x, .y = rect.y + projected.y };
        }
        return gate.fail("no pixel of the {s} ring is where the hit test wants it", .{axis.label()});
    }

    const direction = frame.axisDir(axis);
    var along: f32 = gizmo_mod.handle_start_px + 4;
    while (along <= gizmo_mod.handle_length_px) : (along += 3) {
        const point = frame.origin + direction * math.splat3(frame.px(along));
        const projected = view.project(point) orelse continue;
        const hit = gizmo_mod.hitTest(mode, frame, view, projected.x, projected.y) orelse continue;
        if (!hit.eql(want)) continue;
        return .{ .x = rect.x + projected.x, .y = rect.y + projected.y };
    }
    return gate.fail("no pixel of the {s} arrow is where the hit test wants it", .{axis.label()});
}

/// The gizmo's centre on screen, for a rotate drag's angles.
fn gizmoCentre(gate: *Gate) !Point {
    const view = try viewOf(gate);
    const frame = try frameOf(gate, view);
    const rect = try paneRect(gate);
    const projected = view.project(frame.origin) orelse
        return gate.fail("the gizmo's centre is off screen", .{});
    return .{ .x = rect.x + projected.x, .y = rect.y + projected.y };
}

// ─── Finding a widget that has no tag ───────────────────────────────────────

/// **Which palette row the pointer is over**, read out of dvui's own data store.
///
/// `inspect_drawer.drawPaletteRow` writes each row's hover flag through
/// `rowHoverStore(index + 0x200, hovered)`, which is
/// `dvui.dataGetPtrDefault(null, @fromBackingInt(0x5100 + key), "_zg_hover", …)`.
/// The palette rows carry no `Options.tag` — a tag has to be unique per frame
/// and the drawer spends its one on the component field a test asks for — so
/// this is the only thing on screen that says where a row is. Reading it is a
/// coupling, and a deliberate one: if that key ever changes the sweep finds
/// nothing and the step fails by name, rather than clicking the wrong row.
fn paletteRowHovered(index: usize) bool {
    const id: dvui.Id = @fromBackingInt(@as(u64, @intCast(0x5100 + 0x200 + index)));
    return dvui.dataGetPtrDefault(null, id, "_zg_hover", bool, false).*;
}

/// **Where every visible row is, swept once.**
///
/// A sweep costs one dvui frame per sample, so asking for six rows one at a
/// time is six sweeps of the same pixels. One pass records the first y at which
/// each row answers, and the map is reused until the list's SHAPE changes (a
/// different row count, a scroll, a different first or last row) — which is
/// exactly when a cached y would be wrong.
const RowMap = struct {
    const capacity: usize = 64;

    entities: [capacity]Entity = @splat(0),
    ys: [capacity]f32 = @splat(0),
    len: usize = 0,
    x: f32 = 0,
    signature: u64 = 0,
    valid: bool = false,

    fn find(self: *const RowMap, entity: Entity) ?Point {
        for (self.entities[0..self.len], self.ys[0..self.len]) |candidate, y| {
            if (candidate == entity) return .{ .x = self.x, .y = y };
        }
        return null;
    }
};

/// What makes a cached row map stale.
fn treeSignature(gate: *Gate) u64 {
    const drawer = &gate.preview.drawer;
    const rows = drawer.tree.rowSlice();
    var hash = std.hash.Wyhash.init(rows.len);
    hash.update(std.mem.asBytes(&drawer.treeScrollY()));
    for (rows) |row| hash.update(std.mem.asBytes(&row.entity));
    return hash.final();
}

/// Sweep the drawer once and record where each tree row answers to the pointer.
fn mapTreeRows(gate: *Gate) !void {
    const panel = try drawerRect(gate);
    const map = &gate.rows;
    map.* = .{ .x = panel.x + panel.w * 0.42, .signature = treeSignature(gate), .valid = true };
    // Over the NAME: left of the id, the eye, the lock and the `⋯`, all of
    // which claim their own clicks. `row_height` is 28 logical pixels, so a
    // 4 px step cannot step over a row.
    const from = if (gate.band_top > 0) gate.band_top else panel.y + 30;
    const to = if (gate.band_bottom > 0) gate.band_bottom else panel.y + 430;
    var y = from;
    var first_y: f32 = 0;
    while (y < to) : (y += 4) {
        try gate.beginFrame();
        try gate.harness.moveTo(map.x, y);
        try gate.endFrame();
        const hovered = gate.preview.drawer.hoveredRow() orelse continue;
        if (map.len > 0 and map.entities[map.len - 1] == hovered) {
            // Still the same row: keep the MIDDLE of the band it answers over,
            // not its first pixel. A partially clipped row answers to the
            // pointer over its whole height while only part of it can be
            // pressed, and the middle is the part most likely to be there.
            map.ys[map.len - 1] = (first_y + y) / 2;
            continue;
        }
        if (map.find(hovered) != null) continue;
        if (map.len == RowMap.capacity) break;
        first_y = y;
        map.entities[map.len] = hovered;
        map.ys[map.len] = y;
        map.len += 1;
    }
    if (map.len > 1 and gate.band_top == 0) {
        gate.band_top = @max(panel.y + 8, map.ys[0] - 40);
        gate.band_bottom = @min(panel.y + 430, map.ys[map.len - 1] + 40);
    }
}

/// Where `entity`'s row is, or null when it is not on screen (scrolled away,
/// or filtered out).
fn treeRowPoint(gate: *Gate, entity: Entity) !?Point {
    if (!gate.rows.valid or gate.rows.signature != treeSignature(gate)) try mapTreeRows(gate);
    return gate.rows.find(entity);
}

fn needTreeRow(gate: *Gate, entity: Entity) !Point {
    return (try treeRowPoint(gate, entity)) orelse
        gate.fail("entity {d} has no row on screen", .{entity});
}

/// Put the pointer over the picture, without clicking: what gives the preview
/// the keyboard back after the mouse has been in the chat column.
fn hoverPicture(gate: *Gate) !void {
    const rect = try paneRect(gate);
    try gate.beginFrame();
    try gate.harness.moveTo(rect.x + 80, rect.y + rect.h * 0.6);
    try gate.endFrame();
    try gate.settle(2);
}

/// One wheel notch over the tree's list.
fn wheelTree(gate: *Gate, ticks: f32) !void {
    const panel = try drawerRect(gate);
    try gate.beginFrame();
    try gate.harness.moveTo(panel.x + panel.w * 0.42, panel.y + 150);
    try gate.harness.wheel(ticks);
    try gate.endFrame();
    try gate.settle(2);
}

/// **Scroll until the row can actually be pressed.**
///
/// A row answers the pointer GEOMETRICALLY (`row_rect.contains(mouse_pt)` — the
/// tree needs that, because dvui reports `hovered` only for whoever holds the
/// capture and a drag's drop target would otherwise always be the source row).
/// The clip is a different question: a scrolled list draws its first and last
/// rows partly outside its own viewport, where the press never arrives. So a
/// row that is on the sweep's edge is scrolled into the middle first, which is
/// what a person does when a row is half cut off.
fn revealRow(gate: *Gate, entity: Entity) !Point {
    // Back to the top, then down a notch at a time — deterministic, and it
    // does not need to know which way the wanted row lies.
    for (0..6) |_| try wheelTree(gate, 120);
    var attempt: usize = 0;
    while (attempt < 10) : (attempt += 1) {
        gate.rows.valid = false;
        if (try treeRowPoint(gate, entity)) |point| {
            const index = for (gate.rows.entities[0..gate.rows.len], 0..) |candidate, at| {
                if (candidate == entity) break at;
            } else gate.rows.len;
            if (index > 0 and index + 1 < gate.rows.len) return point;
        }
        try wheelTree(gate, -120);
    }
    return gate.fail("{s}'s row never came fully into the list", .{
        gate.session.world.getName(entity) orelse "the entity",
    });
}

/// Click a row and check it took. ⚠ A row can report hover and still refuse a
/// click: the tree's hover is geometric, and a scrolled list draws its first
/// and last rows PARTLY outside its own viewport, where dvui's clip stops the
/// press from ever reaching them. So the map is re-swept and the row tried once
/// more before this is called a failure.
fn clickRow(gate: *Gate, entity: Entity, mod: dvui.enums.Mod) !void {
    for ([_]f32{ 0, 6, -6 }) |nudge| {
        // A row scrolled out of the list is scrolled back, as a person would:
        // a longer scene (the sandbox's Environment and metal crate) pushed
        // the Sphere off the top by the time step 12 wants it.
        const point = if (nudge == 0)
            (try treeRowPoint(gate, entity)) orelse try revealRow(gate, entity)
        else
            try revealRow(gate, entity);
        const y = point.y + nudge;
        if (mod == .none) try gate.clickAt(point.x, y) else try gate.clickAtMod(point.x, y, mod);
        if (gate.preview.drawer.state.selection.isSelected(entity)) return;
        gate.rows.valid = false;
    }
    return gate.fail("clicking {s}'s row did not select it", .{
        gate.session.world.getName(entity) orelse "the entity",
    });
}

/// The same idea for the add palette. Its list shifts by the height of the
/// destination row's checkbox, which is there only while something is selected,
/// so that is what the cache is keyed on.
const PaletteMap = struct {
    ys: [inspect_drawer.palette.len]f32 = @splat(0),
    found: [inspect_drawer.palette.len]bool = @splat(false),
    x: f32 = 0,
    with_selection: bool = false,
    valid: bool = false,
};

fn mapPaletteRows(gate: *Gate) !void {
    const panel = try drawerRect(gate);
    const map = &gate.palette;
    map.* = .{
        .x = panel.x + panel.w * 0.45,
        .with_selection = gate.preview.drawer.state.selected() != null,
        .valid = true,
    };
    var y = panel.y + 40;
    while (y < panel.y + 520) : (y += 5) {
        try gate.beginFrame();
        try gate.harness.moveTo(map.x, y);
        gate.draw();
        var index: usize = 0;
        while (index < inspect_drawer.palette.len) : (index += 1) {
            if (map.found[index] or !paletteRowHovered(index)) continue;
            map.found[index] = true;
            map.ys[index] = y + 2;
        }
        try gate.harness.close();
    }
}

fn paletteRowPoint(gate: *Gate, index: usize) !Point {
    const selected = gate.preview.drawer.state.selected() != null;
    if (!gate.palette.valid or gate.palette.with_selection != selected) try mapPaletteRows(gate);
    if (!gate.palette.found[index]) {
        return gate.fail("palette row {d} ({s}) is nowhere under the pointer", .{
            index,
            inspect_drawer.palette[index].title,
        });
    }
    return .{ .x = gate.palette.x, .y = gate.palette.ys[index] };
}

/// **The centre of one tool-bar chip, found by its tag.**
///
/// Every slot of the bar carries one (`preview_pane.Tool.tagName`), which is
/// what a gate presses it by: a coordinate derived from the bar's left edge is
/// a statement about a layout, and this one changed the day the bar became a
/// row with a scene title in it. `findClick` still sweeps a little around the
/// answer, so the press survives a chip's own padding moving.
fn toolPoint(gate: *Gate, slot: preview_pane_mod.Tool) !Point {
    const name = slot.tagName() orelse
        return gate.fail("{s} is not a chip and has no tag", .{@tagName(slot)});
    try gate.beginFrame();
    gate.draw();
    const found = dvui.tagGet(name);
    try gate.harness.close();
    if (found) |tagged| {
        if (tagged.visible and tagged.rect.w > 1) {
            const middle = tagged.rect.center();
            return .{ .x = middle.x, .y = middle.y };
        }
    }
    return gate.fail("the tool bar has no {s} chip on screen", .{name});
}

/// Click `guess`; if `Probe.check` does not come true, sweep a small grid
/// around it. Answers with the point that worked so a caller can keep it.
///
/// Every widget the gate has to press that carries no tag — the `+` in the
/// drawer's header, the bar's Play and
/// Stop — is found this way: the geometry says roughly where, and the MODEL
/// says whether the press landed. A layout token can move by a few pixels
/// without breaking the test, and a button that has genuinely gone away fails
/// with its own name in the message.
fn findClick(gate: *Gate, guess: Point, span_x: f32, span_y: f32, comptime Probe: type) !Point {
    if (try tryClick(gate, guess, Probe)) return guess;
    var dy: f32 = -span_y;
    while (dy <= span_y) : (dy += 5) {
        var dx: f32 = -span_x;
        while (dx <= span_x) : (dx += 5) {
            const point: Point = .{ .x = guess.x + dx, .y = guess.y + dy };
            if (try tryClick(gate, point, Probe)) return point;
        }
    }
    return gate.fail("nothing near ({d:.0}, {d:.0}) is {s}", .{ guess.x, guess.y, Probe.what });
}

fn tryClick(gate: *Gate, point: Point, comptime Probe: type) !bool {
    try gate.beginFrame();
    try gate.harness.moveTo(point.x, point.y);
    try gate.harness.press();
    try gate.harness.release();
    try gate.endFrame();
    try gate.frame();
    if (Probe.check(gate)) return true;
    Probe.undo(gate);
    return false;
}

const PalettePlus = struct {
    const what = "the drawer's + button";
    fn check(gate: *Gate) bool {
        return gate.preview.drawer.palette_open;
    }
    fn undo(gate: *Gate) void {
        // The button beside it closes the drawer; put it back.
        gate.preview.drawer.state.open = true;
    }
};

const AtSceneRoot = struct {
    const what = "the palette's \"at the scene root\" radio";
    fn check(gate: *Gate) bool {
        return gate.preview.drawer.palette_at_root;
    }
    fn undo(gate: *Gate) void {
        // A stray press must not close the palette or spawn anything.
        gate.preview.drawer.palette_open = true;
    }
};

const PlayButton = struct {
    const what = "the overlay bar's Play button";
    fn check(gate: *Gate) bool {
        return gate.session.play_state == .playing;
    }
    fn undo(_: *Gate) void {}
};

const StopButton = struct {
    const what = "the overlay bar's Stop button";
    fn check(gate: *Gate) bool {
        return gate.session.play_state == .stopped;
    }
    fn undo(_: *Gate) void {}
};

/// Open the add palette by pressing the `+` in the drawer's header, the way a
/// person does. The point is found once and kept: the header does not move.
fn openPalette(gate: *Gate) !void {
    if (gate.preview.drawer.palette_open) return;
    if (gate.plus_button) |point| {
        try gate.clickAt(point.x, point.y);
        if (gate.preview.drawer.palette_open) return;
        gate.plus_button = null;
    }
    const theme = ds.tokens.current;
    const panel = try drawerRect(gate);
    // `drawHeader`: [icon] Inspect [spacer] [+] [close], each a 28 px `.sm`
    // icon button, in a bar padded `space_md` × `space_sm`.
    const close_x = panel.x + panel.w - theme.space_md - 14;
    const guess: Point = .{
        .x = close_x - 28 - theme.space_sm,
        .y = panel.y + theme.space_sm + 14,
    };
    gate.plus_button = try findClick(gate, guess, 40, 18, PalettePlus);
}

// ─── The scene file ─────────────────────────────────────────────────────────

/// `scenes/main.json` as the person and the agent read it. Every position the
/// gate claims is checked HERE, not in the live world: an edit that never
/// reached the file is an edit that did not happen.
const SceneFile = struct {
    parsed: std.json.Parsed(std.json.Value),

    fn open(gate: *Gate) !SceneFile {
        const bytes = try gate.sceneBytes();
        defer allocator.free(bytes);
        return .{ .parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{
            .allocate = .alloc_always,
        }) };
    }

    fn deinit(self: *SceneFile) void {
        self.parsed.deinit();
    }

    fn entity(self: *const SceneFile, name: []const u8) ?std.json.Value {
        const entities = self.parsed.value.object.get("entities") orelse return null;
        for (entities.array.items) |row| {
            const found = row.object.get("name") orelse continue;
            if (found != .string) continue;
            if (std.mem.eql(u8, found.string, name)) return row;
        }
        return null;
    }

    fn need(self: *const SceneFile, gate: *Gate, name: []const u8) !std.json.Value {
        return self.entity(name) orelse gate.fail("{s} is not in the scene file", .{name});
    }

    fn component(row: std.json.Value, name: []const u8) ?std.json.Value {
        const list = row.object.get("components") orelse return null;
        return list.object.get(name);
    }

    fn number(value: std.json.Value) f32 {
        return switch (value) {
            .float => |live| @floatCast(live),
            .integer => |live| @floatFromInt(live),
            else => std.math.nan(f32),
        };
    }

    /// One lane of a vector field, straight out of the file.
    fn vectorLane(row: std.json.Value, component_name: []const u8, field: []const u8, lane: usize) ?f32 {
        const block = component(row, component_name) orelse return null;
        const vector = block.object.get(field) orelse return null;
        if (vector != .array or vector.array.items.len <= lane) return null;
        return number(vector.array.items[lane]);
    }

    fn scalar(row: std.json.Value, component_name: []const u8, field: []const u8) ?f32 {
        const block = component(row, component_name) orelse return null;
        const value = block.object.get(field) orelse return null;
        return number(value);
    }

    fn parentId(row: std.json.Value) ?i64 {
        const value = row.object.get("parent") orelse return null;
        return switch (value) {
            .integer => |live| live,
            else => null,
        };
    }

    fn id(row: std.json.Value) ?i64 {
        const value = row.object.get("id") orelse return null;
        return switch (value) {
            .integer => |live| live,
            else => null,
        };
    }
};

/// A field of the scene file must be this number.
fn expectFileNumber(gate: *Gate, what: []const u8, wanted: f32, found: ?f32, tolerance: f32) !void {
    const live = found orelse return gate.fail("{s} is not in the scene file", .{what});
    if (!(@abs(live - wanted) <= tolerance)) {
        return gate.fail("{s} is {d:.5} in the scene file, the gate expects {d:.5}", .{ what, live, wanted });
    }
}

// ─── The steps ──────────────────────────────────────────────────────────────

/// **1. The drawer opens on `I`**, with the pointer over the picture — which is
/// also what proves the preview owns the keyboard at all (`owns_keys` needs the
/// pointer over the pane and no text field focused).
fn stepOpenTheDrawer(gate: *Gate) !void {
    const rect = try paneRect(gate);
    // A click on the picture: it takes the keyboard off whatever had it, which
    // is what lets a single-key shortcut reach the pane at all. It also picks
    // whatever is under it — the sandbox's ground plane answers a ray through
    // most of the frame — so `Esc` clears the selection before the palette is
    // asked to add anything (with nothing selected it adds at the scene root,
    // and that is the state the first crate is placed from).
    try gate.clickAt(rect.x + 60, rect.y + 60);
    try gate.key(.escape, .none);
    try gate.key(.i, .none);
    // The drawer slides out over `slide_seconds`.
    try gate.settle(16);
    if (!gate.preview.drawer.state.open) return gate.fail("`I` did not open the drawer", .{});
    if (gate.preview.drawer.reveal < 0.99) {
        return gate.fail("the drawer stopped sliding at {d:.2}", .{gate.preview.drawer.reveal});
    }
    if (!gate.preview.drawer.state.selection.isEmpty()) {
        return gate.fail("a click on empty sky selected something", .{});
    }
}

/// **2. A crate from the `+` palette, at the scene root.**
fn stepAddTheFirstCrate(gate: *Gate) !void {
    try openPalette(gate);
    const row = try paletteRowPoint(gate, 1); // `inspect_drawer.palette[1]` is Cube
    try gate.clickAt(row.x, row.y);

    const crate = try gate.needEntity("Cube_2");
    const renderer = gate.session.world.getComponent(crate, components.MeshRenderer) orelse
        return gate.fail("Cube_2 has no MeshRenderer", .{});
    if (!std.mem.eql(u8, renderer.getMesh(), "cube")) {
        return gate.fail("Cube_2's mesh is \"{s}\"", .{renderer.getMesh()});
    }
    if (gate.session.world.getParent(crate) != null) {
        return gate.fail("Cube_2 was not added at the scene root", .{});
    }
    if (gate.preview.drawer.state.selected() != crate) {
        return gate.fail("the palette did not select what it spawned", .{});
    }
    try gate.quiesce();
    try gate.expectHead("edit: Added Cube_2 at the scene root");
}

/// **3. Raise it with the gizmo's +Y arrow, then `End` to drop it.**
///
/// `End` is the key that put a crate seven metres under the floor for a whole
/// gate run (the drop ray hit the ground plane's bounding SPHERE from inside),
/// so the assertion is the one the live drive made: the crate rests at exactly
/// y = 0.5, the half-height of a 1 m cube on a plane at zero.
fn stepRaiseAndDropTheFirstCrate(gate: *Gate) !void {
    const crate = try gate.needEntity("Cube_2");
    const before = gate.worldPositionOf(crate)[1];

    const arrow = try handlePoint(gate, .translate, .{ .axis = .y });
    try gate.dragTo(arrow, .{ .x = arrow.x, .y = arrow.y - 120 }, 6);
    const raised = gate.worldPositionOf(crate)[1];
    if (!(raised > before + 0.2)) {
        return gate.fail("the +Y arrow moved the crate from {d:.3} to {d:.3}", .{ before, raised });
    }
    try gate.quiesce();
    try gate.expectHeadAround("edit: Moved Cube_2 by (0.00, ", ", 0.00)");

    try gate.key(.end, .none);
    const dropped = gate.worldPositionOf(crate)[1];
    if (!(@abs(dropped - 0.5) < 1e-4)) {
        return gate.fail("`End` left the crate at y = {d:.5}, not on the floor at 0.5", .{dropped});
    }
    try gate.quiesce();
    try gate.expectHead("edit: Dropped 1 onto the surface below");

    var scene = try SceneFile.open(gate);
    defer scene.deinit();
    const row = try scene.need(gate, "Cube_2");
    try expectFileNumber(gate, "Cube_2's y", 0.5, SceneFile.vectorLane(row, "Transform", "position", 1), 1e-4);
}

/// **4 and 5. Two more crates**, each slid clear along X so the drop finds the
/// floor rather than the crate before it — and each added at the SCENE ROOT
/// with something already selected, which is what the palette's "at the scene
/// root" radio is for (the first gate run parented six crates under a Pile without
/// meaning to).
fn placeCrate(gate: *Gate, name: []const u8, pixels: f32) !void {
    try openPalette(gate);
    if (!gate.preview.drawer.palette_at_root) {
        // The "at the scene root" radio, by its tag — read inside a frame,
        // where dvui can be asked, after one has drawn this layout.
        try gate.frame();
        try gate.beginFrame();
        const radio = dvui.tagGet(inspect_drawer.palette_at_root_tag);
        try gate.endFrame();
        const found = radio orelse return gate.fail("the palette's \"at the scene root\" radio is not drawn", .{});
        const centre = found.rect.center();
        _ = try findClick(gate, .{ .x = centre.x, .y = centre.y }, 10, 6, AtSceneRoot);
    }
    const cube = try paletteRowPoint(gate, 1);
    try gate.clickAt(cube.x, cube.y);

    const crate = try gate.needEntity(name);
    if (gate.session.world.getParent(crate) != null) {
        return gate.fail("{s} was parented, not added at the scene root", .{name});
    }
    try gate.quiesce();
    var caption: [64]u8 = undefined;
    try gate.expectHead(try std.fmt.bufPrint(&caption, "edit: Added {s} at the scene root", .{name}));

    // Slide it along X, clear of the crates already down.
    const across = try handlePoint(gate, .translate, .{ .axis = .x });
    try gate.dragTo(across, .{ .x = across.x + pixels, .y = across.y }, 6);
    try gate.quiesce();
    var moved: [64]u8 = undefined;
    try gate.expectHeadAround(try std.fmt.bufPrint(&moved, "edit: Moved {s} by (", .{name}), "");

    // Up, then down onto the floor.
    const arrow = try handlePoint(gate, .translate, .{ .axis = .y });
    try gate.dragTo(arrow, .{ .x = arrow.x, .y = arrow.y - 110 }, 6);
    try gate.quiesce();
    try gate.key(.end, .none);
    const resting = gate.worldPositionOf(crate)[1];
    if (!(@abs(resting - 0.5) < 1e-4)) {
        return gate.fail("{s} rests at y = {d:.5}, not on the floor at 0.5", .{ name, resting });
    }
    try gate.quiesce();
    try gate.expectHead("edit: Dropped 1 onto the surface below");
}

fn stepAddSecondCrate(gate: *Gate) !void {
    try placeCrate(gate, "Cube_3", 140);
}

fn stepAddThirdCrate(gate: *Gate) !void {
    try placeCrate(gate, "Cube_4", -150);
}

/// **6. Rotate the third crate exactly 45° with `Ctrl` held.**
///
/// The press lands on a pixel `gizmo.hitTest` calls the Y ring; the release is
/// 47° further round the projected centre, and the 15° snap turns that into
/// exactly 45 — the clause the live drive spelled "one rotated exactly 45° with
/// snapping".
fn stepRotate45(gate: *Gate) !void {
    const crate = try gate.needEntity("Cube_4");
    try gate.key(.e, .none);
    if (gate.preview.gizmo.mode != .rotate) return gate.fail("`E` did not choose the rotate handles", .{});

    const centre = try gizmoCentre(gate);
    const grab = try handlePoint(gate, .rotate, .{ .axis = .y });
    const radius = @sqrt((grab.x - centre.x) * (grab.x - centre.x) + (grab.y - centre.y) * (grab.y - centre.y));
    const start_angle = std.math.atan2(grab.y - centre.y, grab.x - centre.x);
    const wanted = start_angle + math.toRadians(47.0);
    const release: Point = .{
        .x = centre.x + radius * @cos(wanted),
        .y = centre.y + radius * @sin(wanted),
    };
    try gate.dragToMod(grab, release, 8, @import("shortcuts.zig").primary_mod);

    // 45° about ±Y: the quaternion's y lane is ±sin(22.5°) and w is cos(22.5°).
    const turned = gate.localOf(crate);
    const lanes: [4]f32 = turned.rotation;
    const half = math.toRadians(22.5);
    if (!(@abs(@abs(lanes[1]) - @sin(half)) < 1e-4) or !(@abs(lanes[3] - @cos(half)) < 1e-4)) {
        return gate.fail("the crate's rotation is ({d:.4}, {d:.4}, {d:.4}, {d:.4}), not 45° about Y", .{
            lanes[0], lanes[1], lanes[2], lanes[3],
        });
    }
    try gate.quiesce();
    const subject = try gate.headSubject();
    defer allocator.free(subject);
    if (std.mem.indexOf(u8, subject, "45° about Y") == null or
        !std.mem.startsWith(u8, subject, "edit: Rotated Cube_4 by"))
    {
        return gate.fail("history says \"{s}\", the gate expects a 45° turn about Y", .{subject});
    }

    var scene = try SceneFile.open(gate);
    defer scene.deinit();
    const row = try scene.need(gate, "Cube_4");
    const stored = SceneFile.vectorLane(row, "Transform", "rotation", 3) orelse
        return gate.fail("Cube_4 has no rotation in the scene file", .{});
    if (!(@abs(stored - @cos(half)) < 1e-4)) {
        return gate.fail("the scene file's w lane is {d:.5}, not cos(22.5°)", .{stored});
    }
}

/// **7. `Ctrl+D` five times in a row.** The copies replace the selection, so
/// press two copies press one's copy — the chain that made `duplicate` read a
/// component out of memory it had just freed on the first gate run.
fn stepDuplicateFiveTimes(gate: *Gate) !void {
    const before = countCrates(gate);
    for (0..5) |_| try gate.key(.d, @import("shortcuts.zig").primary_mod);
    const after = countCrates(gate);
    if (after != before + 5) {
        return gate.fail("five Ctrl+D made {d} crates, not {d}", .{ after, before + 5 });
    }
    try gate.quiesce();
    // One burst, one checkpoint, and it says what happened five times rather
    // than inventing "Duplicated 5 entities".
    try gate.expectHead("edit: Duplicated Cube_4 ×5");

    // Six crates carrying the same intact fields: the copy is a copy.
    var scene = try SceneFile.open(gate);
    defer scene.deinit();
    const half = math.toRadians(22.5);
    for ([_][]const u8{ "Cube_4", "Cube_5", "Cube_6", "Cube_7", "Cube_8", "Cube_9" }) |name| {
        const row = try scene.need(gate, name);
        const mesh = SceneFile.component(row, "MeshRenderer") orelse
            return gate.fail("{s} lost its MeshRenderer in the copy", .{name});
        const value = mesh.object.get("mesh") orelse return gate.fail("{s} has no mesh", .{name});
        if (value != .string or !std.mem.eql(u8, value.string, "cube")) {
            return gate.fail("{s}'s mesh came out corrupt", .{name});
        }
        try expectFileNumber(gate, name, @cos(half), SceneFile.vectorLane(row, "Transform", "rotation", 3), 1e-4);
        try expectFileNumber(gate, name, 0.5, SceneFile.vectorLane(row, "Transform", "position", 1), 1e-4);
    }
}

fn countCrates(gate: *Gate) usize {
    var found: usize = 0;
    var iterator = gate.session.world.entityIterator();
    while (iterator.next()) |entity| {
        const name = gate.session.world.getName(entity) orelse continue;
        if (std.mem.startsWith(u8, name, "Cube_")) found += 1;
    }
    return found;
}

/// **8. An Empty, at the scene root.**
fn stepAddAnEmpty(gate: *Gate) !void {
    try openPalette(gate);
    const row = try paletteRowPoint(gate, 0); // `palette[0]` is Empty
    try gate.clickAt(row.x, row.y);
    const empty = try gate.needEntity("Empty");
    if (gate.session.world.getParent(empty) != null) {
        return gate.fail("the Empty was parented under the selection", .{});
    }
    try gate.quiesce();
    try gate.expectHead("edit: Added Empty at the scene root");
}

/// **9. `F2` on the row, type Pile, Enter.** The rename field has to TAKE the
/// keyboard: without that the letters run shortcuts instead (`i` closed the
/// drawer, `e` switched the gizmo mode — the first gate run).
fn stepRenameToPile(gate: *Gate) !void {
    const empty = try gate.needEntity("Empty");
    try clickRow(gate, empty, .none);
    try gate.key(.f2, .none);
    if (gate.preview.drawer.rename_entity != empty) {
        return gate.fail("`F2` did not open the rename field", .{});
    }
    try gate.settle(2);

    try gate.beginFrame();
    try gate.harness.typeText("Pile");
    try gate.endFrame();
    try gate.settle(2);
    try gate.key(.enter, .none);
    try gate.settle(2);

    const name = gate.session.world.getName(empty) orelse "";
    if (!std.mem.eql(u8, name, "Pile")) {
        return gate.fail("the row is called \"{s}\" after typing Pile", .{name});
    }
    try gate.quiesce();
    try gate.expectHead("edit: Renamed Empty to Pile");
}

/// **10. Filter the tree, then Shift-click a range of six.**
fn stepFilterAndShiftClick(gate: *Gate) !void {
    const first = try gate.needEntity("Cube_4");
    const last = try gate.needEntity("Cube_9");
    try typeIntoFilter(gate, "Cube_");
    if (gate.preview.drawer.tree.rowSlice().len != 8) {
        return gate.fail("the \"Cube_\" filter shows {d} rows, not 8", .{
            gate.preview.drawer.tree.rowSlice().len,
        });
    }

    try clickRow(gate, first, .none);
    try clickRow(gate, last, .lshift);

    const selection = &gate.preview.drawer.state.selection;
    if (selection.count() != 6) {
        return gate.fail("the Shift-click selected {d} rows, not 6", .{selection.count()});
    }
    for ([_][]const u8{ "Cube_4", "Cube_5", "Cube_6", "Cube_7", "Cube_8", "Cube_9" }) |name| {
        const entity = try gate.needEntity(name);
        if (!selection.isSelected(entity)) return gate.fail("{s} is not in the range", .{name});
    }
}

/// Click the tree's filter field and type into it. The field carries no tag, so
/// it is found by outcome: a click, a letter, and "did the filter change".
fn typeIntoFilter(gate: *Gate, text: []const u8) !void {
    const drawer = &gate.preview.drawer;
    const theme = ds.tokens.current;
    const panel = try drawerRect(gate);
    // ⚠ **Not "above the first row".** The tree's rows report hover
    // GEOMETRICALLY (`row_rect.contains(mouse_pt)`, on purpose — a drag's drop
    // target cannot use dvui's `hovered`), and a scrolled list draws its first
    // partial row ABOVE its own viewport, where the clip hides it. So the
    // topmost point that answers "a row is here" can be over the filter field
    // itself, and searching upward from it walks off the top of the window.
    // The header is what the field is measured from instead: a bar padded
    // `space_sm` around one 28 px `.sm` icon button, then the tree's own
    // `space_sm` padding.
    const header = 2 * theme.space_sm + 28 + theme.border_width;
    var offset: f32 = 2;
    while (offset <= 56) : (offset += 4) {
        const y = panel.y + header + offset;
        try gate.clickAt(panel.x + panel.w * 0.42, y);
        // A stray press must never leave the palette open over the tree.
        if (drawer.palette_open) drawer.palette_open = false;
        try gate.beginFrame();
        try gate.harness.typeText("z");
        try gate.endFrame();
        try gate.settle(1);
        if (std.mem.indexOfScalar(u8, &drawer.search, 'z') != null) {
            gate.filter_field = .{ .x = panel.x + panel.w * 0.42, .y = y };
            // Clear what the probe typed (select all, then delete the
            // selection - see `clearFilter`) and type the real filter.
            try gate.key(.a, Harness.select_all_mod);
            try gate.key(.backspace, .none);
            try gate.beginFrame();
            try gate.harness.typeText(text);
            try gate.endFrame();
            try gate.settle(2);
            const typed = std.mem.sliceTo(&drawer.search, 0);
            if (!std.mem.eql(u8, typed, text)) {
                return gate.fail("the filter holds \"{s}\", not \"{s}\"", .{ typed, text });
            }
            return;
        }
    }
    return gate.fail("the tree's filter field is nowhere above the first row", .{});
}

/// Empty the filter field: click into it, select all, delete the selection.
fn clearFilter(gate: *Gate) !void {
    const drawer = &gate.preview.drawer;
    if (std.mem.sliceTo(&drawer.search, 0).len == 0) return;
    // The field lost the keyboard the moment a row was clicked, and a key
    // sent to nothing deletes nothing at all.
    const field = gate.filter_field orelse return gate.fail("the filter field was never found", .{});
    try gate.clickAt(field.x, field.y);
    // ⚠ `Ctrl+A` first. A click into a text entry puts the caret where the
    // POINTER is, and a click to the right of five characters of text leaves
    // it at 0 - where backspace deletes nothing, silently, however many times
    // it is pressed (five presses, five identical prints, one wasted run).
    // Selecting all and deleting the selection is what the live drive did,
    // and it does not depend on where the click landed.
    try gate.key(.a, Harness.select_all_mod);
    try gate.key(.backspace, .none);
    if (std.mem.sliceTo(&drawer.search, 0).len != 0) {
        return gate.fail("the filter still holds \"{s}\"", .{std.mem.sliceTo(&drawer.search, 0)});
    }
    try gate.settle(2);
}

/// **11. Drag one of the six rows onto Pile.** The whole selection comes along,
/// every world transform is kept, and the drop target is the row the pointer
/// was over as the frame ended — never dvui's `hovered`, which during a drag
/// belongs to whoever captured the press.
fn stepDragOntoPile(gate: *Gate) !void {
    try clearFilter(gate);
    const pile = try gate.needEntity("Pile");
    const source = try gate.needEntity("Cube_4");

    var before: [6]math.Vec = undefined;
    const names = [_][]const u8{ "Cube_4", "Cube_5", "Cube_6", "Cube_7", "Cube_8", "Cube_9" };
    for (names, 0..) |name, index| before[index] = gate.worldPositionOf(try gate.needEntity(name));

    // Both rows have to be on screen at once; the unfiltered tree is longer
    // than the list, so scroll until they are.
    var attempts: usize = 0;
    var from = try treeRowPoint(gate, source);
    var onto = try treeRowPoint(gate, pile);
    while ((from == null or onto == null) and attempts < 8) : (attempts += 1) {
        const panel = try drawerRect(gate);
        try gate.beginFrame();
        try gate.harness.moveTo(panel.x + panel.w * 0.42, panel.y + 150);
        try gate.harness.wheel(-120);
        try gate.endFrame();
        try gate.settle(2);
        from = try treeRowPoint(gate, source);
        onto = try treeRowPoint(gate, pile);
    }
    const start = from orelse return gate.fail("Cube_4's row never came on screen", .{});
    const target = onto orelse return gate.fail("Pile's row never came on screen", .{});

    try gate.dragTo(start, target, 6);
    try gate.settle(2);

    for (names, 0..) |name, index| {
        const entity = try gate.needEntity(name);
        const parent = gate.session.world.getParent(entity) orelse
            return gate.fail("{s} was not parented by the drag", .{name});
        if (parent != pile) return gate.fail("{s} landed under entity {d}, not Pile", .{ name, parent });
        const now = gate.worldPositionOf(entity);
        inline for (0..3) |lane| {
            if (!(@abs(now[lane] - before[index][lane]) < 1e-4)) {
                return gate.fail("{s} moved when it was parented", .{name});
            }
        }
    }
    try gate.quiesce();
    try gate.expectHead("edit: Parented 6 entities under Pile");

    var scene = try SceneFile.open(gate);
    defer scene.deinit();
    const pile_row = try scene.need(gate, "Pile");
    const pile_id = SceneFile.id(pile_row) orelse return gate.fail("Pile has no id in the scene file", .{});
    for (names) |name| {
        const row = try scene.need(gate, name);
        const parent = SceneFile.parentId(row) orelse
            return gate.fail("{s} has no parent in the scene file", .{name});
        if (parent != pile_id) {
            return gate.fail("the scene file puts {s} under {d}, not under Pile ({d})", .{ name, parent, pile_id });
        }
    }
}

/// **12. Move Pile as one.** Every child's world delta has to equal the
/// parent's — the clause that failed the first run, when parent transforms were
/// composed only in the ops layer and children stayed where they were.
fn stepMovePile(gate: *Gate) !void {
    const pile = try gate.needEntity("Pile");
    try clickRow(gate, pile, .none);
    try gate.key(.w, .none);
    if (gate.preview.gizmo.mode != .translate) return gate.fail("`W` did not choose the move handles", .{});

    const names = [_][]const u8{ "Cube_4", "Cube_5", "Cube_6", "Cube_7", "Cube_8", "Cube_9" };
    var before_children: [6]math.Vec = undefined;
    var before_locals: [6]math.Vec = undefined;
    for (names, 0..) |name, index| {
        const entity = try gate.needEntity(name);
        before_children[index] = gate.worldPositionOf(entity);
        before_locals[index] = gate.localOf(entity).position;
    }
    const before_pile = gate.worldPositionOf(pile);

    const arrow = try handlePoint(gate, .translate, .{ .axis = .x });
    try gate.dragTo(arrow, .{ .x = arrow.x + 130, .y = arrow.y }, 6);

    const delta = gate.worldPositionOf(pile) - before_pile;
    if (!(@abs(delta[0]) > 0.2)) {
        return gate.fail("Pile moved {d:.4} m along X", .{delta[0]});
    }
    for (names, 0..) |name, index| {
        const entity = try gate.needEntity(name);
        const child_delta = gate.worldPositionOf(entity) - before_children[index];
        inline for (0..3) |lane| {
            if (!(@abs(child_delta[lane] - delta[lane]) < 1e-4)) {
                return gate.fail("{s} moved by ({d:.4}, {d:.4}, {d:.4}), Pile by ({d:.4}, {d:.4}, {d:.4})", .{
                    name,
                    child_delta[0],
                    child_delta[1],
                    child_delta[2],
                    delta[0],
                    delta[1],
                    delta[2],
                });
            }
        }
        // …and the FILE still stores the child's own untouched local.
        const local = gate.localOf(entity).position;
        inline for (0..3) |lane| {
            if (!(@abs(local[lane] - before_locals[index][lane]) < 1e-5)) {
                return gate.fail("{s}'s local position changed when its parent moved", .{name});
            }
        }
    }
    try gate.quiesce();
    try gate.expectHeadAround("edit: Moved Pile by (", ")");
}

/// **13. Play, tune the ball's bounce, and see it recorded.**
fn stepTuneWhilePlaying(gate: *Gate) !void {
    const sphere = try gate.needEntity("Sphere");
    const body = gate.session.world.getComponent(sphere, components.RigidBody) orelse
        return gate.fail("the sandbox's Sphere has no RigidBody", .{});
    const before = body.restitution;

    // Play, from the bar's own button — found BY TAG. It used to be arithmetic
    // off the bar's left edge plus a sweep for the slop, which only worked
    // while Play was the first thing in the row; the bar carries a scene title
    // at its left now and centres its chips in what is left.
    const play = try toolPoint(gate, .play);
    _ = try findClick(gate, play, 12, 12, PlayButton);
    try gate.settle(30);
    if (gate.session.play_state != .playing) return gate.fail("the scene is not playing", .{});

    // Select the ball in the tree, and put a mouse on its Bounciness slider.
    try clickRow(gate, sphere, .none);
    gate.preview.drawer.tag_field = .{ .component = "RigidBody", .field = "restitution" };
    try gate.settle(3);
    const field = try revealTaggedField(gate);

    // `drawField` is [label] [slider] [number]: the slider is what fills the
    // gap between the fixed-width label column and the number box.
    const middle = field.y + field.h / 2;
    try gate.dragTo(
        .{ .x = field.x - 60, .y = middle },
        .{ .x = field.x - 18, .y = middle },
        4,
    );

    const tuned = gate.session.world.getComponent(sphere, components.RigidBody).?.restitution;
    if (!(tuned > before + 0.01)) {
        return gate.fail("the Bounciness slider left restitution at {d:.4}", .{tuned});
    }
    if (gate.session.play_changes.count() != 1) {
        return gate.fail("{d} play-mode edits were recorded, not 1", .{gate.session.play_changes.count()});
    }
}

/// Scroll the drawer until the middle of the tagged field, which is what is
/// pressed, is on screen, and answer its rect.
fn revealTaggedField(gate: *Gate) !dvui.Rect.Physical {
    const panel = try drawerRect(gate);
    var attempts: usize = 0;
    while (attempts < 14) : (attempts += 1) {
        try gate.beginFrame();
        gate.draw();
        const found = dvui.tagGet(inspect_drawer.scalar_field_tag);
        try gate.harness.close();
        if (found) |tagged| {
            const fields = gate.preview.drawer.panelMeasure().viewport;
            const middle = tagged.rect.y + tagged.rect.h / 2;
            if (tagged.visible and middle > fields.y + 2 and middle < fields.y + fields.h - 2) return tagged.rect;
        }
        try gate.beginFrame();
        try gate.harness.moveTo(panel.x + panel.w * 0.5, panel.y + panel.h * 0.75);
        try gate.harness.wheel(-120);
        try gate.endFrame();
        try gate.settle(2);
    }
    return gate.fail("the Bounciness field never came on screen", .{});
}

/// **14. Stop, then Keep.** Stop restores the world; the card in the chat
/// offers the change back, and pressing it is a `.direct_edit` checkpoint —
/// the human's own action, not an agent turn (which is what the commit said on
/// the second run).
fn stepKeepThePlayChange(gate: *Gate) !void {
    const sphere = try gate.needEntity("Sphere");
    const tuned = gate.session.world.getComponent(sphere, components.RigidBody).?.restitution;

    const stop = try toolPoint(gate, .stop);
    _ = try findClick(gate, stop, 12, 12, StopButton);
    try gate.settle(4);

    const restored = gate.session.world.getComponent(sphere, components.RigidBody).?.restitution;
    if (!(@abs(restored - 0.6) < 1e-5)) {
        return gate.fail("Stop left restitution at {d:.4} instead of restoring 0.6", .{restored});
    }

    // The card, and the button on it, in the chat column.
    try gate.settle(4);
    var attempts: usize = 0;
    while (attempts < 10) : (attempts += 1) {
        try gate.beginFrame();
        gate.draw();
        const found = dvui.tagGet(ChatPane.keep_button_tag);
        try gate.harness.close();
        if (found) |tagged| {
            if (tagged.visible) {
                const middle = tagged.rect.center();
                try gate.clickAt(middle.x, middle.y);
                break;
            }
        }
        try gate.settle(2);
    } else return gate.fail("the Keep card never offered a button", .{});
    try gate.settle(3);

    const kept = gate.session.world.getComponent(sphere, components.RigidBody).?.restitution;
    if (!(@abs(kept - tuned) < 1e-5)) {
        return gate.fail("Keep left restitution at {d:.4}, not the tuned {d:.4}", .{ kept, tuned });
    }
    try gate.expectHead("edit: Kept 1 play-mode change");
    const newest = gate.preview.direct_edits.get(0) orelse
        return gate.fail("the agent's context ring says nothing about the Keep", .{});
    if (!std.mem.eql(u8, newest, "Kept 1 play-mode change")) {
        return gate.fail("the context ring's newest line is \"{s}\"", .{newest});
    }

    var scene = try SceneFile.open(gate);
    defer scene.deinit();
    const row = try scene.need(gate, "Sphere");
    try expectFileNumber(gate, "the Sphere's restitution", tuned, SceneFile.scalar(row, "RigidBody", "restitution"), 1e-4);
}

/// **15. `Ctrl+Z` three times.** Each one is a git revert, and the strip says
/// what moved — the run where undo stopped after one step is why every one of
/// the three is checked, not just the last.
fn stepUndoThreeTimes(gate: *Gate) !void {
    // ⚠ The pointer is still on the Keep button, in the CHAT column, and the
    // preview owns the keyboard only while the pointer is over it
    // (`PreviewPane.processInput`: `owns_keys = (hovered or looking) and
    // !text_input_active`). Without this the three `Ctrl+Z` go nowhere and the
    // history does not move — which is exactly what a person sees if they press
    // it with the mouse parked over the chat.
    try hoverPicture(gate);
    const wanted = [_][]const u8{
        "Kept 1 play-mode change",
        "Moved Pile by (",
        "Parented 6 entities under Pile",
    };
    for (wanted, 0..) |caption, index| {
        try gate.key(.z, @import("shortcuts.zig").primary_mod);
        try gate.settle(2);
        const subject = try gate.headSubject();
        defer allocator.free(subject);
        if (!std.mem.startsWith(u8, subject, "Revert \"edit: ")) {
            return gate.fail("undo {d} committed \"{s}\"", .{ index + 1, subject });
        }
        if (std.mem.indexOf(u8, subject, caption) == null) {
            return gate.fail("undo {d} reverted \"{s}\", not \"{s}\"", .{ index + 1, subject, caption });
        }
        const said = gate.notice();
        if (!std.mem.startsWith(u8, said, "Undid: ")) {
            return gate.fail("the strip says \"{s}\" after undo {d}", .{ said, index + 1 });
        }
    }
    // The world came back with it: the six crates are unparented again.
    const cube = try gate.needEntity("Cube_4");
    if (gate.session.world.getParent(cube) != null) {
        return gate.fail("three undos left Cube_4 parented", .{});
    }
}

/// **16. `Ctrl+Y` once.** git 2.36 and later spell a revert of a revert
/// `Reapply "…"` rather than nesting `Revert "Revert "…""`, and the history
/// model has to know both.
fn stepRedoOnce(gate: *Gate) !void {
    try gate.key(.y, @import("shortcuts.zig").primary_mod);
    try gate.settle(2);
    const subject = try gate.headSubject();
    defer allocator.free(subject);
    if (!std.mem.startsWith(u8, subject, "Reapply \"") or
        std.mem.indexOf(u8, subject, "Parented 6 entities under Pile") == null)
    {
        return gate.fail("redo committed \"{s}\"", .{subject});
    }
    const cube = try gate.needEntity("Cube_4");
    const pile = try gate.needEntity("Pile");
    if (gate.session.world.getParent(cube) != pile) {
        return gate.fail("the redo did not put Cube_4 back under Pile", .{});
    }
    const said = gate.notice();
    if (!std.mem.startsWith(u8, said, "Redid: ")) {
        return gate.fail("the strip says \"{s}\" after the redo", .{said});
    }
}

/// **17. `Ctrl+S`.** The save op re-remembers the path it is handed, and used
/// to free the caller's own buffer doing it: the strip printed `Saved UUUU…`,
/// or the log line crashed.
fn stepSaveWithCtrlS(gate: *Gate) !void {
    try gate.key(.s, @import("shortcuts.zig").primary_mod);
    try gate.settle(2);
    const said = gate.notice();
    if (!std.mem.eql(u8, said, "Saved scenes/main.json")) {
        return gate.fail("the strip says \"{s}\" after Ctrl+S", .{said});
    }
    const open = gate.session.scene_path orelse return gate.fail("the session forgot the scene path", .{});
    if (!std.mem.eql(u8, open, "scenes/main.json")) {
        return gate.fail("the session's scene path is \"{s}\"", .{open});
    }
}

/// **18. What the agent is told.** The paid turn is out of scope; the lines it
/// would be answered from are not. `ChatPane.withContext` prints
/// `direct_edits` newest first, one `- <caption>` per entry, under a heading
/// that tells the agent to answer from the list rather than reach for a tool.
fn stepTheAgentContext(gate: *Gate) !void {
    if (gate.chat.direct_edits != &gate.preview.direct_edits) {
        return gate.fail("the chat pane is not reading the preview's edit ring", .{});
    }
    if (gate.chat.selection != &gate.preview.drawer.state.selection) {
        return gate.fail("the chat pane is not reading the shared selection", .{});
    }
    const ring = &gate.preview.direct_edits;
    if (ring.count() != 3) return gate.fail("the ring holds {d} lines, not 3", .{ring.count()});
    const expected = [_][]const u8{ "Redid: ", "Undid: ", "Undid: " };
    for (expected, 0..) |prefix, index| {
        const line = ring.get(index) orelse return gate.fail("the ring has no line {d}", .{index});
        if (!std.mem.startsWith(u8, line, prefix)) {
            return gate.fail("context line {d} is \"{s}\", expected \"{s}…\"", .{ index, line, prefix });
        }
    }
    // The newest names the thing the redo put back, in the words the edit was
    // made with.
    const newest = ring.get(0).?;
    if (std.mem.indexOf(u8, newest, "Parented 6 entities under Pile") == null) {
        return gate.fail("the newest context line is \"{s}\"", .{newest});
    }
}

// ─── The run ────────────────────────────────────────────────────────────────

const Plan = struct { which: Step, run: *const fn (*Gate) anyerror!void };

const plan = [_]Plan{
    .{ .which = .open_the_drawer, .run = stepOpenTheDrawer },
    .{ .which = .add_the_first_crate, .run = stepAddTheFirstCrate },
    .{ .which = .raise_and_drop_the_first_crate, .run = stepRaiseAndDropTheFirstCrate },
    .{ .which = .add_and_place_the_second_crate, .run = stepAddSecondCrate },
    .{ .which = .add_and_place_the_third_crate, .run = stepAddThirdCrate },
    .{ .which = .rotate_45_with_snapping, .run = stepRotate45 },
    .{ .which = .duplicate_five_times, .run = stepDuplicateFiveTimes },
    .{ .which = .add_an_empty, .run = stepAddAnEmpty },
    .{ .which = .rename_it_pile_with_f2, .run = stepRenameToPile },
    .{ .which = .filter_and_shift_click_six, .run = stepFilterAndShiftClick },
    .{ .which = .drag_a_row_onto_pile, .run = stepDragOntoPile },
    .{ .which = .move_pile_as_one, .run = stepMovePile },
    .{ .which = .tune_the_bounce_while_playing, .run = stepTuneWhilePlaying },
    .{ .which = .keep_the_play_change, .run = stepKeepThePlayChange },
    .{ .which = .undo_three_times, .run = stepUndoThreeTimes },
    .{ .which = .redo_once, .run = stepRedoOnce },
    .{ .which = .save_with_ctrl_s, .run = stepSaveWithCtrlS },
    .{ .which = .the_agent_context, .run = stepTheAgentContext },
};

comptime {
    if (plan.len != step_count) @compileError("every Step needs a row in the plan");
}

/// What one run leaves behind for the determinism check.
const Evidence = struct {
    scene: []u8,
    captions: [][]u8,

    fn deinit(self: *Evidence) void {
        allocator.free(self.scene);
        freeLines(self.captions);
    }

    /// Kept until the process ends.
    fn copy(self: *const Evidence, keeper: std.mem.Allocator) !Evidence {
        const captions = try keeper.alloc([]u8, self.captions.len);
        for (captions, self.captions) |*kept, line| kept.* = try keeper.dupe(u8, line);
        return .{ .scene = try keeper.dupe(u8, self.scene), .captions = captions };
    }
};

/// Perform the gate. Every step is named before it runs, so a failure inside
/// one is reported against it.
fn runTheGate(gate: *Gate) !Evidence {
    // The layout has to be settled before anything is aimed at.
    try gate.settle(6);
    for (plan) |row| {
        gate.current = row.which;
        const slot = &gate.outcome.steps[row.which.index()];
        slot.ran = true;
        const step_started: std.Io.Timestamp = .now(blocking_io.io(), .awake);
        const frames_before = gate.frames;
        defer {
            const step_ended: std.Io.Timestamp = .now(blocking_io.io(), .awake);
            slot.nanoseconds = @intCast(@max(0, step_ended.nanoseconds - step_started.nanoseconds));
            slot.frames = gate.frames - frames_before;
        }
        row.run(gate) catch |err| {
            slot.note(@errorName(err));
            std.debug.print("gate7 step {d} \"{s}\" failed: {s}\n", .{
                row.which.index(),
                @tagName(row.which),
                @errorName(err),
            });
            return err;
        };
        // A step that "passed" while the editor was telling the person it had
        // failed did not pass (the gate's "zero errors in the log" clause, read
        // where a person reads it).
        const said = gate.notice();
        if (std.mem.indexOf(u8, said, "failed") != null or std.mem.indexOf(u8, said, "Could not") != null) {
            slot.note(said);
            std.debug.print("gate7 step \"{s}\" left the strip saying \"{s}\"\n", .{ @tagName(row.which), said });
            return error.GateStepFailed;
        }
        slot.ok = true;
    }
    return .{ .scene = try gate.sceneBytes(), .captions = try gate.subjects() };
}

/// True when this machine has a usable `git`. A test that cannot run one is
/// skipped, not failed (the rule `history_flow_tests.zig` set).
fn hasGit() bool {
    const run = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(run.stdout);
    defer allocator.free(run.stderr);
    return run.term.success();
}

/// One whole run on a fresh project, timed, with its outcome recorded.
fn performRun(harness: *Harness, outcome: *RunOutcome, tape: ?*harness_mod.Recording) !Evidence {
    var gate = try Gate.init(harness, outcome);
    defer gate.deinit();
    harness.tape = tape;
    defer harness.tape = null;
    const started: std.Io.Timestamp = .now(blocking_io.io(), .awake);
    const evidence = runTheGate(&gate) catch |err| {
        outcome.failure = err;
        // The tape goes down with the failing run, not after it: this is the
        // case it exists for.
        if (tape) |live| {
            const bytes = writeTape(&gate, live) catch 0;
            std.debug.print("gate7: {d} injected events written ({d} bytes of JSON Lines)\n", .{ live.len, bytes });
        }
        return err;
    };
    const ended: std.Io.Timestamp = .now(blocking_io.io(), .awake);
    outcome.nanoseconds = @intCast(@max(0, ended.nanoseconds - started.nanoseconds));
    outcome.git_nanoseconds = gate.git_nanoseconds;
    outcome.git_calls = gate.git_calls;
    if (tape) |live| {
        outcome.tape_events = live.len;
        outcome.tape_bytes = writeTape(&gate, live) catch 0;
        outcome.tape_dropped = live.dropped;
    }
    return evidence;
}

// ─── One run, shared by every per-step test ─────────────────────────────────

/// The run the per-step tests read. Performed once, by whichever test asks
/// first; everything it allocated is freed inside that test, and only the
/// fixed-size outcome and a copy of what it wrote survive.
var shared_outcome: RunOutcome = .{};
var shared_evidence: ?Evidence = null;
var shared_done = false;

fn sharedRun() *const RunOutcome {
    if (shared_done) return &shared_outcome;
    shared_done = true;
    if (!hasGit()) {
        shared_outcome.skipped = true;
        return &shared_outcome;
    }
    var harness = harness_mod.openShared(allocator, window_width, window_height) catch {
        shared_outcome.skipped = true;
        return &shared_outcome;
    };
    defer harness.deinit();
    log_buffer.clear();
    // Half a megabyte of rows: on the heap, not in this frame.
    const tape = allocator.create(harness_mod.Recording) catch {
        shared_outcome.skipped = true;
        return &shared_outcome;
    };
    defer allocator.destroy(tape);
    tape.* = .{};
    var evidence = performRun(&harness, &shared_outcome, tape) catch return &shared_outcome;
    defer evidence.deinit();
    shared_evidence = evidence.copy(std.heap.page_allocator) catch null;
    return &shared_outcome;
}

/// **Write the run's input tape into the project**, as JSON Lines, beside the
/// history it produced — `.zigame/` is git-ignored in every project the engine
/// creates, so it never lands in a checkpoint's diff.
///
/// This is the half of a bug report a screenshot cannot carry: every mouse
/// move, press, key and wheel notch the run injected, at the frame it arrived,
/// in the same shape `harness/replay.zig` uses for game input
/// (`Recording.replay` re-injects it against a fresh harness).
fn writeTape(gate: *Gate, tape: *const harness_mod.Recording) !usize {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    tape.writeJsonLines(&out.writer, "phase 7 gate") catch return error.WriteFailed;
    const path = try std.fs.path.join(allocator, &.{ gate.root, ".zigame", "gate7.inputs.jsonl" });
    defer allocator.free(path);
    try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = out.written() });
    return out.written().len;
}

fn requireRun(outcome: *const RunOutcome) !void {
    if (outcome.skipped) return error.SkipZigTest;
}

fn expectStep(which: Step) !void {
    const outcome = sharedRun();
    try requireRun(outcome);
    const slot = outcome.result(which);
    if (!slot.ran) {
        std.debug.print("gate7 step \"{s}\" never ran: an earlier step failed\n", .{@tagName(which)});
        return error.GateStepDidNotRun;
    }
    if (!slot.ok) {
        std.debug.print("gate7 step \"{s}\": {s}\n", .{ @tagName(which), slot.reason() });
        return error.GateStepFailed;
    }
}

// ─── The tests ──────────────────────────────────────────────────────────────

test "the Phase 7 gate: three crates, a 45° turn, six copies under Pile, a kept play edit, three undos and a redo" {
    const outcome = sharedRun();
    try requireRun(outcome);
    for (plan) |row| {
        const slot = outcome.result(row.which);
        if (!slot.ran) continue;
        std.debug.print("gate7   {s: <34} {s} {d: >6} ms {d: >5} frames {s}\n", .{
            @tagName(row.which),
            if (slot.ok) "ok  " else "FAIL",
            slot.nanoseconds / std.time.ns_per_ms,
            slot.frames,
            slot.reason(),
        });
    }
    if (outcome.failure) |err| return err;
    for (plan) |row| try expect(outcome.result(row.which).ok);
    std.debug.print("gate7: the whole scenario in {d} ms ({d} ms of it in {d} git reads of its own)\n", .{
        outcome.nanoseconds / std.time.ns_per_ms,
        outcome.git_nanoseconds / std.time.ns_per_ms,
        outcome.git_calls,
    });
    // The run is reproducible from a file: every injected event, at the frame
    // it arrived, in `.zigame/gate7.inputs.jsonl` of the project it drove.
    std.debug.print("gate7: {d} injected events recorded, {d} bytes of JSON Lines\n", .{
        outcome.tape_events,
        outcome.tape_bytes,
    });
    try expect(outcome.tape_events > 200);
    try expect(outcome.tape_bytes > 1000);
    try expectEqual(@as(usize, 0), outcome.tape_dropped);
    // Nothing was pushed into the log ring. (In a test build Zig's runner owns
    // `logFn`, so this only sees direct pushes — the strip check inside the run
    // is what covers the rest; see the file header.)
    try expectEqual(@as(usize, 0), log_buffer.errorCount());
}

test "gate 7 step 1: the drawer opens on I" {
    try expectStep(.open_the_drawer);
}

test "gate 7 step 2: the + palette adds a crate at the scene root" {
    try expectStep(.add_the_first_crate);
}

test "gate 7 step 3: the gizmo raises the crate and End drops it onto the floor" {
    try expectStep(.raise_and_drop_the_first_crate);
}

test "gate 7 step 4: a second crate, placed" {
    try expectStep(.add_and_place_the_second_crate);
}

test "gate 7 step 5: a third crate, placed" {
    try expectStep(.add_and_place_the_third_crate);
}

test "gate 7 step 6: Ctrl-snapped rotation lands on exactly 45 degrees" {
    try expectStep(.rotate_45_with_snapping);
}

test "gate 7 step 7: Ctrl+D five times leaves six intact crates" {
    try expectStep(.duplicate_five_times);
}

test "gate 7 step 8: an Empty at the scene root" {
    try expectStep(.add_an_empty);
}

test "gate 7 step 9: F2 renames it to Pile" {
    try expectStep(.rename_it_pile_with_f2);
}

test "gate 7 step 10: the filter plus a Shift-click selects six rows" {
    try expectStep(.filter_and_shift_click_six);
}

test "gate 7 step 11: a row drag parents the six under Pile, world transforms kept" {
    try expectStep(.drag_a_row_onto_pile);
}

test "gate 7 step 12: Pile moves as one" {
    try expectStep(.move_pile_as_one);
}

test "gate 7 step 13: the ball's bounce is tuned while playing" {
    try expectStep(.tune_the_bounce_while_playing);
}

test "gate 7 step 14: Stop offers the change and Keep commits it as the person's edit" {
    try expectStep(.keep_the_play_change);
}

test "gate 7 step 15: three Ctrl+Z, three reverts" {
    try expectStep(.undo_three_times);
}

test "gate 7 step 16: Ctrl+Y reapplies" {
    try expectStep(.redo_once);
}

test "gate 7 step 17: Ctrl+S saves the real path" {
    try expectStep(.save_with_ctrl_s);
}

test "gate 7 step 18: the agent's turn context carries the three edits, newest first" {
    try expectStep(.the_agent_context);
}

test "the gate is deterministic: three runs in one process write the same scene and the same captions" {
    if (!hasGit()) return error.SkipZigTest;
    // Two more runs of a scenario that is already failing say nothing
    // and cost minutes; the failure is reported by the tests above.
    const first_run = sharedRun();
    try requireRun(first_run);
    if (first_run.failure != null) return error.SkipZigTest;
    const first = shared_evidence orelse return error.NothingKept;
    var harness = try harness_mod.openShared(allocator, window_width, window_height);
    defer harness.deinit();

    var total = first_run.nanoseconds;
    for (1..3) |run| {
        var outcome: RunOutcome = .{};
        var evidence = try performRun(&harness, &outcome, null);
        defer evidence.deinit();
        total += outcome.nanoseconds;
        if (!std.mem.eql(u8, first.scene, evidence.scene)) {
            std.debug.print("run {d} wrote a different scene\n", .{run});
            return error.SceneNotDeterministic;
        }
        if (first.captions.len != evidence.captions.len) {
            std.debug.print("run {d} made {d} commits, run 0 made {d}\n", .{ run, evidence.captions.len, first.captions.len });
            return error.HistoryNotDeterministic;
        }
        for (first.captions, evidence.captions, 0..) |was, now, index| {
            if (std.mem.eql(u8, was, now)) continue;
            std.debug.print("run {d} commit {d}: \"{s}\" vs \"{s}\"\n", .{ run, index, now, was });
            return error.HistoryNotDeterministic;
        }
    }
    std.debug.print("gate7: three runs in {d} ms\n", .{total / std.time.ns_per_ms});
}
