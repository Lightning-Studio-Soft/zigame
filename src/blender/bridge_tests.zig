//! Running a job (`bridge.zig`): the job folder and argv the engine writes,
//! the headless run against the fake Blender, the session file, and the
//! socket client against a stand-in add-on on loopback (a thread in this
//! test, never a real Blender).
const std = @import("std");
const builtin = @import("builtin");
const bridge = @import("bridge.zig");
const scripts = @import("scripts.zig");
const fixture = @import("../ops/gate23/fixture.zig");
const api = @import("../ops/api.zig");
const child_run = @import("../util/child_run.zig");
const stand_in_testing = @import("../util/stand_in_testing.zig");

const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const is_windows = builtin.os.tag == .windows;

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("expected \"{s}\" in: {s}\n", .{ needle, haystack });
    return error.TestExpectedContains;
}

const Sandbox = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    bin: []u8,

    fn init() !Sandbox {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(root);
        const bin = try std.fs.path.join(allocator, &.{ root, "bin" });
        return .{ .tmp = tmp, .root = root, .bin = bin };
    }

    fn deinit(self: *Sandbox) void {
        allocator.free(self.bin);
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

test "writeJob lays the job folder down with the runner, the library, the script, the params and every stage; the argv names the file, autoexec off and the arguments" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const blend = try std.fs.path.join(arena, &.{ sandbox.root, "art", "hero.blend" });
    const job: bridge.Job = .{
        .kind = "run",
        .script = "zigame.result(1)",
        .params_json = "{\"a\": 1}",
        .file = blend,
        .file_exists = true,
        .save = true,
        .out = "",
        .project_root = sandbox.root,
    };
    const job_dir = try bridge.writeJob(arena, io, job);
    try expect(std.mem.startsWith(u8, job_dir, sandbox.root));
    try expect(std.mem.indexOf(u8, job_dir, "jobs") != null);
    for ([_][]const u8{ "bootstrap.py", "lib.py", "script.py", "params.json", "pipeline/base_mesh.py", "pipeline/character.py" }) |name| {
        const path = try std.fs.path.join(arena, &.{ job_dir, name });
        Dir.cwd().access(io, path, .{}) catch {
            std.debug.print("{s} missing from the job folder\n", .{name});
            return error.JobFileMissing;
        };
    }
    const script = try Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ job_dir, "script.py" }), arena, .limited(1 << 16));
    try expectEqualStrings("zigame.result(1)", script);

    const argv = try bridge.backgroundArgv(arena, "C:/blender/blender.exe", job, job_dir, .{});
    const joined = try std.mem.join(arena, " ", argv);
    try expectContains(joined, "C:/blender/blender.exe --background ");
    try expectContains(joined, blend);
    try expectContains(joined, "--disable-autoexec --python-exit-code 2 --python ");
    try expectContains(joined, "bootstrap.py -- --job ");
    try expectContains(joined, "--kind run --out  --file ");
    try expectContains(joined, "--save 1 --project ");
    try expect(std.mem.indexOf(u8, joined, "--factory-startup") == null);
    try expect(std.mem.indexOf(u8, joined, "--views") == null);

    // A file that is not there yet: the factory scene, and the file is not opened.
    var fresh = job;
    fresh.file_exists = false;
    fresh.views = "front,side";
    const fresh_argv = try std.mem.join(arena, " ", try bridge.backgroundArgv(arena, "blender", fresh, job_dir, .{}));
    try expectContains(fresh_argv, "--background --factory-startup --disable-autoexec");
    try expectContains(fresh_argv, "--views front,side");

    // With a folder for its compiled scripts, Blender's Python is told to read
    // its environment; without one it never does.
    try expect(std.mem.indexOf(u8, fresh_argv, "--python-use-system-env") == null);
    const cached_argv = try std.mem.join(arena, " ", try bridge.backgroundArgv(arena, "blender", fresh, job_dir, .{ .python_cache = "/cache" }));
    try expectContains(cached_argv, "--background --python-use-system-env --factory-startup --disable-autoexec");
    // Only a job that wants the model too carries its order.
    try expect(if (Dir.cwd().access(io, try std.fs.path.join(arena, &.{ job_dir, "twin.json" }), .{})) |_| false else |_| true);
    bridge.removeJob(io, job_dir);
    try expect(if (Dir.cwd().access(io, job_dir, .{})) |_| false else |_| true);
}

