//! **Running a job in Blender** (docs/ASSETS.md → "The art
//! pipeline"; docs/PRIVACY.md → "What listens"). A job is a folder the engine
//! writes and Blender reads, whichever way it runs:
//!
//! ```
//! .zigame/blender/jobs/<kind>-<n>/
//!   bootstrap.py    the headless runner (scripts/bootstrap.py)
//!   lib.py          the shared library (scripts/lib.py)
//!   script.py       what runs: the caller's Python, or a shipped script
//!   params.json     `zigame.params`
//!   pipeline/*.py   every shipped stage, for `zigame.stage(name)`
//! ```
//!
//! **Headless** (`runBackground`): `blender --background [file]
//! --disable-autoexec --python-exit-code 2 --python <job>/bootstrap.py -- --job
//! <job> --kind <k> --out <path> --file <blend> --save 0|1 --project <root>
//! [--views a,b]`. `--disable-autoexec` is the rule that no code IN the `.blend`
//! runs — only the engine's script, or the one the person approved. The result
//! is the JSON between the markers on stdout (`report.zig`).
//!
//! **A window** (`runWindow`): when a Blender the add-on is enabled in is
//! open, it listens on 127.0.0.1 at a port the OS picked and wrote, with a
//! token, into `blender-session.json` in zigame's per-user config folder
//! (readable by this user only). One JSON line each way; the token must match
//! or the add-on refuses. The job runs on Blender's main thread, so the person
//! watches the model change. A session file whose port does not answer is
//! stale (Blender closed) and is ignored.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("../ops/api.zig");
const scripts = @import("scripts.zig");
const report = @import("report.zig");
const discover = @import("discover.zig");
const program_path = @import("../util/program_path.zig");
const child_run = @import("../util/child_run.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const log = @import("../util/log.zig").scoped(.blender);

/// Where jobs are written, project-relative.
pub const jobs_folder = ".zigame/blender/jobs";
/// The session file's name in zigame's per-user config folder.
pub const session_file_name = "blender-session.json";
/// The exit code a raising script makes Blender end with (`--python-exit-code`).
pub const python_exit_code = "2";
/// Most output kept of each stream.
pub const max_output_bytes: usize = 4 << 20;
/// How long a headless job may take before it is killed (a character build
/// is seconds; a render of a turntable a minute).
pub const default_budget_ms: u32 = 20 * 60 * 1000;
/// How long the connected window gets to answer a ping.
pub const ping_budget_ms: u32 = 2000;

/// One job, as the caller describes it.
pub const Job = struct {
    /// `run`, `render`, `export`, `check_mesh`, `check_rig`, `check_animation`.
    kind: []const u8,
    /// The Python that runs.
    script: []const u8,
    /// A JSON object.
    params_json: []const u8 = "{}",
    /// The `.blend`, absolute; null runs in a fresh factory scene.
    file: ?[]const u8 = null,
    /// Whether the file exists (null `file` never does): a missing one is
    /// made by the save, from the factory scene.
    file_exists: bool = false,
    /// Save the file after the script (as `file`).
    save: bool = false,
    /// Where the job writes (absolute; "" when it writes nothing).
    out: []const u8 = "",
    /// `--views a,b` for the render job ("" otherwise).
    views: []const u8 = "",
    /// The project root, absolute (`zigame.project`).
    project_root: []const u8,
    budget_ms: u32 = default_budget_ms,
    /// Closing the editor waits for this run, which writes what the project
    /// needs, instead of ending it (`util/child_run.zig`).
    waited_on_close: bool = false,
};

/// What a job did. Strings are the arena's.
pub const Outcome = struct {
    exit_code: i32 = 0,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    /// The JSON the script answered, or null when it answered none.
    result_json: ?[]const u8 = null,
    milliseconds: u64 = 0,
    mode: api.BlenderMode = .background,

    /// Exit 0 and an answer.
    pub fn ok(self: Outcome) bool {
        return self.exit_code == 0 and self.result_json != null;
    }
};

/// Write the job folder under `<project_root>/.zigame/blender/jobs/`; answers
/// its absolute path (the arena's).
pub fn writeJob(arena: Allocator, io: std.Io, job: Job) ![]const u8 {
    var nonce: [4]u8 = undefined;
    io.random(&nonce);
    const relative = try std.fmt.allocPrint(arena, "{s}/{s}-{d}-{x}", .{ jobs_folder, job.kind, std.Io.Clock.real.now(io).toSeconds(), std.fmt.bytesToHex(nonce, .lower) });
    const dir_path = try std.fs.path.join(arena, &.{ job.project_root, relative });
    try Dir.cwd().createDirPath(io, dir_path);
    var dir = try Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "bootstrap.py", .data = scripts.bootstrap });
    try dir.writeFile(io, .{ .sub_path = "lib.py", .data = scripts.lib });
    try dir.writeFile(io, .{ .sub_path = "script.py", .data = job.script });
    try dir.writeFile(io, .{ .sub_path = "params.json", .data = job.params_json });
    try dir.createDirPath(io, "pipeline");
    for (scripts.stages) |stage| {
        const name = try std.fmt.allocPrint(arena, "pipeline/{s}.py", .{stage.name});
        try dir.writeFile(io, .{ .sub_path = name, .data = stage.source });
    }
    return dir_path;
}

