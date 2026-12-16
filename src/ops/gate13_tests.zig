//! **The Phase 13 gate, as a test.** (docs/TESTING.md)
//!
//! The gate reads: *a reported bug ("the enemy sometimes falls through the
//! floor") is reproduced from a replay recorded with the overlay button, the
//! collider debug draw shows why, the agent fixes it from the failing-test
//! card, and the Phase 8 play test that guards it runs on both CI runners.*
//!
//! **The bug is real and deterministic.** A person duplicated the platformer's
//! `Platform 1` (a 3 m slab whose `Collider` is sized for exactly that),
//! dragged it east of the ground and scaled it three times along X with the
//! gizmo to make a walkway. `Collider.scaled` is off by default — on purpose,
//! so a visual tweak never silently changes physics (docs/PHYSICS.md) — so
//! the collider still covers only the middle 3 m of the 9 m that are drawn. A
//! guard stands on that middle third. It only moves while it chases the player,
//! so it only falls when the player walks up to it: "sometimes", from where the
//! person sits, and on the same frame every time from where a replay sits. The
//! five files it is built from live in `src/ops/gate13/`, and the CI job builds
//! the very same project from them through the CLI (`gate13/project.sh`).
//!
//! **What "the replay no longer diverging" can honestly mean.** A recording's
//! digest rows describe the world it was recorded in — every component field,
//! the walkway's `Collider.size` included — so once the fix changes that field
//! the OLD recording must diverge, at its first checkpoint, and says
//! `project_changed`. Step 8 asserts exactly that, and that the same input
//! recorded on the fixed game replays with no divergence, three times. The
//! reproduction itself (step 3) is the recording replaying with NO divergence
//! while the bug is there: equal digests at a checkpoint after the fall mean
//! the replay's world is the live one, enemy under the floor and all.
//!
//! Every step answers from the artefacts: the scene file on disk and in git,
//! the `.replay` file, `run_tests`' cases, `get_entity`, `eval`, `check`.
//!
//! **Written first (2026-09-24),** while the debug-draw, perf-overlay and
//! time-control streams build their parts in parallel: step 5 — the collider
//! debug draw — `SkipZigTest`s BY NAME after a comment that says exactly what
//! it will assert. The first run did not compile — `no field or member function
//! named 'eval' in 'ops.api.Ops'`: the agent's watch on the falling guard (step
//! 3b) is the console's ops door, which did not exist yet. Once it did, step 1
//! failed on its own first draft (it asserted the guard's x at the END of the
//! chase, after it had kept walking west in the air) and step 6 on the agent's
//! reading of `get_entity`, which is pretty-printed: both now read what they
//! claim to (the x on the frame it fell; the parsed JSON). Step 5 was filled
//! once debug draw landed (2026-09-25): it measures the collider layer's
//! vertices from above here, and its pixels in the editor half.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const blocking_io = @import("../util/blocking_io.zig");
const harness = @import("../harness/harness.zig");
const manifest_mod = @import("../project/manifest.zig");
const debug_draw = @import("../debug_draw/debug_draw.zig");
const overlay_batch = @import("../gpu/overlay_batch.zig");
const math = @import("../math/vec.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = api.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The game's own files, shared byte for byte with the editor half and the CI
/// job.
const fixture = @import("gate13/fixture.zig");

/// The walkway's surface: level with the ground's.
const floor_top: f32 = 0.0;
/// Where the guard stands: the walkway's centre.
const guard_x: f32 = 19.5;
/// Frames the player runs east for — two seconds, stopping at the ground's
/// edge, near enough for the guard to notice and never onto the walkway.
const run_frames: u32 = 120;
/// Frames watched after the player stops.
const watch_frames: u32 = 150;
/// Where the recording lands (the overlay button names its own by timestamp).
const replay_path = "replays/enemy-falls.replay";
/// …and the one made on the fixed game.
const fixed_replay_path = "replays/enemy-stays.replay";
/// How far a debug-draw vertex may sit from the edge it outlines: a stroke is
/// a hairline in a screenshot, so this is float noise, not a stroke width.
const outline_tolerance: f32 = 0.05;

/// Straight down -Y over the walkway from y = 50, orthographic, 1280 x 720:
/// a vertex's x and z are the world's.
fn topView() debug_draw.View {
    const view = math.lookToRh(math.vec3(19.5, 50, 2), math.vec3(0, -1, 0), math.vec3(0, 0, -1));
    const proj = math.orthographicOffCenterRh(-16 * 1280.0 / 720.0, 16 * 1280.0 / 720.0, 16, -16, 0.1, 200);
    return debug_draw.View.init(view, proj, 1280, 720);
}

fn hasGit() bool {
    const result = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

/// A throwaway, git-backed **platformer** with the walkway and its guard,
/// built the way the person built it: two spawns and a script, saved, one
/// `edit:` checkpoint. The bug is in that commit.
const Gate = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Gate {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "platformer", "Gate13", .{ .git = true });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        var gate: Gate = .{ .tmp = tmp, .root = root, .session = session };
        try gate.buildLevel();
        return gate;
    }

    fn deinit(self: *Gate) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ops(self: *Gate) api.Ops {
        return self.session.ops();
    }

    fn buildLevel(self: *Gate) !void {
        try self.session.project.writeFile("scripts/enemy.lua", fixture.enemy_script);
        _ = try self.ops().spawn(.{ .name = "Walkway", .components_json = fixture.walkway_json });
        _ = try self.ops().spawn(.{ .name = "Enemy", .components_json = fixture.enemy_json });
        try self.checkpoint("Added Walkway and Enemy", .direct_edit);
    }

    fn find(self: *Gate, name: []const u8) !Entity {
        return self.session.findEntityByName(name) orelse {
            std.debug.print("no entity called \"{s}\"\n", .{name});
            return error.NoSuchEntity;
        };
    }

    fn position(self: *Gate, name: []const u8) ![3]f32 {
        const entity = try self.find(name);
        const transform = self.session.world.getComponent(entity, components.Transform) orelse return error.NoTransform;
        return .{ transform.position[0], transform.position[1], transform.position[2] };
    }

    /// A fresh Play, exactly as Record starts one: Stop (which zeroes the
    /// frame counter and the harness), then Play.
    fn freshPlay(self: *Gate) !void {
        try self.ops().setPlayState(.stopped);
        try self.ops().setPlayState(.playing);
    }

    /// Where and when the guard went below the walkway's top.
    const Fall = struct { frame: u64, x: f32 };

    /// The player runs east for `run_frames`, then the gate watches the guard
    /// for `watch_frames` more. Answers the first frame the guard was below the
    /// walkway's top and where it was (null when it never was), counted from
    /// the fresh Play.
    fn chaseFall(self: *Gate) !?Fall {
        try self.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
        var fell: ?Fall = null;
        for (0..run_frames + watch_frames) |index| {
            if (index == run_frames) {
                try self.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .release });
            }
            try self.ops().step(1);
            const at = try self.position("Enemy");
            if (fell == null and at[1] < floor_top) fell = .{ .frame = self.session.frame, .x = at[0] };
        }
        return fell;
    }

    /// `chaseFall`'s frame alone.
    fn chase(self: *Gate) !?u64 {
        const fell = try self.chaseFall() orelse return null;
        return fell.frame;
    }

    fn checkpoint(self: *Gate, summary: []const u8, kind: api.CheckpointKind) !void {
        const result = try self.ops().checkpoint(allocator, .{ .summary = summary, .kind = kind });
        defer Session.freeCheckpointResult(allocator, result);
        if (result.files_changed == 0) {
            std.debug.print("checkpoint \"{s}\" committed nothing\n", .{summary});
            return error.NothingCommitted;
        }
    }

    fn git(self: *Gate, args: []const []const u8) ![]u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.appendSlice(allocator, &.{ "git", "--git-dir=.git", "--work-tree=." });
        try argv.appendSlice(allocator, args);
        const result = try std.process.run(allocator, std.testing.io, .{ .argv = argv.items, .cwd = .{ .path = self.root } });
        defer allocator.free(result.stderr);
        errdefer allocator.free(result.stdout);
        if (!result.term.success()) {
            std.debug.print("git {s} failed: {s}\n", .{ args[0], result.stderr });
            return error.GitFailed;
        }
        return result.stdout;
    }

    fn expectHead(self: *Gate, subject: []const u8) !void {
        const raw = try self.git(&.{ "log", "-1", "--format=%s" });
        defer allocator.free(raw);
        try expectEqualStrings(subject, std.mem.trim(u8, raw, " \r\n"));
    }

    /// The walkway's `Collider.size` as the COMMITTED scene file says it.
    fn committedColliderSize(self: *Gate) ![3]f64 {
        const bytes = try self.git(&.{ "show", "HEAD:scenes/main.json" });
        defer allocator.free(bytes);
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const root = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), bytes, .{});
        for (root.object.get("entities").?.array.items) |entry| {
            const name = entry.object.get("name") orelse continue;
            if (name != .string or !std.mem.eql(u8, name.string, "Walkway")) continue;
            const size = entry.object.get("components").?.object.get("Collider").?.object.get("size").?.array.items;
            return .{ try number(size[0]), try number(size[1]), try number(size[2]) };
        }
        return error.NoWalkwayInTheFile;
    }

    /// **Record, the overlay button's way** (`editor/recorder.zig`): a fresh
    /// Play, the recorder seam set on the session so every injection is a row at
    /// its own frame, a digest checkpoint every `digest_interval` frames, and
    /// the file written under `replays/`. The chase is the input. Answers the
    /// frame the guard fell on, as the live run saw it.
    fn record(self: *Gate, path: []const u8) !?u64 {
        try self.freshPlay();
        const scene = self.session.scene_path orelse self.session.project.defaultScenePath();
        var recording = try harness.Replay.init(allocator, .{
            .project = self.session.project.manifest().name,
            .project_hash = harness.replay.hashProject(self.session.io, self.session.project.root, scene),
            .scene = scene,
            .seed = self.session.seed,
            .step = Session.fixed_dt,
            .engine = manifest_mod.engine_version,
            .viewport = .{ self.session.ui_width, self.session.ui_height },
        });
        defer recording.deinit();
        self.session.setRecorder(&recording);
        defer self.session.setRecorder(null);

        try self.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .hold });
        var fell: ?u64 = null;
        for (0..run_frames + watch_frames) |index| {
            if (index == run_frames) {
                try self.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .release });
            }
            const frame = self.session.frame;
            if (frame > 0 and frame % digest_interval == 0) try recording.addDigest(frame, self.session.stateDigest());
            try self.ops().step(1);
            if (fell == null and (try self.position("Enemy"))[1] < floor_top) fell = self.session.frame;
        }
        // The closing checkpoint, while the world is still the played one.
        try recording.addDigest(self.session.frame, self.session.stateDigest());
        const text = try recording.toOwnedText(allocator);
        defer allocator.free(text);
        try self.session.project.writeFile(path, text);
        return fell;
    }

    fn replay(self: *Gate, path: []const u8) !api.ReplayResult {
        return self.ops().replay(allocator, .{ .path = path });
    }

    /// `tests/enemy.lua` through `run_tests`, filtered to its file.
    fn runGuard(self: *Gate) !api.TestRunResult {
        return self.ops().runTests(allocator, .{ .filter = "enemy" });
    }

    /// The agent's fix, through the doors it has: read the walkway, write the
    /// one field that is wrong, and end the turn with a checkpoint.
    fn applyFix(self: *Gate) !void {
        const walkway = try self.find("Walkway");
        const detail = try self.ops().getEntity(allocator, walkway);
        defer Session.freeEntityDetail(allocator, detail);
        // What the agent reads: a 9 m walkway (`scale` 9) whose box is 3 m
        // (`size` 1.5 is a HALF-extent) and not scaled.
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const read = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), detail.components_json, .{});
        const collider = read.object.get("Collider").?.object;
        const scale = read.object.get("Transform").?.object.get("scale").?.array.items;
        try expectEqual(false, collider.get("scaled").?.bool);
        try expectEqual(@as(f64, 1.5), try number(collider.get("size").?.array.items[0]));
        try expectEqual(@as(f64, 9), try number(scale[0]));
        try self.ops().setComponent(.{ .entity = walkway, .component = "Collider", .fields_json = fixture.fix_json });
        try self.checkpoint("Size the walkway's collider to the walkway", .agent_turn);
    }

    /// **What the collider debug draw outlines over the walkway**: the world x
    /// span of every stroke vertex inside the walkway's footprint (x 15..24,
    /// z 0.5..3.5), built from the session's own layers exactly as the
    /// preview builds them, seen from straight above. Null when nothing is
    /// drawn there. The ground's corners sit at z -19 and 11, outside the
    /// footprint; the guard's capsule is inside the middle third.
    fn walkwayOutline(self: *Gate) !?[2]f32 {
        var batch = debug_draw.Batch.init(allocator);
        defer batch.deinit();
        var builder = debug_draw.Builder.init(allocator);
        defer builder.deinit();
        _ = try builder.build(&batch, .{
            .world = &self.session.world,
            .physics = self.session.physics,
            .toggles = self.session.debug_draw,
            .view = topView(),
        });
        var span: ?[2]f32 = null;
        for ([_][]const overlay_batch.Vertex{ batch.lines.items, batch.triangles.items }) |list| {
            for (list) |vertex| {
                const x = vertex.position[0];
                const z = vertex.position[2];
                if (x < 15 - outline_tolerance or x > 24 + outline_tolerance) continue;
                if (z < 0.5 - outline_tolerance or z > 3.5 + outline_tolerance) continue;
                span = if (span) |seen| .{ @min(seen[0], x), @max(seen[1], x) } else .{ x, x };
            }
        }
        return span;
    }
};