test "runBackground against the fake Blender: the result between the markers, the exit code and stderr of a failure" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const fake = try fixture.writeFakeBlender(allocator, sandbox.bin, .{});
    defer allocator.free(fake);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const job: bridge.Job = .{
        .kind = "run",
        .script = "zigame.result(zigame.params)",
        .params_json = "{\"height\": 1.8}",
        .file = null,
        .project_root = sandbox.root,
    };
    const job_dir = try bridge.writeJob(arena, io, job);
    const outcome = try bridge.runBackground(arena, io, fake, job, job_dir, .{});
    try expect(outcome.ok());
    try expectEqual(@as(i32, 0), outcome.exit_code);
    try expectEqual(api.BlenderMode.background, outcome.mode);
    try expectContains(outcome.result_json.?, "1.8");

    try fixture.makeFail(allocator, sandbox.bin);
    const failed = try bridge.runBackground(arena, io, fake, job, job_dir, .{});
    try expect(!failed.ok());
    try expectEqual(@as(i32, 1), failed.exit_code);
    try expectContains(failed.stderr, "fake blender failed");
    try expect(failed.result_json == null);
}

test "a Blender that did not come to an end of its own says so: killed, its time up, too much printed; an exit code is an end of its own" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const fake = try fixture.writeFakeBlender(allocator, sandbox.bin, .{});
    defer allocator.free(fake);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var job: bridge.Job = .{ .kind = "run", .script = "zigame.result(1)", .project_root = sandbox.root };
    const job_dir = try bridge.writeJob(arena, io, job);
    // Printed at every start on a machine without sound: no reason for anything.
    const sound = "[ALSOFT] (EE) Failed to connect PipeWire event context (errno: 112)\n";

    if (builtin.os.tag != .windows) {
        try fixture.killWith(allocator, sandbox.bin, sound);
        const killed = try bridge.runBackground(arena, io, fake, job, job_dir, .{});
        try fixture.clearFail(allocator, sandbox.bin);
        try expect(!killed.ok());
        try expectEqual(@as(i32, -1), killed.exit_code);
        try expectContains(killed.ended, "Blender was killed before it was done");
        try expectContains(killed.stderr, "ALSOFT");
        // Started by a shell script, whose exit code is all that tells of it.
        try fixture.makeFailCode(allocator, sandbox.bin, 128 + 9, sound);
        const wrapped = try bridge.runBackground(arena, io, fake, job, job_dir, .{});
        try expectEqualStrings(killed.ended, wrapped.ended);
    }
    try fixture.makeFailCode(allocator, sandbox.bin, 5, sound);
    const left = try bridge.runBackground(arena, io, fake, job, job_dir, .{});
    try expectEqual(@as(i32, 5), left.exit_code);
    try expectEqualStrings("", left.ended);

    const much = try arena.alloc(u8, bridge.max_output_bytes + 4096);
    @memset(much, 'x');
    try fixture.makeFailWith(allocator, sandbox.bin, much);
    const loud = try bridge.runBackground(arena, io, fake, job, job_dir, .{});
    try expectContains(loud.ended, "printed more than 4 MB");
    try fixture.clearFail(allocator, sandbox.bin);

    // Never let go: only its limit ends it.
    try fixture.hold(allocator, sandbox.bin);
    defer fixture.release(allocator, sandbox.bin) catch {};
    job.budget_ms = 200;
    const late = try bridge.runBackground(arena, io, fake, job, job_dir, .{});
    try expect(!late.ok());
    try expectContains(late.ended, "still at work after 0.2 seconds");
}