/// Remove a job folder (after a job that succeeded; a failed one is kept for
/// a person to read).
pub fn removeJob(io: std.Io, job_dir: []const u8) void {
    Dir.cwd().deleteTree(io, job_dir) catch {};
}

/// The arguments after `--`, the same for both modes. The arena's.
pub fn jobArgs(arena: Allocator, job: Job, job_dir: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    try list.appendSlice(arena, &.{ "--job", job_dir, "--kind", job.kind, "--out", job.out, "--file", job.file orelse "", "--save", if (job.save) "1" else "0", "--project", job.project_root });
    if (job.views.len > 0) try list.appendSlice(arena, &.{ "--views", job.views });
    return list.toOwnedSlice(arena);
}

/// Blender's whole argv for a headless run. The arena's.
pub fn backgroundArgv(arena: Allocator, executable: []const u8, job: Job, job_dir: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    try list.appendSlice(arena, &.{ executable, "--background" });
    if (job.file) |file| {
        if (job.file_exists) {
            try list.append(arena, file);
        } else {
            try list.append(arena, "--factory-startup");
        }
    } else {
        try list.append(arena, "--factory-startup");
    }
    const bootstrap = try std.fs.path.join(arena, &.{ job_dir, "bootstrap.py" });
    try list.appendSlice(arena, &.{ "--disable-autoexec", "--python-exit-code", python_exit_code, "--python", bootstrap, "--" });
    try list.appendSlice(arena, try jobArgs(arena, job, job_dir));
    return list.toOwnedSlice(arena);
}

/// **Run the job headless** with the Blender at `executable`, the job already
/// written to `job_dir`. Never fails for what Blender did (that is the
/// outcome); only for what could not be started or read.
pub fn runBackground(arena: Allocator, io: std.Io, executable: []const u8, job: Job, job_dir: []const u8) !Outcome {
    const argv = try backgroundArgv(arena, executable, job, job_dir);
    const started = std.Io.Clock.awake.now(io);
    // A `.cmd` stand-in on Windows goes through cmd.exe, whose own search
    // must skip the working directory (`program_path.childEnviron`).
    var environ = try program_path.childEnviron(arena);
    defer if (environ) |*map| map.deinit();
    const options: std.process.RunOptions = .{
        .argv = argv,
        .cwd = .{ .path = job.project_root },
        .environ_map = if (environ) |*map| map else null,
        .create_no_window = true,
        .stdout_limit = .limited(max_output_bytes),
        .stderr_limit = .limited(max_output_bytes),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(job.budget_ms), .clock = .awake } },
    };
    const result = (if (job.waited_on_close) child_run.runUnheld(arena, io, options) else child_run.run(arena, io, options)) catch |err| {
        log.err("blender did not run ({s}): {s}", .{ @errorName(err), executable });
        return err;
    };
    const elapsed = started.durationTo(std.Io.Clock.awake.now(io));
    // A signal or a stop is "not a clean exit": -1 (the signal's number is an
    // enum on some platforms and nobody reads it here).
    const exit_code: i32 = switch (result.term) {
        .exited => |code| @intCast(code),
        else => -1,
    };
    return .{
        .exit_code = exit_code,
        .stdout = result.stdout,
        .stderr = result.stderr,
        .result_json = report.find(result.stdout),
        .milliseconds = @intCast(@max(elapsed.toMilliseconds(), 0)),
        .mode = .background,
    };
}

// ─── The connected window ────────────────────────────────────────────────────

/// What the add-on wrote when its Blender started listening.
pub const Session = struct {
    port: u16,
    token: [64]u8 = undefined,
    token_len: usize = 0,
    pid: u64 = 0,
    file_buffer: [Dir.max_path_bytes]u8 = undefined,
    file_len: usize = 0,
    blender_buffer: [32]u8 = undefined,
    blender_len: usize = 0,

    pub fn tokenText(self: *const Session) []const u8 {
        return self.token[0..self.token_len];
    }

    pub fn file(self: *const Session) []const u8 {
        return self.file_buffer[0..self.file_len];
    }

    pub fn blender(self: *const Session) []const u8 {
        return self.blender_buffer[0..self.blender_len];
    }
};