const digest_interval: u64 = 60;

fn number(value: std.json.Value) !f64 {
    return switch (value) {
        .integer => |whole| @floatFromInt(whole),
        .float => |real| real,
        else => error.NotANumber,
    };
}

/// The case of `result` named `name`.
fn caseNamed(result: api.TestRunResult, name: []const u8) !api.TestCaseResult {
    for (result.cases) |case| {
        if (std.mem.eql(u8, case.name, name)) return case;
    }
    std.debug.print("no play test called \"{s}\"\n", .{name});
    return error.NoSuchCase;
}

const guard_case = "the enemy stays on the floor while it chases the player";
const far_case = "the enemy stays where it is while the player is far away";

// ─── Step 1: the reported bug ──────────────────────────────────────────────

test "gate 13 step 1: the enemy falls through the walkway when the player walks up to it, and only then" {
    if (!hasGit()) return error.SkipZigTest;
    var gate = try Gate.init();
    defer gate.deinit();

    // The player stays far away: the guard never moves, never falls.
    try gate.freshPlay();
    try gate.ops().injectInput(.{ .kind = .action, .name = "right", .phase = .press, .frames = 30 });
    try gate.ops().step(watch_frames);
    const idle = try gate.position("Enemy");
    try expect(@abs(idle[0] - guard_x) < 0.05);
    try expect(idle[1] > floor_top + 0.4);

    // The player runs up to it: it walks off the collider and through the
    // floor that is drawn under it.
    try gate.freshPlay();
    const fell = try gate.chaseFall() orelse {
        std.debug.print("the guard never fell: {any}\n", .{try gate.position("Enemy")});
        return error.BugNotReproduced;
    };
    // Walking WEST, off the collider's west edge (x = 18), above the drawn
    // walkway (x 15 … 24) — that is what makes it a fall through the floor
    // rather than off the end of it.
    if (!(fell.x < 18.0 and fell.x > 15.0)) {
        std.debug.print("the guard fell at x = {d}, not over the drawn walkway\n", .{fell.x});
        return error.FellElsewhere;
    }
    try expect((try gate.position("Enemy"))[1] < floor_top - 0.5);
    try expect(fell.frame > run_frames / 2);
}