test "a job's twin: the .glb is moved to where the project reads it, and what kept it from being made is said" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const fake = try fixture.writeFakeBlender(allocator, sandbox.bin, .{});
    defer allocator.free(fake);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const to = try std.fs.path.join(arena, &.{ sandbox.root, "assets", "models", "hero.glb" });
    const job: bridge.Job = .{
        .kind = "run",
        .script = "zigame.result(1)",
        .params_json = "{}",
        .file = try std.fs.path.join(arena, &.{ sandbox.root, "art", "hero.blend" }),
        .file_exists = false,
        .save = true,
        .twin = .{ .to = to, .object = "Hero" },
        .project_root = sandbox.root,
    };
    const job_dir = try bridge.writeJob(arena, io, job);
    const order = try Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ job_dir, "twin.json" }), arena, .limited(4096));
    try expectEqualStrings("{\"object\":\"Hero\"}", order);
    const outcome = try bridge.runBackground(arena, io, fake, job, job_dir, .{});
    try expect(outcome.ok());
    try expectEqualStrings("", outcome.twin_problem);
    try expectEqual((try Dir.cwd().statFile(io, to, .{})).size, outcome.twin.?.bytes);
    // It was moved, not copied: the job's folder has no second one.
    try expect(if (Dir.cwd().access(io, try std.fs.path.join(arena, &.{ job_dir, "twin.glb" }), .{})) |_| false else |_| true);

    // The runner wrote the file but could not export it: the job is done all
    // the same, the model that was there stays, and its words come along.
    const before = try Dir.cwd().readFileAlloc(io, to, arena, .limited(1 << 24));
    Dir.cwd().deleteFile(io, try std.fs.path.join(arena, &.{ sandbox.bin, fixture.twin_from_file })) catch {};
    const failing_dir = try bridge.writeJob(arena, io, job);
    try Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ failing_dir, "twin-problem.txt" }), .data = "KeyError: no mesh named Hero" });
    const failed = try bridge.runBackground(arena, io, fake, job, failing_dir, .{});
    try expect(failed.ok());
    try expect(failed.twin == null);
    try expectEqualStrings("KeyError: no mesh named Hero", failed.twin_problem);
    try expectEqualStrings(before, try Dir.cwd().readFileAlloc(io, to, arena, .limited(1 << 24)));
}

test "a headless run's Python keeps its compiled scripts where it is told, and reads nothing else of ours" {
    // The stand-in is a shell script that says what it was given.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try Dir.cwd().createDirPath(io, sandbox.bin);
    const says = try std.fs.path.join(arena, &.{ sandbox.bin, "blender" });
    try Dir.cwd().writeFile(io, .{ .sub_path = says, .data =
        \\#!/bin/sh
        \\echo "cache=$PYTHONPYCACHEPREFIX user=$PYTHONNOUSERSITE path=$PYTHONPATH home=$PYTHONHOME"
        \\
    , .flags = .{ .permissions = .executable_file } });
    const job: bridge.Job = .{ .kind = "run", .script = "", .params_json = "{}", .file = null, .project_root = sandbox.root };
    const job_dir = try bridge.writeJob(arena, io, job);
    const cache = try std.fs.path.join(arena, &.{ sandbox.root, "python cache" });
    const with = try bridge.runBackground(arena, io, says, job, job_dir, .{ .python_cache = cache });
    try expectEqualStrings(try std.fmt.allocPrint(arena, "cache={s} user=1 path= home=\n", .{cache}), with.stdout);
}

