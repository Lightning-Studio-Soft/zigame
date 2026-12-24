//! **Blender beside the frame, and beside itself** (`blender_background.zig`;
//! docs/ASSETS.md → "Side by side"). With the fake Blender
//! (`gate23/fixture.zig`) HELD: it works until the test lets it go, so "the
//! frame kept running" and "all at once" are counted, never timed. One test
//! alone reads a clock: eight jobs of a second each.
//!
//! - The agent's `blender_run`, from another thread through the mailbox as
//!   the MCP listener calls it: the editor's frames keep running while
//!   Blender works (the fake is let go only after ten of them), and the
//!   answer is the one the call makes in line. `blender_render` and
//!   `blender_export` the same.
//! - Eight calls that do not wait are answered with every Blender held, and all
//!   eight work at once; two on one `.blend` run in order.
//! - A call that reads the file one of them writes waits for that one alone.
//! - What they came to: the `.glb` in place and in the session, exported once;
//!   a line for the agent's next answer; the whole of it in `blender_status`.
//! - Stop ends the agent's and leaves the person's; closing ends them all, a
//!   Blender that would never end too.
//! - With no host stepping the jobs (a command, a test), a call runs in line.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const fixture = @import("gate23/fixture.zig");
const project_mod = @import("../project/project.zig");
const blender_background = @import("blender_background.zig");
const Patience = @import("../harness/patience.zig").Patience;
const Transform = @import("../math/transform.zig").Transform;

const Session = ops_mod.Session;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A project, the fake Blender's folder and the per-user folders, all in a
/// fresh temporary folder; the session finds the fake on its PATH.
pub const Machine = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    project: []u8,
    bin: []u8,
    home: []u8,
    session: *Session,

    pub fn init(name: []const u8) !Machine {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(root);
        const project = try std.fs.path.join(allocator, &.{ root, name });
        errdefer allocator.free(project);
        const bin = try std.fs.path.join(allocator, &.{ root, "bin" });
        errdefer allocator.free(bin);
        const home = try std.fs.path.join(allocator, &.{ root, "home" });
        errdefer allocator.free(home);
        try Dir.cwd().createDirPath(io, home);
        var made = try project_mod.Project.createWithOptions(allocator, project, "empty", name, .{ .git = false });
        made.deinit();
        const fake = try fixture.writeFakeBlender(allocator, bin, .{});
        allocator.free(fake);
        // Before the session opens: its watcher would export a .blend written
        // after, on a frame, while a test holds the fake.
        const blend = try std.fs.path.join(allocator, &.{ project, "art", "hero.blend" });
        defer allocator.free(blend);
        try Dir.cwd().createDirPath(io, std.fs.path.dirname(blend).?);
        try Dir.cwd().writeFile(io, .{ .sub_path = blend, .data = "BLENDER-v502 (a stand-in)" });
        const session = try Session.open(allocator, io, project);
        errdefer session.deinit();
        try session.loadDefaultScene();
        session.blender_host = .{
            .env = .{ .path = bin, .home = home, .app_data = home, .local_app_data = home, .xdg_config_home = home, .xdg_data_home = home, .tools_dir = home },
            .synchronous_exports = true,
        };
        return .{ .tmp = tmp, .root = root, .project = project, .bin = bin, .home = home, .session = session };
    }

    /// Lets a held Blender go first, so a test that failed while it held one
    /// leaves nothing running.
    pub fn deinit(self: *Machine) void {
        fixture.release(allocator, self.bin) catch {};
        self.session.deinit();
        allocator.free(self.home);
        allocator.free(self.bin);
        allocator.free(self.project);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// Wait, with no deadline, until no job folder is left: a Blender let go
    /// by a closing session has finished, on its own thread.
    pub fn waitForJobFolders(self: *Machine) void {
        const jobs = std.fs.path.join(allocator, &.{ self.project, ".zigame", "blender", "jobs" }) catch return;
        defer allocator.free(jobs);
        var patience: Patience = .start(io, "the let-go Blender to finish");
        while (true) {
            _ = patience.due();
            var dir = Dir.cwd().openDir(io, jobs, .{ .iterate = true }) catch return;
            defer dir.close(io);
            var it = dir.iterate();
            if ((it.next(io) catch null) == null) return;
            std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
        }
    }
};

/// **The agent**, on a thread of its own: one Blender call through the
/// mailbox, as the MCP listener makes it.
pub const Agent = struct {
    ops: api.Ops,
    call: Call,
    run: api.Error!api.BlenderRunResult = error.NotSupported,
    render: api.Error!api.BlenderRenderResult = error.NotSupported,
    exported: api.Error!api.BlenderExportResult = error.NotSupported,
    finished: std.atomic.Value(bool) = .init(false),

    spawned: api.Error!api.Entity = error.NotSupported,
    placed: api.Error!api.Placed = error.NotSupported,
    status: api.Error!api.BlenderStatus = error.NotSupported,

    pub const Call = union(enum) {
        run: api.BlenderRunRequest,
        render: api.BlenderRenderRequest,
        export_gltf: api.BlenderExportRequest,
        spawn: api.SpawnRequest,
        place: api.PlaceRequest,
        status: api.BlenderStatusRequest,
    };

    fn main(self: *Agent) void {
        switch (self.call) {
            .run => |request| self.run = self.ops.blenderRun(allocator, request),
            .render => |request| self.render = self.ops.blenderRender(allocator, request),
            .export_gltf => |request| self.exported = self.ops.blenderExport(allocator, request),
            .spawn => |request| self.spawned = self.ops.spawn(request),
            .place => |request| self.placed = self.ops.place(allocator, request),
            .status => |request| self.status = self.ops.blenderStatusWith(allocator, request),
        }
        self.finished.store(true, .release);
    }
};

