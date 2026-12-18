//! **Blender off the frame** (`blender_background.zig`; docs/ASSETS.md →
//! "How a job runs"). With the fake Blender (`gate23/fixture.zig`) HELD:
//! it works until the test lets it go, so "the frame kept running" is
//! counted in frames, never in seconds.
//!
//! - The agent's `blender_run`, from another thread through the mailbox as
//!   the MCP listener calls it: the editor's frames keep running while
//!   Blender works (the fake is let go only after ten of them), and the
//!   answer is the one the call makes in line.
//! - `blender_render` and `blender_export` the same.
//! - Closing while Blender works fails the waiting call at once, as a queued
//!   one is failed, and does not wait for Blender.
//! - With no host stepping the jobs (the CLI, `zigame mcp`), a call runs in
//!   line as before.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const fixture = @import("gate23/fixture.zig");
const project_mod = @import("../project/project.zig");
const blender_background = @import("blender_background.zig");
const Patience = @import("../harness/patience.zig").Patience;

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
    fn waitForJobFolders(self: *Machine) void {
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

    pub const Call = union(enum) {
        run: api.BlenderRunRequest,
        render: api.BlenderRenderRequest,
        export_gltf: api.BlenderExportRequest,
    };

    fn main(self: *Agent) void {
        switch (self.call) {
            .run => |request| self.run = self.ops.blenderRun(allocator, request),
            .render => |request| self.render = self.ops.blenderRender(allocator, request),
            .export_gltf => |request| self.exported = self.ops.blenderExport(allocator, request),
        }
        self.finished.store(true, .release);
    }
};

/// **The editor's frames** while the agent's call waits: pump the mailbox
/// and step the jobs, as `ProjectRuntime.pump` and the chat pane do. The
/// held Blender is let go once a job has been seen running for
/// `release_after` frames. Answers how many frames ran while one did. No
/// deadline: the answer is the event.
fn framesUntilAnswered(machine: *Machine, agent: *Agent, release_after: u32) !u32 {
    var while_running: u32 = 0;
    var patience: Patience = .start(io, "the agent's Blender call to be answered");
    while (!agent.finished.load(.acquire)) {
        if (patience.due()) std.debug.print("  frames while a job ran: {d}\n", .{while_running});
        _ = machine.session.pump();
        machine.session.blender_jobs.step(machine.session);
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

test "blender_jobs: closing while Blender works fails the waiting call at once and leaves Blender to finish" {
    var machine = try Machine.init("closing");
    defer machine.deinit();
    const session = machine.session;
    session.blender_jobs.host_steps = true;
    try fixture.hold(allocator, machine.bin);
    var agent: Agent = .{ .ops = session.threadSafeOps(), .call = .{ .run = .{ .script = "zigame.result(1)", .file = "art/hero.blend", .background = true } } };
    const thread = try startAgent(&agent);
    // Frames until the job is under way.
    var patience: Patience = .start(io, "the Blender job to start");
    while (session.blender_jobs.list.items.len == 0) {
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
    // Blender finishes on its own.
    try fixture.release(allocator, machine.bin);
    machine.waitForJobFolders();
}

test "blender_jobs: with no host stepping the jobs, the call runs in line as before" {
    var machine = try Machine.init("inline");
    defer machine.deinit();
    const session = machine.session;
    try expect(!session.blender_jobs.background());
    var agent: Agent = .{ .ops = session.threadSafeOps(), .call = .{ .run = .{ .script = "zigame.result(zigame.params)", .params_json = "{\"a\": 1}", .file = "art/hero.blend", .background = true } } };
    const thread = try startAgent(&agent);
    const frames = try framesUntilAnswered(&machine, &agent, 1);
    thread.join();
    var answered = try agent.run;
    defer answered.deinit();
    try expectEqual(@as(u32, 0), frames);
    try expect(answered.ok);
    _ = blender_background.Kind.run;
}