test "a Blender behind a script ends with it when its time is up, and does not go on by itself" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const program = try stand_in_testing.path(arena, io);
    // As a package manager puts one on PATH: a script that starts the program
    // and waits for it.
    const name = if (is_windows) "blender.cmd" else "blender";
    const text = if (is_windows) "@\"{s}\" lives_on\r\n" else "#!/bin/sh\n\"{s}\" lives_on\nexit 0\n";
    try sandbox.tmp.dir.writeFile(io, .{ .sub_path = name, .data = try std.fmt.allocPrint(arena, text, .{program}), .flags = .{ .permissions = .executable_file } });
    const blender = try std.fs.path.join(arena, &.{ sandbox.root, name });

    defer child_run.reset();
    for ([_]bool{ true, false }) |in_the_editor| {
        // In a terminal, Ctrl+C reaches both there, and only the script ends.
        if (!in_the_editor and !is_windows) continue;
        if (in_the_editor) child_run.open() else child_run.reset();
        // Until the program was up before its time was: it takes a busy machine
        // some seconds to start one.
        for ([_]u32{ 2, 8, 30, 90 }) |seconds| {
            for ([_][]const u8{ "runs", "go", "survived" }) |left| sandbox.tmp.dir.deleteFile(io, left) catch {};
            const job: bridge.Job = .{
                .kind = "run",
                .script = "",
                .project_root = sandbox.root,
                .budget_ms = seconds * 1000,
            };
            const job_dir = try bridge.writeJob(arena, io, job);
            const late = try bridge.runBackground(arena, io, blender, job, job_dir, .{});
            try expectContains(late.ended, "still at work after");
            sandbox.tmp.dir.access(io, "runs", .{}) catch continue;
            break;
        } else return error.TheProgramNeverStarted;
        try sandbox.tmp.dir.writeFile(io, .{ .sub_path = "go", .data = "" });
        try std.Io.sleep(io, .fromMilliseconds(500), .awake);
        errdefer std.debug.print("in the editor: {}\n", .{in_the_editor});
        try std.testing.expectError(error.FileNotFound, sandbox.tmp.dir.access(io, "survived", .{}));
    }
}

test "the session file: where it lives per platform, what it holds, and what is refused" {
    const path = (try bridge.sessionFilePath(allocator, .{ .app_data = "C:/Users/p/AppData/Roaming", .home = "/home/p", .xdg_config_home = "/home/p/.config" })).?;
    defer allocator.free(path);
    try expect(std.mem.endsWith(u8, path, "zigame" ++ std.fs.path.sep_str ++ "blender-session.json"));
    if (builtin.os.tag == .macos) try expectEqualStrings("/home/p/Library/Application Support/zigame/blender-session.json", path);
    try expect(try bridge.sessionFilePath(allocator, .{}) == null);

    const session = bridge.parseSession(allocator, "{\"port\": 41234, \"token\": \"abc123\", \"pid\": 77, \"blender\": \"5.2.2\", \"file\": \"C:/art/hero.blend\"}").?;
    try expectEqual(@as(u16, 41234), session.port);
    try expectEqualStrings("abc123", session.tokenText());
    try expectEqual(@as(u64, 77), session.pid);
    try expectEqualStrings("5.2.2", session.blender());
    try expectEqualStrings("C:/art/hero.blend", session.file());
    try expect(bridge.parseSession(allocator, "{\"port\": 0, \"token\": \"x\"}") == null);
    try expect(bridge.parseSession(allocator, "{\"port\": 70000, \"token\": \"x\"}") == null);
    try expect(bridge.parseSession(allocator, "{\"port\": 5, \"token\": \"\"}") == null);
    try expect(bridge.parseSession(allocator, "{\"token\": \"x\"}") == null);
    try expect(bridge.parseSession(allocator, "not json") == null);
    try expect(bridge.parseSession(allocator, "[1]") == null);
}