// ─── Step 2: recorded with the overlay button ─────────────────────────────

test "gate 13 step 2: the session is recorded to replays/ with the input and a digest every second" {
    if (!hasGit()) return error.SkipZigTest;
    var gate = try Gate.init();
    defer gate.deinit();
    const fell = try gate.record(replay_path) orelse return error.BugNotReproduced;
    try expect(fell > 0);

    // The file, as the agent and `zigame replay ls` read it.
    const listed = try gate.ops().listReplays(allocator);
    defer Session.freeReplaySummaries(allocator, listed);
    var found = false;
    for (listed) |row| {
        if (!std.mem.eql(u8, row.name, "enemy-falls")) continue;
        found = true;
        try expectEqualStrings("", row.reason);
        try expectEqualStrings("scenes/main.json", row.scene);
        try expect(row.frames >= run_frames + watch_frames);
    }
    try expect(found);

    // The rows: the hold, the release on its frame, and the checkpoints.
    const text = try gate.session.project.readFile(allocator, replay_path, harness.replay.max_bytes);
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "{\"frame\":0,\"kind\":\"action\",\"name\":\"right\",\"phase\":\"hold\"") != null);
    try expect(std.mem.indexOf(u8, text, "\"name\":\"right\",\"phase\":\"release\"") != null);
    try expect(std.mem.count(u8, text, "\"digest\"") >= (run_frames + watch_frames) / digest_interval);
}