/// Where the add-on writes its session file for this user: zigame's per-user
/// config folder (`%APPDATA%\zigame\`, `~/Library/Application Support/zigame/`,
/// `$XDG_CONFIG_HOME/zigame/` else `~/.config/zigame/`). Null when the
/// environment names no home. Caller frees.
pub fn sessionFilePath(allocator: Allocator, env: discover.Env) error{OutOfMemory}!?[]u8 {
    switch (builtin.os.tag) {
        .windows => {
            if (nonEmpty(env.app_data)) |roaming| return try std.fs.path.join(allocator, &.{ roaming, "zigame", session_file_name });
            const home = nonEmpty(env.home) orelse return null;
            return try std.fs.path.join(allocator, &.{ home, "AppData", "Roaming", "zigame", session_file_name });
        },
        .macos => {
            const home = nonEmpty(env.home) orelse return null;
            return try std.fs.path.join(allocator, &.{ home, "Library", "Application Support", "zigame", session_file_name });
        },
        else => {
            if (nonEmpty(env.xdg_config_home)) |config| return try std.fs.path.join(allocator, &.{ config, "zigame", session_file_name });
            const home = nonEmpty(env.home) orelse return null;
            return try std.fs.path.join(allocator, &.{ home, ".config", "zigame", session_file_name });
        },
    }
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

/// Read the session file at `path`; null when there is none or it is not
/// the add-on's JSON.
pub fn readSession(allocator: Allocator, io: std.Io, path: []const u8) ?Session {
    const bytes = Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024)) catch return null;
    defer allocator.free(bytes);
    return parseSession(allocator, bytes);
}

/// `{"port": N, "token": "...", "pid": N, "blender": "5.2.2", "file": "..."}`.
pub fn parseSession(allocator: Allocator, bytes: []const u8) ?Session {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return null;
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |object| object,
        else => return null,
    };
    const port_value = object.get("port") orelse return null;
    const port: u16 = switch (port_value) {
        .integer => |integer| if (integer > 0 and integer <= std.math.maxInt(u16)) @intCast(integer) else return null,
        else => return null,
    };
    const token_value = object.get("token") orelse return null;
    const token = switch (token_value) {
        .string => |text| text,
        else => return null,
    };
    if (token.len == 0 or token.len > 64) return null;
    var session = Session{ .port = port };
    @memcpy(session.token[0..token.len], token);
    session.token_len = token.len;
    if (object.get("pid")) |value| {
        if (value == .integer and value.integer >= 0) session.pid = @intCast(value.integer);
    }
    if (object.get("file")) |value| {
        if (value == .string) {
            const length = @min(value.string.len, session.file_buffer.len);
            @memcpy(session.file_buffer[0..length], value.string[0..length]);
            session.file_len = length;
        }
    }
    if (object.get("blender")) |value| {
        if (value == .string) {
            const length = @min(value.string.len, session.blender_buffer.len);
            @memcpy(session.blender_buffer[0..length], value.string[0..length]);
            session.blender_len = length;
        }
    }
    return session;
}

/// One request to the add-on: `body_json` (an object without the token; the
/// token is added) as one line, the one-line answer back. The arena's.
pub fn request(arena: Allocator, io: std.Io, session: *const Session, op: []const u8, extra_json: []const u8, budget_ms: u32) ![]u8 {
    if (comptime builtin.single_threaded) return requestInline(arena, io, session, op, extra_json);
    if (budget_ms == 0) return requestInline(arena, io, session, op, extra_json);

    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const race_io = threaded.io();
    const Race = union(enum) {
        answer: anyerror![]u8,
        timeout: void,
    };
    const Task = struct {
        fn call(task_io: std.Io, target: *const Session, op_name: []const u8, extra: []const u8) anyerror![]u8 {
            return requestInline(std.heap.page_allocator, task_io, target, op_name, extra);
        }
        fn watch(task_io: std.Io, ms: u32) void {
            std.Io.sleep(task_io, .fromMilliseconds(ms), .awake) catch {};
        }
    };
    var results: [2]Race = undefined;
    var select: std.Io.Select(Race) = .init(race_io, &results);
    select.concurrent(.answer, Task.call, .{ race_io, session, op, extra_json }) catch {
        select.cancelDiscard();
        return requestInline(arena, io, session, op, extra_json);
    };
    select.concurrent(.timeout, Task.watch, .{ race_io, budget_ms }) catch {
        const only = select.await() catch |err| {
            select.cancelDiscard();
            return err;
        };
        select.cancelDiscard();
        const raw = try only.answer;
        defer std.heap.page_allocator.free(raw);
        return arena.dupe(u8, raw);
    };
    const first = select.await() catch |err| {
        select.cancelDiscard();
        return err;
    };
    select.cancelDiscard();
    return switch (first) {
        .answer => |outcome| blk: {
            const raw = try outcome;
            defer std.heap.page_allocator.free(raw);
            break :blk try arena.dupe(u8, raw);
        },
        .timeout => error.Timeout,
    };
}