/// **A stand-in add-on** on loopback: one connection at a time, one JSON line
/// in, one out. Refuses a wrong token like the real one; answers `ping` and
/// echoes a `run`'s job as its result. Records what it was asked.
const FakeAddon = struct {
    server: std.Io.net.Server,
    port: u16,
    token: []const u8,
    thread: ?std.Thread = null,
    threaded: std.Io.Threaded,
    requests: std.ArrayList([]u8) = .empty,
    mutex: std.Io.Mutex = .init,
    stop: std.atomic.Value(bool) = .init(false),
    run: std.atomic.Value(Run) = .init(.answered),

    /// What becomes of a `run`: its answer, none because Blender was closed
    /// meanwhile, or none for as long as the test goes on.
    const Run = enum(u8) { answered, closed, never_done };

    fn init(token: []const u8) !*FakeAddon {
        const self = try allocator.create(FakeAddon);
        errdefer allocator.destroy(self);
        self.* = .{ .server = undefined, .port = 0, .token = token, .threaded = .init(std.heap.page_allocator, .{}) };
        const server_io = self.threaded.io();
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        self.server = try address.listen(server_io, .{});
        self.port = self.server.socket.address.getPort();
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
        return self;
    }

    fn serve(self: *FakeAddon) void {
        const server_io = self.threaded.io();
        while (!self.stop.load(.acquire)) {
            const stream = self.server.accept(server_io) catch return;
            defer stream.close(server_io);
            var in_buffer: [16 * 1024]u8 = undefined;
            var reader = stream.reader(server_io, &in_buffer);
            const line = reader.interface.takeDelimiterExclusive('\n') catch continue;
            self.mutex.lockUncancelable(server_io);
            self.requests.append(allocator, allocator.dupe(u8, line) catch continue) catch {};
            self.mutex.unlock(server_io);
            var out_buffer: [4096]u8 = undefined;
            var writer = stream.writer(server_io, &out_buffer);
            const wanted = std.fmt.allocPrint(allocator, "\"token\": \"{s}\"", .{self.token}) catch continue;
            defer allocator.free(wanted);
            if (std.mem.indexOf(u8, line, wanted) == null) {
                writer.interface.writeAll("{\"ok\": false, \"error\": \"refused: bad token\"}\n") catch {};
            } else if (std.mem.indexOf(u8, line, "\"op\": \"ping\"") != null) {
                writer.interface.writeAll("{\"ok\": true, \"blender\": \"5.2.2\", \"file\": \"\"}\n") catch {};
            } else if (std.mem.indexOf(u8, line, "\"op\": \"run\"") != null) {
                switch (self.run.load(.acquire)) {
                    .answered => writer.interface.writeAll("{\"ok\": true, \"result\": {\"ran\": true, \"kind\": \"window\"}}\n") catch {},
                    .closed => continue,
                    .never_done => while (!self.stop.load(.acquire)) std.Io.sleep(server_io, .fromMilliseconds(5), .awake) catch {},
                }
            } else {
                writer.interface.writeAll("{\"ok\": false, \"error\": \"unknown op\"}\n") catch {};
            }
            writer.interface.flush() catch {};
        }
    }

    fn deinit(self: *FakeAddon) void {
        self.stop.store(true, .release);
        // Wake the accept with one last connection.
        const address = std.Io.net.IpAddress.parse("127.0.0.1", self.port) catch unreachable;
        if (address.connect(io, .{ .mode = .stream })) |stream| stream.close(io) else |_| {}
        if (self.thread) |thread| thread.join();
        self.server.deinit(self.threaded.io());
        for (self.requests.items) |request| allocator.free(request);
        self.requests.deinit(allocator);
        self.threaded.deinit();
        allocator.destroy(self);
    }

    fn sessionJson(self: *const FakeAddon, buffer: []u8) []const u8 {
        return std.fmt.bufPrint(buffer, "{{\"port\": {d}, \"token\": \"{s}\", \"pid\": 1, \"blender\": \"5.2.2\"}}", .{ self.port, self.token }) catch unreachable;
    }
};