// ─── Step 3: reproduced from the replay ───────────────────────────────────

test "gate 13 step 3: the replay reproduces the fall in a second session, three times, and leaves the live world alone" {
    if (!hasGit()) return error.SkipZigTest;
    var gate = try Gate.init();
    defer gate.deinit();
    const fell = try gate.record(replay_path) orelse return error.BugNotReproduced;
    // The recording's last checkpoint comes after the fall, so a replay that
    // matches it is a replay whose guard fell.
    try expect(gate.session.frame > fell);

    const live_digest = gate.session.stateDigest();
    const live_frame = gate.session.frame;
    var final: u64 = 0;
    for (0..3) |run| {
        const result = try gate.replay(replay_path);
        defer Session.freeReplayResult(allocator, result);
        if (!result.reproduced()) {
            std.debug.print("run {d}: diverged at frame {d}\n", .{ run, result.diverged_frame.? });
            return error.NotReproduced;
        }
        try expect(!result.project_changed);
        try expect(result.frames >= live_frame);
        if (run == 0) final = result.final_digest else try expectEqual(final, result.final_digest);
    }
    // …and it cost the person nothing: the live world is exactly as it was.
    try expectEqual(live_digest, gate.session.stateDigest());
    try expectEqual(live_frame, gate.session.frame);
}