fn requestInline(arena: Allocator, io: std.Io, session: *const Session, op: []const u8, extra_json: []const u8) ![]u8 {
    // No connect timeout: a loopback port nobody listens on refuses at once,
    // and `netConnectIp` with a timeout is unimplemented on Windows in this
    // Zig (a `@panic("TODO")`). The budget above bounds the whole exchange.
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", session.port);
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var out_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &out_buffer);
    // `extra_json` is an object's inner fields (`"job": "...", "args": {...}`), or "".
    try writer.interface.print("{{\"token\": \"{s}\", \"op\": \"{s}\"{s}{s}}}\n", .{ session.tokenText(), op, if (extra_json.len > 0) ", " else "", extra_json });
    try writer.interface.flush();
    stream.shutdown(io, .send) catch {};
    var in_buffer: [16 * 1024]u8 = undefined;
    var reader = stream.reader(io, &in_buffer);
    const answer = try reader.interface.allocRemaining(arena, .limited(report.max_result_bytes));
    return answer;
}

/// `text` as a JSON string literal (quoted, escaped). The arena's.
fn quoted(arena: Allocator, text: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(arena, text, .{});
}

/// Whether the session's Blender answers a ping (it is still open).
pub fn ping(arena: Allocator, io: std.Io, session: *const Session) bool {
    const answer = request(arena, io, session, "ping", "", ping_budget_ms) catch return false;
    return std.mem.indexOf(u8, answer, "\"ok\": true") != null or std.mem.indexOf(u8, answer, "\"ok\":true") != null;
}

/// **Run the job in the connected window.** Null when no Blender is listening
/// (no session file, or its port does not answer); the caller then runs
/// headless. `session_file` is `sessionFilePath`'s.
pub fn runWindow(arena: Allocator, io: std.Io, session_file: []const u8, job: Job, job_dir: []const u8) !?Outcome {
    const session = readSession(arena, io, session_file) orelse return null;
    if (!ping(arena, io, &session)) return null;
    const started = std.Io.Clock.awake.now(io);
    // The same arguments the headless runner gets, as a JSON object (each
    // string quoted on its own: a `Stringify` writes one document).
    const args = try jobArgs(arena, job, job_dir);
    var extra: std.Io.Writer.Allocating = .init(arena);
    try extra.writer.print("\"job\": {s}, \"args\": {{", .{try quoted(arena, job_dir)});
    var index: usize = 0;
    while (index + 1 < args.len) : (index += 2) {
        try extra.writer.print("{s}{s}: {s}", .{ if (index > 0) ", " else "", try quoted(arena, args[index][2..]), try quoted(arena, args[index + 1]) });
    }
    try extra.writer.writeAll("}");
    const answer = try request(arena, io, &session, "run", extra.written(), job.budget_ms);
    const elapsed = started.durationTo(std.Io.Clock.awake.now(io));
    var outcome = Outcome{ .mode = .window, .milliseconds = @intCast(@max(elapsed.toMilliseconds(), 0)), .stdout = answer };
    var parsed = std.json.parseFromSlice(std.json.Value, arena, std.mem.trim(u8, answer, " \r\n"), .{}) catch {
        outcome.exit_code = 1;
        outcome.stderr = "the connected Blender did not answer JSON";
        return outcome;
    };
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |object| object,
        else => {
            outcome.exit_code = 1;
            outcome.stderr = "the connected Blender's answer is not an object";
            return outcome;
        },
    };
    const ok = if (object.get("ok")) |value| value == .bool and value.bool else false;
    if (!ok) {
        outcome.exit_code = 1;
        var problem: std.Io.Writer.Allocating = .init(arena);
        if (object.get("error")) |value| {
            if (value == .string) try problem.writer.writeAll(value.string);
        }
        if (object.get("traceback")) |value| {
            if (value == .string) try problem.writer.print("\n{s}", .{value.string});
        }
        outcome.stderr = problem.written();
        return outcome;
    }
    if (object.get("result")) |value| {
        outcome.result_json = try std.json.Stringify.valueAlloc(arena, value, .{});
    } else {
        outcome.result_json = "{}";
    }
    return outcome;
}

test {
    _ = @import("bridge_tests.zig");
}