test "the socket client pings the connected window, runs a job in it, and a wrong token or a closed window fall back to headless" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const addon = try FakeAddon.init("tok-secret");
    defer addon.deinit();

    var json_buffer: [256]u8 = undefined;
    const session = bridge.parseSession(allocator, addon.sessionJson(&json_buffer)).?;
    try expect(bridge.ping(arena, io, &session));
    var wrong = session;
    @memcpy(wrong.token[0..9], "tok-wrong");
    try expect(!bridge.ping(arena, io, &wrong));

    // A job through the window: the answer's result, and the arguments named.
    const session_file = try std.fs.path.join(arena, &.{ sandbox.root, "blender-session.json" });
    try Dir.cwd().writeFile(io, .{ .sub_path = session_file, .data = addon.sessionJson(&json_buffer) });
    const job: bridge.Job = .{ .kind = "run", .script = "pass", .file = null, .project_root = sandbox.root, .save = true };
    const job_dir = try bridge.writeJob(arena, io, job);
    const outcome = (try bridge.runWindow(arena, io, session_file, job, job_dir)) orelse return error.NotConnected;
    try expect(outcome.ok());
    try expectEqual(api.BlenderMode.window, outcome.mode);
    try expectContains(outcome.result_json.?, "\"kind\":\"window\"");
    addon.mutex.lockUncancelable(io);
    const last = addon.requests.items[addon.requests.items.len - 1];
    addon.mutex.unlock(io);
    try expectContains(last, "\"op\": \"run\"");
    try expectContains(last, "\"job\": ");
    try expectContains(last, "\"save\": \"1\"");
    try expectContains(last, "\"kind\": \"run\"");

    // Closed while it worked, or at it for longer than a job may take: said to
    // be that, and never "could not be started".
    addon.run.store(.closed, .release);
    const gone = (try bridge.runWindow(arena, io, session_file, job, job_dir)) orelse return error.NotConnected;
    try expect(!gone.ok());
    try expectContains(gone.ended, "went away before it was done");
    addon.run.store(.never_done, .release);
    var short = job;
    short.budget_ms = 200;
    const late = (try bridge.runWindow(arena, io, session_file, short, job_dir)) orelse return error.NotConnected;
    try expect(!late.ok());
    try expectContains(late.ended, "still at work after 0.2 seconds");

    // No session file, or a port nobody answers: not connected (null).
    try expect((try bridge.runWindow(arena, io, try std.fs.path.join(arena, &.{ sandbox.root, "none.json" }), job, job_dir)) == null);
    const stale = try std.fs.path.join(arena, &.{ sandbox.root, "stale.json" });
    try Dir.cwd().writeFile(io, .{ .sub_path = stale, .data = "{\"port\": 1, \"token\": \"x\"}" });
    try expect((try bridge.runWindow(arena, io, stale, job, job_dir)) == null);
}

test "adversarial: bridge.request honours budget_ms when a socket accepts and stalls" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The server holds the connection, reading nothing, until the test lets it
    // go, however long that takes: a request that ignored its budget would
    // come back only after `closed`. No clock is read, and the server has
    // none either (one that gave up on its own could close before a busy
    // machine's request did).
    const Stalled = struct {
        server: std.Io.net.Server,
        threaded: std.Io.Threaded,
        port: u16 = 0,
        let_go: std.atomic.Value(bool) = .init(false),
        closed: std.atomic.Value(bool) = .init(false),
        fn serve(self: *@This()) void {
            const server_io = self.threaded.io();
            const stream = self.server.accept(server_io) catch return;
            defer stream.close(server_io);
            while (!self.let_go.load(.acquire)) std.Io.sleep(server_io, .fromMilliseconds(10), .awake) catch {};
            self.closed.store(true, .release);
        }
        /// Let the connection go, and wake an accept still waiting for a
        /// request that never connected, so the thread ends on every path.
        fn release(self: *@This()) void {
            self.let_go.store(true, .release);
            const address = std.Io.net.IpAddress.parse("127.0.0.1", self.port) catch unreachable;
            if (address.connect(io, .{ .mode = .stream })) |stream| stream.close(io) else |_| {}
        }
    };
    var stalled: Stalled = .{ .server = undefined, .threaded = .init(std.heap.page_allocator, .{}) };
    defer stalled.threaded.deinit();
    const listen_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    stalled.server = try listen_addr.listen(stalled.threaded.io(), .{});
    defer stalled.server.deinit(stalled.threaded.io());
    stalled.port = stalled.server.socket.address.getPort();
    const thread = try std.Thread.spawn(.{}, Stalled.serve, .{&stalled});
    defer thread.join();
    defer stalled.release();

    var json_buf: [128]u8 = undefined;
    const json = try std.fmt.bufPrint(&json_buf, "{{\"port\": {d}, \"token\": \"tok\"}}", .{stalled.port});
    const session = bridge.parseSession(allocator, json).?;
    const outcome = bridge.request(arena, io, &session, "ping", "", 60);
    const still_held = !stalled.closed.load(.acquire);
    if (outcome) |_| return error.ExpectedTimeout else |_| {}
    // It gave up on its own 60 ms while the server still held the connection.
    try expect(still_held);
}