test "gate 13 step 3b: the agent watches the guard fall with eval, the console's read-only door" {
    if (!hasGit()) return error.SkipZigTest;
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.freshPlay();

    // The watch expression the console and the agent share: an entity by
    // name, a component, a field.
    const standing = try gate.ops().eval(allocator, .{ .source = "Enemy.Transform.position.y" });
    defer Session.freeEvalResult(allocator, standing);
    try expectEqualStrings("", standing.err);
    try expect(try std.fmt.parseFloat(f32, standing.value) > floor_top + 0.4);

    _ = try gate.chase() orelse return error.BugNotReproduced;
    const fallen = try gate.ops().eval(allocator, .{ .source = "Enemy.Transform.position.y" });
    defer Session.freeEvalResult(allocator, fallen);
    try expectEqualStrings("", fallen.err);
    try expect(try std.fmt.parseFloat(f32, fallen.value) < floor_top - 0.5);

    // Read-only: the agent's door cannot move the guard back up, and says so.
    const before = gate.session.stateDigest();
    const refused = try gate.ops().eval(allocator, .{ .source = "Enemy.Transform = { position = { y = 1 } }" });
    defer Session.freeEvalResult(allocator, refused);
    try expect(refused.err.len > 0);
    try expect(!refused.changed);
    try expectEqual(before, gate.session.stateDigest());
}