/// **The editor's frames** while the agent's call waits: pump the session, as
/// `ProjectRuntime.pump` does, which steps the jobs. The
/// held Blender is let go once a job has been seen running for
/// `release_after` frames. Answers how many frames ran while one did. No
/// deadline: the answer is the event.
fn framesUntilAnswered(machine: *Machine, agent: *Agent, release_after: u32) !u32 {
    var while_running: u32 = 0;
    var patience: Patience = .start(io, "the agent's Blender call to be answered");
    while (!agent.finished.load(.acquire)) {
        if (patience.due()) std.debug.print("  frames while a job ran: {d}\n", .{while_running});
        _ = machine.session.pump();
        if (machine.session.blender_jobs.list.items.len > 0) {
            while_running += 1;
            if (while_running == release_after) try fixture.release(allocator, machine.bin);
        }
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    return while_running;
}

pub fn startAgent(agent: *Agent) !std.Thread {
    return std.Thread.spawn(.{}, Agent.main, .{agent});
}

test "blender_jobs: the agent's blender_run waits for Blender while the editor's frames keep running, and answers what it answers in line" {
    var machine = try Machine.init("offframe");
    defer machine.deinit();
    const session = machine.session;
    const request: api.BlenderRunRequest = .{ .stage = "rock", .params_json = "{\"seed\": 41, \"name\": \"Made\"}", .file = "art/hero.blend", .background = true };

    // In line (the CLI's way), for the answer to compare with.
    var in_line = try session.ops().blenderRun(allocator, request);
    defer in_line.deinit();
    try expect(in_line.ok);

    // The editor's way: a host steps the jobs, Blender is held.
    session.blender_jobs.host_steps = true;
    try fixture.hold(allocator, machine.bin);
    var agent: Agent = .{ .ops = session.threadSafeOps(), .call = .{ .run = request } };
    const thread = try startAgent(&agent);
    const frames = framesUntilAnswered(&machine, &agent, 10) catch |err| {
        try fixture.release(allocator, machine.bin);
        thread.join();
        return err;
    };
    thread.join();
    var answered = try agent.run;
    defer answered.deinit();

    // Ten frames ran while Blender worked (it was let go only then).
    if (frames < 10) std.debug.print("frames while Blender ran: {d} (answer: ok={} {s} / {s})\n", .{ frames, answered.ok, answered.refused, answered.stderr });
    try expect(frames >= 10);
    try expectEqual(@as(usize, 0), session.blender_jobs.list.items.len);
    // The answer is the in-line one.
    try expect(answered.ok);
    try expectEqual(in_line.exit_code, answered.exit_code);
    try expectEqualStrings(in_line.result_json, answered.result_json);
    try expectEqualStrings(in_line.file, answered.file);
    try expectEqualStrings("rock", answered.stage);
    try expectEqual(api.BlenderMode.background, answered.mode);
}

test "blender_jobs: render and export too, each answering what it answers in line" {
    var machine = try Machine.init("offframe2");
    defer machine.deinit();
    const session = machine.session;
    const render_request: api.BlenderRenderRequest = .{ .file = "art/hero.blend", .views = &.{ "front", "three_quarter" } };
    const export_request: api.BlenderExportRequest = .{ .file = "art/hero.blend" };
    var rendered_in_line = try session.ops().blenderRender(allocator, render_request);
    defer rendered_in_line.deinit();
    try expect(rendered_in_line.ok);
    var exported_in_line = try session.ops().blenderExport(allocator, export_request);
    defer exported_in_line.deinit();
    try expect(exported_in_line.ok);

    session.blender_jobs.host_steps = true;
    {
        try fixture.hold(allocator, machine.bin);
        var agent: Agent = .{ .ops = session.threadSafeOps(), .call = .{ .render = render_request } };
        const thread = try startAgent(&agent);
        const frames = framesUntilAnswered(&machine, &agent, 3) catch |err| {
            try fixture.release(allocator, machine.bin);
            thread.join();
            return err;
        };
        thread.join();
        var rendered = try agent.render;
        defer rendered.deinit();
        try expect(frames >= 3);
        try expect(rendered.ok);
        try expectEqual(rendered_in_line.paths.len, rendered.paths.len);
        for (rendered_in_line.paths, rendered.paths) |want, got| try expectEqualStrings(want, got);
        try expectEqualStrings(rendered_in_line.out_dir, rendered.out_dir);
    }
    {
        try fixture.hold(allocator, machine.bin);
        var agent: Agent = .{ .ops = session.threadSafeOps(), .call = .{ .export_gltf = export_request } };
        const thread = try startAgent(&agent);
        const frames = framesUntilAnswered(&machine, &agent, 3) catch |err| {
            try fixture.release(allocator, machine.bin);
            thread.join();
            return err;
        };
        thread.join();
        var exported = try agent.exported;
        defer exported.deinit();
        try expect(frames >= 3);
        try expect(exported.ok);
        try expectEqualStrings(exported_in_line.asset_path, exported.asset_path);
        try expectEqual(exported_in_line.bytes, exported.bytes);
        try expectEqual(exported_in_line.primitives, exported.primitives);
    }
    // A refusal is answered at once, with no job: nothing under way.
    {
        var agent: Agent = .{ .ops = session.threadSafeOps(), .call = .{ .render = .{ .file = "art/hero.blend", .views = &.{"sideways"} } } };
        const thread = try startAgent(&agent);
        const frames = try framesUntilAnswered(&machine, &agent, 1);
        thread.join();
        var refused = try agent.render;
        defer refused.deinit();
        try expectEqual(@as(u32, 0), frames);
        try expect(!refused.ok);
        try expect(std.mem.indexOf(u8, refused.refused, "sideways") != null);
    }
}

// ─── side by side ────────────────────────────────────────────────────────

/// **An agent that calls one stage after another**, as a CLI does: each call is
/// made once the one before is answered.
pub const Caller = struct {
    ops: api.Ops,
    requests: []const api.BlenderRunRequest,
    answers: [8]api.Error!api.BlenderRunResult = @splat(error.NotSupported),
    finished: std.atomic.Value(bool) = .init(false),

    fn main(self: *Caller) void {
        for (self.requests, self.answers[0..self.requests.len]) |request, *slot| slot.* = self.ops.blenderRun(allocator, request);
        self.finished.store(true, .release);
    }

    /// Every call made and answered, the session's frames going on meanwhile.
    pub fn run(self: *Caller, session: *Session) !void {
        const thread = try std.Thread.spawn(.{}, main, .{self});
        defer thread.join();
        var patience: Patience = .start(io, "the calls to be answered");
        while (!self.finished.load(.acquire)) {
            _ = patience.due();
            _ = session.pump();
            std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
        }
    }

    pub fn deinit(self: *Caller) void {
        for (self.answers[0..self.requests.len]) |*slot| if (slot.*) |*answer| answer.deinit() else |_| {};
    }
};

/// The cap on the ground: how high it stands is in its model.
const cap_standing: api.PlaceRequest = .{ .entities_json = "[{\"name\": \"Cap\", \"position\": [1, 0, 2], \"standing\": true, \"components\": {\"MeshRenderer\": {\"mesh\": \"assets/models/cap.glb\"}}}]", .checkpoint = false };

const eight = [_][]const u8{ "rock", "pine", "bush", "lantern", "cap", "crystal", "oak", "island" };

/// Eight stages, each on a file of its own, that do not wait.
fn eightStages() [8]api.BlenderRunRequest {
    var requests: [8]api.BlenderRunRequest = undefined;
    inline for (eight, &requests) |name, *request| request.* = .{ .stage = "rock", .params_json = "{\"seed\": 1}", .file = "art/" ++ name ++ ".blend", .wait = false };
    return requests;
}

/// How many processes the fake was started as.
pub fn started(machine: *const Machine) !usize {
    const text = try fixture.blenderCalls(allocator, machine.bin);
    defer allocator.free(text);
    return std.mem.count(u8, text, "--kind");
}

/// The session's frames until the fake was started `count` times.
pub fn untilStarted(machine: *const Machine, count: usize) !void {
    var patience: Patience = .start(io, "the Blenders to start");
    while (try started(machine) < count) {
        _ = patience.due();
        _ = machine.session.pump();
        std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
    }
}

pub fn isFile(machine: *const Machine, relative: []const u8) bool {
    const path = std.fs.path.join(allocator, &.{ machine.project, relative }) catch return false;
    defer allocator.free(path);
    Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// A machine whose session steps its jobs and exports what is saved beside
/// the frame, `at_once` at a time.
pub fn openSideBySide(name: []const u8, at_once: u32) !Machine {
    const machine = try Machine.init(name);
    machine.session.blender_host.synchronous_exports = false;
    machine.session.blender_host.at_once = at_once;
    machine.session.blender_jobs.host_steps = true;
    return machine;
}

test "blender_jobs: eight stages called one after another are answered with every Blender held, and all eight work at once" {
    var machine = try openSideBySide("eight", 8);
    defer machine.deinit();
    const session = machine.session;
    try fixture.hold(allocator, machine.bin);
    const requests = eightStages();
    var caller: Caller = .{ .ops = session.threadSafeOps(), .requests = &requests };
    defer caller.deinit();
    try caller.run(session);
    inline for (eight, caller.answers) |name, slot| {
        const answer = try slot;
        try expect(answer.ok and answer.started);
        try expect(answer.job > 0);
        // Where its model will be, before it is there.
        try expectEqualStrings("assets/models/" ++ name ++ ".glb", answer.asset_path);
        try expect(!isFile(&machine, "assets/models/" ++ name ++ ".glb"));
    }
    try untilStarted(&machine, 8);
    try expectEqual(@as(usize, 8), session.blender_jobs.list.items.len);

    try fixture.release(allocator, machine.bin);
    session.blender_jobs.finishAll(session);
    inline for (eight) |name| try expect(isFile(&machine, "assets/models/" ++ name ++ ".glb"));
    // One Blender each: the model came with the stage.
    try expectEqual(@as(usize, 8), try started(&machine));
}

test "blender_jobs: eight jobs of a second each take under three seconds" {
    // On a machine that has other work the processes themselves start late:
    // there the jobs' own seconds, four times the clock's or more, say that
    // they ran side by side.
    for ([_][]const u8{ "clock1", "clock2", "clock3" }) |name| {
        var machine = try openSideBySide(name, 8);
        defer machine.deinit();
        const session = machine.session;
        try fixture.take(allocator, machine.bin, 1);
        const requests = eightStages();
        var caller: Caller = .{ .ops = session.threadSafeOps(), .requests = &requests };
        defer caller.deinit();
        const began = std.Io.Clock.awake.now(io);
        try caller.run(session);
        session.blender_jobs.finishAll(session);
        const clock: u64 = @intCast(began.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds());
        inline for (eight) |file| try expect(isFile(&machine, "assets/models/" ++ file ++ ".glb"));
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const jobs = try session.blender_jobs.describe(arena.allocator(), io, 0);
        try expectEqual(@as(usize, 8), jobs.len);
        var own: u64 = 0;
        for (jobs) |job| own += job.milliseconds;
        if (clock < 3000 or own >= 4 * clock) return;
        std.debug.print("eight jobs of one second took {d} ms, {d} ms of their own\n", .{ clock, own });
    }
    return error.NotSideBySide;
}

test "blender_jobs: two on one .blend run in the order they were asked for, and one that reads what another writes after it" {
    var machine = try openSideBySide("order", 8);
    defer machine.deinit();
    const session = machine.session;
    try fixture.hold(allocator, machine.bin);
    const requests = [_]api.BlenderRunRequest{
        .{ .stage = "rock", .params_json = "{\"seed\": 1}", .file = "art/cap.blend", .wait = false },
        .{ .stage = "rock", .params_json = "{\"seed\": 2}", .file = "art/cap.blend", .wait = false },
        .{ .script = "bpy.ops.import_scene.gltf(filepath=zigame.path('assets/models/cap.glb'))", .file = "art/tower.blend", .wait = false },
        .{ .stage = "rock", .params_json = "{\"seed\": 3}", .file = "art/rock.blend", .wait = false },
    };
    var caller: Caller = .{ .ops = session.threadSafeOps(), .requests = &requests };
    defer caller.deinit();
    try caller.run(session);
    // The first on cap.blend and the one on rock.blend; the two others wait.
    try untilStarted(&machine, 2);
    for (0..20) |_| _ = session.pump();
    try expectEqual(@as(usize, 2), try started(&machine));
    const jobs = session.blender_jobs.list.items;
    try expect(jobs[0].started != null and jobs[1].started == null and jobs[2].started == null and jobs[3].started != null);

    try fixture.release(allocator, machine.bin);
    session.blender_jobs.finishAll(session);
    // As they were asked for: seed 1's line, then seed 2's, then the tower's.
    const text = try fixture.blenderCalls(allocator, machine.bin);
    defer allocator.free(text);
    try expectEqual(@as(usize, 2), std.mem.count(u8, text, "cap.blend"));
    const last_cap = std.mem.lastIndexOf(u8, text, "cap.blend").?;
    try expect(std.mem.indexOf(u8, text, "tower.blend").? > last_cap);
    const reports = session.blender_jobs.reports.list.items;
    try expectEqual(@as(usize, 4), reports.len);
    var seeds: [2]usize = undefined;
    for (reports, 0..) |*report, index| {
        if (std.mem.indexOf(u8, report.job.result_json, "\"seed\": 1") != null) seeds[0] = index;
        if (std.mem.indexOf(u8, report.job.result_json, "\"seed\": 2") != null) seeds[1] = index;
    }
    try expect(seeds[0] < seeds[1]);
}

test "blender_jobs: a call waits for the job that writes the file it reads, and every other call goes on" {
    var machine = try openSideBySide("waits", 8);
    defer machine.deinit();
    const session = machine.session;
    try fixture.hold(allocator, machine.bin);
    const requests = [_]api.BlenderRunRequest{.{ .stage = "rock", .params_json = "{}", .file = "art/cap.blend", .wait = false }};
    var caller: Caller = .{ .ops = session.threadSafeOps(), .requests = &requests };
    defer caller.deinit();
    try caller.run(session);

    var waits: Agent = .{ .ops = session.threadSafeOps(), .call = .{ .place = cap_standing } };
    const waiting = try startAgent(&waits);
    var joined = false;
    defer if (!joined) {
        fixture.release(allocator, machine.bin) catch {};
        session.mailbox.close();
        waiting.join();
    };
    var patience: Patience = .start(io, "the place to be held");
    while (session.blender_jobs.held.items.len == 0 and !waits.finished.load(.acquire)) {
        _ = patience.due();
        _ = session.pump();
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    try expect(!waits.finished.load(.acquire));
    // Another model's entity, one that only wears this model, and how Blender
    // is doing: answered meanwhile.
    for ([_]Agent.Call{ .{ .spawn = .{ .name = "Box", .components_json = "{\"MeshRenderer\":{\"mesh\":\"cube\"}}" } }, .{ .spawn = .{ .name = "Hat", .components_json = "{\"MeshRenderer\":{\"mesh\":\"assets/models/cap.glb\"}}" } }, .{ .status = .{} } }) |call| {
        var goes: Agent = .{ .ops = session.threadSafeOps(), .call = call };
        const thread = try startAgent(&goes);
        while (!goes.finished.load(.acquire)) {
            _ = session.pump();
            std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
        }
        thread.join();
        if (call == .spawn) _ = try goes.spawned else {
            var status = try goes.status;
            defer status.deinit();
            try expectEqual(@as(usize, 1), status.jobs.len);
            try expectEqual(api.BlenderJobState.working, status.jobs[0].state);
            try expectEqualStrings("assets/models/cap.glb", status.jobs[0].asset_path);
        }
    }
    try expect(!waits.finished.load(.acquire));
    try expect(!isFile(&machine, "assets/models/cap.glb"));

    try fixture.release(allocator, machine.bin);
    patience = .start(io, "the place to be answered");
    while (!waits.finished.load(.acquire)) {
        _ = patience.due();
        _ = session.pump();
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    waiting.join();
    joined = true;
    const placed = try waits.placed;
    defer placed.deinit();
    try expectEqualStrings("", placed.refused);
    // As high as the model says: it was read once it was there.
    const cap = session.world.getComponent(placed.roots[0], Transform).?;
    try expect(cap.position[1] > 0.1);
    try expect(isFile(&machine, "assets/models/cap.glb"));
}

/// The levels of the cap, on the ground: how high they stand is in the file `lods` writes.
const levels_standing: api.PlaceRequest = .{ .entities_json = "[{\"name\": \"Far\", \"position\": [1, 0, 2], \"standing\": true, \"components\": {\"MeshRenderer\": {\"mesh\": \"assets/models/cap_lods.glb\"}}}]", .checkpoint = false };

/// The file Blender would have written, by the test: the fake makes a `.blend`'s own model alone.
fn writeModel(machine: *const Machine, relative: []const u8) !void {
    const from = try std.fs.path.join(allocator, &.{ machine.bin, fixture.glb_file });
    defer allocator.free(from);
    const bytes = try Dir.cwd().readFileAlloc(io, from, allocator, .limited(1 << 20));
    defer allocator.free(bytes);
    const to = try std.fs.path.join(allocator, &.{ machine.project, relative });
    defer allocator.free(to);
    try Dir.cwd().createDirPath(io, std.fs.path.dirname(to).?);
    try Dir.cwd().writeFile(io, .{ .sub_path = to, .data = bytes });
}

test "blender_jobs: a call on the levels `lods` writes waits for them, and its line names them" {
    var machine = try openSideBySide("levels", 8);
    defer machine.deinit();
    const session = machine.session;
    try fixture.answerWith(allocator, machine.bin, "{\"to\": \"assets/models/cap_lods.glb\", \"apply\": {}}");
    try fixture.hold(allocator, machine.bin);
    const requests = [_]api.BlenderRunRequest{.{ .stage = "lods", .params_json = "{}", .file = "art/cap.blend", .wait = false }};
    var caller: Caller = .{ .ops = session.threadSafeOps(), .requests = &requests };
    defer caller.deinit();
    try caller.run(session);
    try expectEqualStrings("assets/models/cap_lods.glb", (try caller.answers[0]).to);

    var waits: Agent = .{ .ops = session.threadSafeOps(), .call = .{ .place = levels_standing } };
    const waiting = try startAgent(&waits);
    var patience: Patience = .start(io, "the place to be held");
    while (session.blender_jobs.held.items.len == 0 and !waits.finished.load(.acquire)) {
        _ = patience.due();
        _ = session.pump();
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    const held = !waits.finished.load(.acquire);
    try writeModel(&machine, "assets/models/cap_lods.glb");
    try fixture.release(allocator, machine.bin);
    patience = .start(io, "the place to be answered");
    while (!waits.finished.load(.acquire)) {
        _ = patience.due();
        _ = session.pump();
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    waiting.join();
    const placed = try waits.placed;
    defer placed.deinit();
    try expect(held);
    try expectEqualStrings("", placed.refused);
    // As high as the levels say.
    try expect(session.world.getComponent(placed.roots[0], Transform).?.position[1] > 0.1);

    session.blender_jobs.finishAll(session);
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const note = (try session.blender_jobs.news.take(arena_state.allocator())).?;
    try expect(std.mem.startsWith(u8, note, "[blender] Job 1, lods, is done ("));
    try expect(std.mem.endsWith(u8, note, "): assets/models/cap_lods.glb. Its answer: blender_status {\"job\": 1}."));
}

test "blender_jobs: two stages that write one model run in the order they were asked for" {
    var machine = try openSideBySide("one_model", 8);
    defer machine.deinit();
    const session = machine.session;
    try fixture.hold(allocator, machine.bin);
    const requests = [_]api.BlenderRunRequest{
        .{ .stage = "lods", .params_json = "{\"to\": \"assets/models/levels.glb\"}", .file = "art/near.blend", .wait = false },
        .{ .stage = "lods", .params_json = "{\"to\": \"assets\\\\models\\\\levels.glb\"}", .file = "art/far.blend", .wait = false },
        .{ .stage = "lods", .params_json = "{}", .file = "art/other.blend", .wait = false },
    };
    var caller: Caller = .{ .ops = session.threadSafeOps(), .requests = &requests };
    defer caller.deinit();
    try caller.run(session);
    try untilStarted(&machine, 2);
    for (0..20) |_| _ = session.pump();
    const jobs = session.blender_jobs.list.items;
    try expect(jobs[0].started != null and jobs[1].started == null and jobs[2].started != null);
    try expectEqualStrings("assets/models/levels.glb", jobs[1].to);
    try fixture.release(allocator, machine.bin);
    session.blender_jobs.finishAll(session);
    try expectEqual(@as(usize, 3), try started(&machine));
}

test "blender_jobs: a stage's model is made and brought in once, told on the next answer and whole in blender_status" {
    var machine = try openSideBySide("told", 8);
    defer machine.deinit();
    const session = machine.session;
    try fixture.saveAs(allocator, machine.bin, "BLENDER-v502 (what the stage saved)");
    const requests = [_]api.BlenderRunRequest{.{ .stage = "rock", .params_json = "{\"seed\": 7}", .file = "art/hero.blend", .wait = false }};
    var caller: Caller = .{ .ops = session.threadSafeOps(), .requests = &requests };
    defer caller.deinit();
    try caller.run(session);
    session.blender_jobs.finishAll(session);
    try expect(isFile(&machine, "assets/models/hero.glb"));

    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const note = (try session.blender_jobs.news.take(arena_state.allocator())).?;
    try expect(std.mem.startsWith(u8, note, "[blender] Job 1, rock, is done ("));
    try expect(std.mem.indexOf(u8, note, "assets/models/hero.glb") != null);
    try expect(try session.blender_jobs.news.take(arena_state.allocator()) == null);
    var status = try session.ops().blenderStatus(allocator);
    defer status.deinit();
    try expectEqual(@as(usize, 1), status.jobs.len);
    try expectEqual(api.BlenderJobState.done, status.jobs[0].state);
    try expectEqualStrings("{\"seed\": 7}", std.mem.trim(u8, status.jobs[0].result_json, " \r\n"));

    // The watcher has nothing left to say about the two files, so nothing is
    // exported or loaded a second time.
    const watcher = session.watcher.?;
    const until = watcher.scanCount() + 4;
    while (watcher.scanCount() < until) {
        _ = session.pump();
        std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
    }
    _ = session.pump();
    session.blender_jobs.finishAll(session);
    try expectEqual(@as(usize, 1), try started(&machine));
}

test "blender_jobs: a job that fails is told with Blender's own words, and the next one runs" {
    var machine = try openSideBySide("fails", 8);
    defer machine.deinit();
    const session = machine.session;
    try fixture.makeFail(allocator, machine.bin);
    const requests = [_]api.BlenderRunRequest{.{ .stage = "rock", .params_json = "{}", .file = "art/hero.blend", .wait = false }};
    var caller: Caller = .{ .ops = session.threadSafeOps(), .requests = &requests };
    defer caller.deinit();
    try caller.run(session);
    session.blender_jobs.finishAll(session);
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const note = (try session.blender_jobs.news.take(arena_state.allocator())).?;
    try expect(std.mem.indexOf(u8, note, "rock on art/hero.blend, FAILED") != null);
    try expect(std.mem.indexOf(u8, note, "fake blender failed: the file named fail is beside it") != null);
    try expect(!isFile(&machine, "assets/models/hero.glb"));
}

test "blender_jobs: a Blender that was killed, or whose time was up, is said to be that, and its last line is never the reason" {
    var machine = try openSideBySide("ended", 8);
    defer machine.deinit();
    const session = machine.session;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sound = "[ALSOFT] (EE) Failed to connect PipeWire event context (errno: 112)\n";

    if (builtin.os.tag != .windows) {
        try fixture.killWith(allocator, machine.bin, sound);
        const killed = try toldOfRock(&machine, arena);
        try expect(std.mem.indexOf(u8, killed, "Blender was killed before it was done") != null);
        try expect(std.mem.indexOf(u8, killed, "ALSOFT") == null);
    }
    // Nobody says why it left: how it left, and its last line as that.
    try fixture.clearFail(allocator, machine.bin);
    try fixture.makeFailCode(allocator, machine.bin, 5, sound);
    const left = try toldOfRock(&machine, arena);
    try expect(std.mem.indexOf(u8, left, "Blender ended with exit 5. The last line it printed: [ALSOFT]") != null);
    try fixture.clearFail(allocator, machine.bin);

    // Never let go, so only its limit ends it: every call says so.
    try fixture.hold(allocator, machine.bin);
    session.blender_host.budget_ms = 200;
    const late = try toldOfRock(&machine, arena);
    const words = "Blender was still at work after 0.2 seconds";
    try expect(std.mem.indexOf(u8, late, words) != null);
    const ops = session.ops();
    var rendered = try ops.blenderRender(allocator, .{ .file = "art/hero.blend", .views = &.{"front"} });
    defer rendered.deinit();
    try expect(std.mem.indexOf(u8, rendered.refused, words) != null);
    var exported = try ops.blenderExport(allocator, .{ .file = "art/hero.blend" });
    defer exported.deinit();
    try expect(std.mem.indexOf(u8, exported.refused, words) != null);
    var checked = try ops.artCheck(allocator, .mesh, .{ .file = "art/hero.blend" });
    defer checked.deinit();
    try expect(std.mem.indexOf(u8, checked.refused, words) != null);
}

/// What the agent is told of a rock it did not wait for.
fn toldOfRock(machine: *const Machine, arena: std.mem.Allocator) ![]const u8 {
    const requests = [_]api.BlenderRunRequest{.{ .stage = "rock", .params_json = "{}", .file = "art/hero.blend", .wait = false }};
    var caller: Caller = .{ .ops = machine.session.threadSafeOps(), .requests = &requests };
    defer caller.deinit();
    try caller.run(machine.session);
    machine.session.blender_jobs.finishAll(machine.session);
    const note = (try machine.session.blender_jobs.news.take(arena)).?;
    try expect(std.mem.indexOf(u8, note, "rock on art/hero.blend, FAILED") != null);
    return note;
}

// ─── the end of them ─────────────────────────────────────────────────────

test "blender_jobs: stopping ends the agent's jobs and its waiting calls, and leaves the person's export" {
    var machine = try openSideBySide("stopped", 2);
    defer machine.deinit();
    const session = machine.session;
    try fixture.hold(allocator, machine.bin);
    // The person's save, then two of the agent's: one works, one waits its turn.
    session.blender_jobs.artChanged(session, "art/hero.blend");
    const requests = [_]api.BlenderRunRequest{
        .{ .stage = "rock", .params_json = "{}", .file = "art/cap.blend", .wait = false },
        .{ .stage = "rock", .params_json = "{}", .file = "art/rock.blend", .wait = false },
    };
    var caller: Caller = .{ .ops = session.threadSafeOps(), .requests = &requests };
    defer caller.deinit();
    try caller.run(session);
    // A call that waits for its answer, and one held for the cap's file.
    var waits: Agent = .{ .ops = session.threadSafeOps(), .call = .{ .run = .{ .stage = "rock", .params_json = "{}", .file = "art/pine.blend" } } };
    var held: Agent = .{ .ops = session.threadSafeOps(), .call = .{ .place = cap_standing } };
    const first = try startAgent(&waits);
    const second = try startAgent(&held);
    var patience: Patience = .start(io, "both calls to wait");
    while (session.blender_jobs.held.items.len == 0 or session.blender_jobs.agentCount() < 3) {
        _ = patience.due();
        _ = session.pump();
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    try untilStarted(&machine, 2);

    try expectEqual(@as(usize, 3), session.blender_jobs.stop(session));
    first.join();
    second.join();
    try std.testing.expectError(error.NotSupported, waits.run);
    try std.testing.expectError(error.NotSupported, held.placed);
    try expectEqual(@as(usize, 0), session.blender_jobs.agentCount());
    // The held Blender of the cap's is gone without being let go; the export stays.
    patience = .start(io, "the stopped Blender to end");
    while (session.blender_jobs.list.items.len > 1) {
        _ = patience.due();
        session.blender_jobs.step(session);
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    try expectEqual(blender_background.From.watcher, session.blender_jobs.list.items[0].from);
    try fixture.release(allocator, machine.bin);
    session.blender_jobs.finishAll(session);
    try expect(isFile(&machine, "assets/models/hero.glb"));
    try expect(!isFile(&machine, "assets/models/cap.glb"));
    try expectEqual(@as(usize, 2), try started(&machine));
}

test "blender_jobs: closing while Blender works fails the waiting call at once and ends Blender" {
    var machine = try Machine.init("closing");
    defer machine.deinit();
    const session = machine.session;
    session.blender_jobs.host_steps = true;
    try fixture.hold(allocator, machine.bin);
    var agent: Agent = .{ .ops = session.threadSafeOps(), .call = .{ .run = .{ .script = "zigame.result(1)", .file = "art/hero.blend", .background = true } } };
    const thread = try startAgent(&agent);
    // Frames until the job is under way.
    var patience: Patience = .start(io, "the Blender job to start");
    while (try started(&machine) == 0) {
        _ = patience.due();
        _ = session.pump();
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    // The host closes (the editor's window shut): the call fails as a
    // queued one does, with Blender still held.
    session.mailbox.close();
    thread.join();
    try std.testing.expectError(error.NotSupported, agent.run);
    try expectEqual(@as(usize, 0), session.blender_jobs.list.items.len);
    // Nobody lets Blender go: it is ended, and its job folder is gone.
    machine.waitForJobFolders();
}

test "blender_jobs: with no host stepping the jobs, the call runs in line, start to end" {
    var machine = try Machine.init("inline");
    defer machine.deinit();
    const session = machine.session;
    // `wait` false too: nobody would step it.
    var agent: Agent = .{ .ops = session.threadSafeOps(), .call = .{ .run = .{ .script = "zigame.result(zigame.params)", .params_json = "{\"a\": 1}", .file = "art/hero.blend", .background = true, .wait = false } } };
    const thread = try startAgent(&agent);
    var patience: Patience = .start(io, "the call to be answered in line");
    while (!agent.finished.load(.acquire)) {
        _ = patience.due();
        // The mailbox alone, as a host that never steps the jobs.
        _ = session.mailbox.pump();
        try expectEqual(@as(usize, 0), session.blender_jobs.list.items.len);
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    thread.join();
    try expect(!session.blender_jobs.background());
    var answered = try agent.run;
    defer answered.deinit();
    try expect(answered.ok and !answered.started);
    try expectEqualStrings("{\"a\": 1}", std.mem.trim(u8, answered.result_json, " \r\n"));
}

/// How many of the session's jobs have their Blender.
fn atWork(session: *const Session) usize {
    var count: usize = 0;
    for (session.blender_jobs.list.items) |job| count += @intFromBool(job.started != null);
    return count;
}

/// Frames of `sessions` for longer than it takes a waiting job to look for room again.
fn framesPastALook(sessions: []const *Session) void {
    for (0..300) |_| {
        for (sessions) |session| _ = session.pump();
        std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
    }
}

fn untilAtWork(session: *Session, count: usize) void {
    var patience: Patience = .start(io, "the waiting Blenders to start");
    while (atWork(session) < count) {
        _ = patience.due();
        _ = session.pump();
        std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
    }
}

test "blender_jobs: one Blender alone works while memory is short, however many threads there are, and the others once it is free" {
    var machine = try openSideBySide("short", 8);
    defer machine.deinit();
    const session = machine.session;
    session.blender_host.at_once = null;
    session.blender_host.machine = .{ .threads = 64, .free_bytes = 2 << 30 };
    try fixture.hold(allocator, machine.bin);
    const requests = eightStages();
    var caller: Caller = .{ .ops = session.threadSafeOps(), .requests = &requests };
    defer caller.deinit();
    try caller.run(session);
    framesPastALook(&.{session});
    try expectEqual(@as(usize, 1), atWork(session));

    session.blender_host.machine.?.free_bytes = 64 << 30;
    untilAtWork(session, 8);
    try fixture.release(allocator, machine.bin);
    session.blender_jobs.finishAll(session);
}

test "blender_jobs: eight at once is for every zigame of one person's together, and those of one that is gone are free again" {
    var two = try openSideBySide("two", 8);
    defer two.deinit();
    var one = try openSideBySide("one", 8);
    var open = true;
    defer if (open) one.deinit();
    // The same per-user folder, as the editor and a lane's worker have.
    one.session.blender_host.env.?.tools_dir = two.home;
    const requests = eightStages();
    var callers: [2]Caller = undefined;
    for ([_]*Machine{ &one, &two }, &callers) |machine, *caller| {
        machine.session.blender_host.at_once = null;
        machine.session.blender_host.machine = .{ .threads = 64, .free_bytes = 64 << 30 };
        try fixture.hold(allocator, machine.bin);
        caller.* = .{ .ops = machine.session.threadSafeOps(), .requests = &requests };
        try caller.run(machine.session);
    }
    defer for (&callers) |*caller| caller.deinit();
    framesPastALook(&.{ one.session, two.session });
    try expectEqual(@as(usize, 8), atWork(one.session));
    try expectEqual(@as(usize, 0), atWork(two.session));

    one.deinit();
    open = false;
    untilAtWork(two.session, 8);
    try fixture.release(allocator, two.bin);
    two.session.blender_jobs.finishAll(two.session);
}

test "blender_jobs: how many at once: the machine's threads and its free memory decide, eight at most" {
    const gigabyte: u64 = 1 << 30;
    try expectEqual(@as(u32, 1), blender_background.atOnce(1));
    try expectEqual(@as(u32, 1), blender_background.atOnce(2));
    try expectEqual(@as(u32, 3), blender_background.atOnce(4));
    try expectEqual(@as(u32, 8), blender_background.atOnce(64));
    // Three gigabytes free: one more fits, not while another still grows.
    try expect(blender_background.fits(3 * gigabyte, 0));
    try expect(!blender_background.fits(3 * gigabyte, 1));
    try expect(!blender_background.fits(2 * gigabyte, 0));
    try expect(blender_background.fits(10 * gigabyte, 7));
}