// ─── Step 4: the play test that guards it ─────────────────────────────────

test "gate 13 step 4: the Phase 8 play test fails on the bug with the frame, the height and the Enemy in its event tail" {
    if (!hasGit()) return error.SkipZigTest;
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.session.project.writeFile("tests/enemy.lua", fixture.enemy_test);

    const result = try gate.runGuard();
    defer Session.freeTestRunResult(allocator, result);
    try expectEqual(@as(u32, 1), result.failed);
    try expectEqual(@as(u32, 1), result.passed);
    const failing = try caseNamed(result, guard_case);
    try expectEqual(api.TestOutcome.failed, failing.outcome);
    // What the failing-test card shows and what its Fix it sends: the
    // assertion in the test's own words, the frame, the file, and the tail
    // naming the guard (so "Select Enemy" has something to select).
    try expect(std.mem.indexOf(u8, failing.message, "the enemy fell through the floor") != null);
    try expect(failing.frame > run_frames);
    try expect(std.mem.endsWith(u8, failing.file, "enemy.lua"));
    try expect(std.mem.indexOf(u8, failing.events_json, "\"Enemy\"") != null);
    // The control half of the file passes: the test can tell the two apart.
    try expectEqual(api.TestOutcome.passed, (try caseNamed(result, far_case)).outcome);
}

// ─── Step 5: the collider debug draw shows why (the debug-draw stream) ────

test "gate 13 step 5: the collider debug draw shows the walkway's collider covering only its middle third" {
    // DEBUG DRAW, the core half: the lines the preview and the
    // screenshot draw, measured as vertices from straight above (x and z are
    // exact in an orthographic top view). That those lines reach the picture
    // is the editor half's (`src/editor/gate13_tests.zig` step 5, pixels).
    if (!hasGit()) return error.SkipZigTest;
    var gate = try Gate.init();
    defer gate.deinit();

    // Nothing is drawn until the person (or the agent) asks for it.
    try expect(!(try gate.ops().getDebugDraw()).any());
    try expectEqual(@as(?[2]f32, null), try gate.walkwayOutline());

    // 1. The colliders layer through the ops door: the walkway's collider is
    //    outlined over its middle third, world x 18..21 …
    const on = try gate.ops().setDebugDraw(.{ .show = .{ .colliders = true } });
    try expect(on.colliders);
    const broken = try gate.walkwayOutline() orelse return error.NoOutline;
    try std.testing.expectApproxEqAbs(@as(f32, 18), broken[0], outline_tolerance);
    try std.testing.expectApproxEqAbs(@as(f32, 21), broken[1], outline_tolerance);
    // 2. … and nothing over its outer thirds (x 15..18 and 21..24): the gap
    //    the guard walks off.
    try expect(broken[0] > 18 - outline_tolerance and broken[1] < 21 + outline_tolerance);

    // 3. After step 6's fix the outline spans the whole walkway.
    try gate.applyFix();
    const fixed = try gate.walkwayOutline() orelse return error.NoOutline;
    try std.testing.expectApproxEqAbs(@as(f32, 15), fixed[0], outline_tolerance);
    try std.testing.expectApproxEqAbs(@as(f32, 24), fixed[1], outline_tolerance);
    // Debug draw is the view's, not the game's: the fix's commit is the only
    // change, and turning the layer off leaves nothing drawn.
    _ = try gate.ops().setDebugDraw(.{ .hide = .{ .colliders = true } });
    try expectEqual(@as(?[2]f32, null), try gate.walkwayOutline());
}

// ─── Step 6: the agent fixes it from the failing-test card ────────────────

test "gate 13 step 6: the fix is one Collider field through set_component, committed as the agent's turn" {
    if (!hasGit()) return error.SkipZigTest;
    var gate = try Gate.init();
    defer gate.deinit();
    const broken = try gate.committedColliderSize();
    try expectEqual(@as(f64, 1.5), broken[0]);

    try gate.applyFix();
    try gate.expectHead("agent: Size the walkway's collider to the walkway");
    const fixed = try gate.committedColliderSize();
    try expectEqual(@as(f64, 4.5), fixed[0]);
    try expectEqual(@as(f64, 0.5), fixed[1]);
    try expectEqual(@as(f64, 1.5), fixed[2]);
    // Nothing else was needed: the working tree is clean after the turn.
    const status = try gate.git(&.{ "status", "--porcelain" });
    defer allocator.free(status);
    try expectEqualStrings("", std.mem.trim(u8, status, " \r\n"));
}

// ─── Step 7: the guard goes green ─────────────────────────────────────────

test "gate 13 step 7: after the fix the guard passes, so do the template's own play tests, and check is clean" {
    if (!hasGit()) return error.SkipZigTest;
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.session.project.writeFile("tests/enemy.lua", fixture.enemy_test);
    try gate.applyFix();

    const guard = try gate.runGuard();
    defer Session.freeTestRunResult(allocator, guard);
    try expectEqual(@as(u32, 0), guard.failed);
    try expectEqual(@as(u32, 2), guard.passed);

    const everything = try gate.ops().runTests(allocator, .{});
    defer Session.freeTestRunResult(allocator, everything);
    for (everything.cases) |case| {
        if (case.outcome == .failed) std.debug.print("FAIL {s} ({s}): {s}\n", .{ case.name, case.file, case.message });
    }
    try expectEqual(@as(u32, 0), everything.failed);
    try expect(everything.passed >= 8);

    // The live world agrees: the guard walks over to the player on the floor.
    try gate.freshPlay();
    try expectEqual(@as(?u64, null), try gate.chase());
    const arrived = try gate.position("Enemy");
    try expect(arrived[0] < 17.5);
    try expect(@abs(arrived[1] - 0.5) < 0.1);

    try gate.ops().setPlayState(.stopped);
    const result = try gate.ops().check(allocator);
    defer Session.freeCheckResult(allocator, result);
    for (result.diagnostics) |diagnostic| {
        if (diagnostic.severity == .err) std.debug.print("check: {s}: {s}\n", .{ diagnostic.path orelse "-", diagnostic.message });
    }
    try expect(result.ok);
}

// ─── Step 8: the replays, before and after ────────────────────────────────

test "gate 13 step 8: the old recording diverges and says the project changed; the fixed game's own recording reproduces" {
    if (!hasGit()) return error.SkipZigTest;
    var gate = try Gate.init();
    defer gate.deinit();
    _ = try gate.record(replay_path) orelse return error.BugNotReproduced;
    try gate.ops().setPlayState(.stopped);
    try gate.applyFix();

    // Its checkpoints describe the broken world — the walkway's collider size
    // is one of the fields every digest covers — so it must diverge, and it
    // does so at its FIRST checkpoint, saying why it may.
    {
        const result = try gate.replay(replay_path);
        defer Session.freeReplayResult(allocator, result);
        try expect(!result.reproduced());
        try expectEqual(@as(?u64, digest_interval), result.diverged_frame);
        try expect(result.project_changed);
    }

    // The same input on the fixed game: nothing falls, and the recording
    // reproduces three times over.
    try expectEqual(@as(?u64, null), try gate.record(fixed_replay_path));
    var final: u64 = 0;
    for (0..3) |run| {
        const result = try gate.replay(fixed_replay_path);
        defer Session.freeReplayResult(allocator, result);
        try expect(result.reproduced());
        try expect(!result.project_changed);
        if (run == 0) final = result.final_digest else try expectEqual(final, result.final_digest);
    }
}

// ─── Step 9: the guard runs on both CI runners ────────────────────────────

test "gate 13 step 9: the CI job builds this very game from the same five files and applies the same fix" {
    // `.github/workflows/ci.yml` → "Phase 13 gate", on ubuntu-latest and
    // windows-latest, runs `src/ops/gate13/project.sh`: once as reported (the
    // guard must FAIL, naming the fall) and once with `--fixed` (every play
    // test must pass). The script and this file take their game from the same
    // embedded files; this step pins that they are the same files.
    const script = fixture.ci_script;
    for ([_][]const u8{ "enemy.lua", "enemy_test.lua", "walkway.json", "enemy.json", "fix.json" }) |name| {
        if (std.mem.indexOf(u8, script, name) == null) {
            std.debug.print("gate13/project.sh does not use {s}\n", .{name});
            return error.CiBuildsAnotherGame;
        }
    }
    try expect(std.mem.indexOf(u8, script, "--template platformer") != null);
    try expect(std.mem.indexOf(u8, script, "spawn Walkway") != null);
    try expect(std.mem.indexOf(u8, script, "spawn Enemy") != null);
    try expect(std.mem.indexOf(u8, script, "Collider") != null);
    // The fix is a partial update of the one field the bug is in.
    try expectEqualStrings("{ \"size\": [4.5, 0.5, 1.5] }", std.mem.trim(u8, fixture.fix_json, " \r\n"));
    try expect(std.mem.indexOf(u8, fixture.walkway_json, "\"scaled\": false") != null);
}

// ─── Step 10: the mutation checks ─────────────────────────────────────────

test "gate 13 step 10: take the fix back and the guard goes red again; turn scaled on instead and it is green" {
    if (!hasGit()) return error.SkipZigTest;
    var gate = try Gate.init();
    defer gate.deinit();
    try gate.session.project.writeFile("tests/enemy.lua", fixture.enemy_test);
    try gate.applyFix();
    const walkway = try gate.find("Walkway");

    // The collider back at the platform's size: red, with the same words.
    try gate.ops().setComponent(.{ .entity = walkway, .component = "Collider", .fields_json = "{\"size\":[1.5,0.5,1.5]}" });
    try gate.ops().saveScene("scenes/main.json");
    {
        const result = try gate.runGuard();
        defer Session.freeTestRunResult(allocator, result);
        try expectEqual(@as(u32, 1), result.failed);
        try expect(std.mem.indexOf(u8, (try caseNamed(result, guard_case)).message, "fell through the floor") != null);
    }

    // The other honest fix — follow the scale, from a unit box — is green too,
    // so the guard is about the floor and not about one number.
    try gate.ops().setComponent(.{ .entity = walkway, .component = "Collider", .fields_json = "{\"size\":[0.5,0.5,0.5],\"scaled\":true}" });
    try gate.ops().saveScene("scenes/main.json");
    {
        const result = try gate.runGuard();
        defer Session.freeTestRunResult(allocator, result);
        try expectEqual(@as(u32, 0), result.failed);
    }
}

// ─── Step 11: three runs agree ────────────────────────────────────────────

test "gate 13 step 11: three runs of the whole story agree on the fall frame, the failure and the final digest" {
    if (!hasGit()) return error.SkipZigTest;
    var first: ?struct { fell: u64, frame: u64, digest: u64 } = null;
    for (0..3) |run| {
        var gate = try Gate.init();
        defer gate.deinit();
        try gate.session.project.writeFile("tests/enemy.lua", fixture.enemy_test);
        try gate.freshPlay();
        const fell = try gate.chase() orelse return error.BugNotReproduced;
        try gate.ops().setPlayState(.stopped);
        const failing = try gate.runGuard();
        defer Session.freeTestRunResult(allocator, failing);
        const frame = (try caseNamed(failing, guard_case)).frame;
        try gate.applyFix();
        try gate.freshPlay();
        _ = try gate.chase();
        const digest = gate.session.stateDigest();
        if (first) |seen| {
            if (seen.fell != fell or seen.frame != frame or seen.digest != digest) {
                std.debug.print("run {d}: fell {d}/{d}, frame {d}/{d}, digest {x}/{x}\n", .{ run, fell, seen.fell, frame, seen.frame, digest, seen.digest });
                return error.NotDeterministic;
            }
        } else first = .{ .fell = fell, .frame = frame, .digest = digest };
    }
}
