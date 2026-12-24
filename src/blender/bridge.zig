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
//!   twin.json       the file's `.glb` is wanted too (`Job.twin`)
//! ```
//!
//! **Headless** (`runBackground`): `blender --background [file]
//! --disable-autoexec --python-exit-code 2 --python <job>/bootstrap.py -- --job
//! <job> --kind <k> --out <path> --file <blend> --save 0|1 --project <root>
//! [--views a,b]`. `--disable-autoexec` is the rule that no code IN the `.blend`
//! runs — only the engine's script, or the one the person approved. The result
//! is the JSON between the markers on stdout (`report.zig`).
//!
//! **The twin** (`Job.twin`): a job that saves a `.blend` whose `.glb` the
//! project keeps makes that too, in the same Blender: it reads the file it just
//! saved back and exports it into the job's folder, and the engine moves it into
//! place whole. A second Blender for the export would cost its start again.
//!
//! **Its end**: `run`'s `handle` ends it from another thread. When the program
//! that started it is gone, by a crash too, the runner ends itself
//! (`lib.end_with_parent`; on Windows its job object does).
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
const copy_file = @import("../util/copy_file.zig");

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
    /// `run` (the caller's own script), `stage`, `render`, `export`,
    /// `check_mesh`, `check_rig`, `check_animation`.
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
    /// `out` is one file the project reads: Blender writes it into the job's
    /// folder, and it is moved to `out` once it is whole.
    lands_whole: bool = false,
    /// `--views a,b` for the render job ("" otherwise).
    views: []const u8 = "",
    /// The project root, absolute (`zigame.project`).
    project_root: []const u8,
    budget_ms: u32 = default_budget_ms,
    /// The saved file's `.glb` as well, by the same Blender. Headless only: the
    /// connected window shows the person's file, which is not opened again.
    twin: ?Twin = null,
};

/// The `.glb` a `.blend` is exported to when it is saved (`art.mappingFor`).
pub const Twin = struct {
    /// Where it goes, absolute.
    to: []const u8,
    /// The one object it holds, with what it needs; "" for everything visible.
    object: []const u8 = "",
};

/// Which state of a file something was made from.
pub const Stamp = struct {
    size: u64,
    mtime_ns: i96,

    /// The file as it is on disk now; null when it is not there.
    pub fn of(io: std.Io, path: []const u8) ?Stamp {
        const stat = Dir.cwd().statFile(io, path, .{}) catch return null;
        return .{ .size = stat.size, .mtime_ns = stat.mtime.nanoseconds };
    }
};

/// A twin in place: its size, and the `.blend` it was made from.
pub const MadeTwin = struct { bytes: u64, from: Stamp };

/// What a job did. Strings are the arena's.
pub const Outcome = struct {
    exit_code: i32 = 0,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    /// The JSON the script answered, or null when it answered none.
    result_json: ?[]const u8 = null,
    milliseconds: u64 = 0,
    mode: api.BlenderMode = .background,
    /// The twin `Job.twin` asked for, once it is in place.
    twin: ?MadeTwin = null,
    /// Why there is none ("" when there is one, or none was asked for).
    twin_problem: []const u8 = "",
    /// Why one of the engine's own scripts made nothing, in its words
    /// (`lib.Refused`: an object the file does not have); "" when it did, or
    /// failed some other way.
    refused: []const u8 = "",
    /// Why Blender did not come to an end of its own: it was killed, it crashed,
    /// its time was up. What it printed last has nothing to do with that. ""
    /// when it ended by itself, however that went.
    ended: []const u8 = "",

    /// Why there is no answer, where more is known of that than how Blender
    /// ended and what it printed; "" otherwise.
    pub fn why(self: Outcome) []const u8 {
        return if (self.ended.len > 0) self.ended else self.refused;
    }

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
    if (job.twin) |twin| {
        const wanted = try std.json.Stringify.valueAlloc(arena, .{ .object = twin.object }, .{});
        try dir.writeFile(io, .{ .sub_path = "twin.json", .data = wanted });
    }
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

/// How a headless run is started, beyond the job.
pub const Start = struct {
    /// Where Blender's own Python keeps its compiled scripts between runs,
    /// absolute ("" leaves it to Blender). An install nobody may write into
    /// compiles them at every start otherwise, which is half of the start.
    python_cache: []const u8 = "",
    /// Ends the run from another thread.
    handle: ?*child_run.Handle = null,
};

/// The variables that would lead Blender's Python elsewhere once it reads its
/// environment (`--python-use-system-env`, for the cache alone).
const python_variables = [_][]const u8{ "PYTHONPATH", "PYTHONHOME", "PYTHONSTARTUP", "PYTHONINSPECT", "PYTHONOPTIMIZE", "PYTHONDONTWRITEBYTECODE", "PYTHONWARNINGS", "PYTHONUSERBASE" };

/// The child's environment: with `python_cache`, this process's with the
/// cache's folder in it and nothing else that would lead Python elsewhere;
/// without, what the system needs (`program_path.childEnviron`), or null.
fn childEnviron(arena: Allocator, start: Start) !?std.process.Environ.Map {
    if (start.python_cache.len == 0) return program_path.childEnviron(arena);
    var environ = (try program_path.childEnviron(arena)) orelse try program_path.readEnviron(arena);
    for (python_variables) |name| _ = environ.swapRemove(name);
    try environ.put("PYTHONPYCACHEPREFIX", start.python_cache);
    try environ.put("PYTHONNOUSERSITE", "1");
    return environ;
}

/// Blender's whole argv for a headless run. The arena's.
pub fn backgroundArgv(arena: Allocator, executable: []const u8, job: Job, job_dir: []const u8, start: Start) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    try list.appendSlice(arena, &.{ executable, "--background" });
    if (start.python_cache.len > 0) try list.append(arena, "--python-use-system-env");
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
pub fn runBackground(arena: Allocator, io: std.Io, executable: []const u8, job: Job, job_dir: []const u8, start: Start) !Outcome {
    const argv = try backgroundArgv(arena, executable, job, job_dir, start);
    const started = std.Io.Clock.awake.now(io);
    // A `.cmd` stand-in on Windows goes through cmd.exe, whose own search
    // must skip the working directory (`program_path.childEnviron`).
    var environ = try childEnviron(arena, start);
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
    const result = child_run.runScript(arena, io, options, start.handle) catch |err| switch (err) {
        // Ended before it began: the editor closes, or someone stopped it.
        error.Canceled => return .{ .exit_code = -1, .stderr = "stopped before it started" },
        // It ran, and was ended here.
        error.Timeout => return .{
            .exit_code = -1,
            .milliseconds = millisecondsSince(io, started),
            .ended = try std.fmt.allocPrint(arena, "Blender was still at work after {f}, as long as one job may take, and was ended: give it less to do at once", .{Limit{ .ms = job.budget_ms }}),
        },
        error.StreamTooLong => return .{
            .exit_code = -1,
            .milliseconds = millisecondsSince(io, started),
            .ended = std.fmt.comptimePrint("Blender printed more than {d} MB and was ended: print less", .{max_output_bytes >> 20}),
        },
        else => |other| {
            log.err("blender did not run ({s}): {s}", .{ @errorName(other), executable });
            return other;
        },
    };
    var outcome: Outcome = .{
        .exit_code = switch (result.term) {
            .exited => |code| @intCast(code),
            else => -1,
        },
        .stdout = result.stdout,
        .stderr = result.stderr,
        .result_json = report.find(result.stdout),
        .milliseconds = millisecondsSince(io, started),
        .mode = .background,
        .ended = try endedBy(arena, result.term),
    };
    try takeRefusal(arena, &outcome);
    if (job.twin) |twin| if (outcome.ok()) try placeTwin(arena, io, job_dir, twin, &outcome);
    return outcome;
}

fn millisecondsSince(io: std.Io, started: std.Io.Timestamp) u64 {
    return @intCast(@max(started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds(), 0));
}

/// A limit in words: "20 minutes", "1.5 seconds".
const Limit = struct {
    ms: u32,

    pub fn format(self: Limit, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const minutes = self.ms / std.time.ms_per_min;
        if (minutes > 0 and self.ms % std.time.ms_per_min == 0) return writer.print("{d} minute{s}", .{ minutes, if (minutes == 1) "" else "s" });
        try writer.print("{d} seconds", .{@as(f64, @floatFromInt(self.ms)) / std.time.ms_per_s});
    }
};

/// Which signal ended Blender, in words (`Outcome.ended`); "" when none did.
/// Windows has none: there a killed program just ends with a number.
fn endedBy(arena: Allocator, term: std.process.Child.Term) error{OutOfMemory}![]const u8 {
    const signal: u32 = switch (term) {
        // How a shell script round Blender passes on the signal that ended it.
        .exited => |code| if (builtin.os.tag != .windows and code > 128 and code <= 128 + 31) code - 128 else return "",
        // No number on a system without processes (the browser build).
        .signal => |name| if (@typeInfo(@TypeOf(name)) == .@"enum") @backingInt(name) else 0,
        .stopped, .unknown => 0,
    };
    return switch (signal) {
        0 => "Blender did not end by itself",
        9 => "Blender was killed before it was done. A computer does that when its memory runs out: send it again, with fewer jobs at the same time",
        // HUP, INT, TERM.
        1, 2, 15 => try std.fmt.allocPrint(arena, "something other than zigame told Blender to end before it was done (signal {d})", .{signal}),
        else => try std.fmt.allocPrint(arena, "Blender crashed (signal {d})", .{signal}),
    };
}

/// An answer that is a script's words of refusal is no answer: they become
/// `outcome.refused`.
fn takeRefusal(arena: Allocator, outcome: *Outcome) error{OutOfMemory}!void {
    const json = outcome.result_json orelse return;
    // The key is `REFUSED` in `scripts/lib.py`.
    if (std.mem.indexOf(u8, json, "\"zigame_refused\"") == null) return;
    const Words = struct { zigame_refused: []const u8 = "" };
    const answer = std.json.parseFromSliceLeaky(Words, arena, json, .{ .ignore_unknown_fields = true }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory;
    if (answer.zigame_refused.len == 0) return;
    outcome.refused = answer.zigame_refused;
    outcome.result_json = null;
}

/// The twin the runner wrote into `job_dir`, moved to where it goes: a reader
/// sees the model before or the one after, never half of one. What kept it from
/// being made is `outcome.twin_problem`; the job itself stays done.
fn placeTwin(arena: Allocator, io: std.Io, job_dir: []const u8, twin: Twin, outcome: *Outcome) !void {
    const made = try std.fs.path.join(arena, &.{ job_dir, "twin.glb" });
    const from_path = try std.fs.path.join(arena, &.{ job_dir, "twin-from.json" });
    const from_text = Dir.cwd().readFileAlloc(io, from_path, arena, .limited(4096)) catch {
        const said = Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ job_dir, "twin-problem.txt" }), arena, .limited(4096)) catch "Blender wrote no .glb and did not say why";
        outcome.twin_problem = said;
        return;
    };
    const From = struct { size: u64, mtime_ns: i64 };
    const from = std.json.parseFromSliceLeaky(From, arena, from_text, .{ .ignore_unknown_fields = true }) catch {
        outcome.twin_problem = "Blender did not say which file its .glb was made from";
        return;
    };
    const stat = Dir.cwd().statFile(io, made, .{}) catch {
        outcome.twin_problem = "Blender said it wrote the .glb, but it is not there";
        return;
    };
    if (try moveInto(arena, io, made, twin.to)) |problem| {
        outcome.twin_problem = problem;
        return;
    }
    outcome.twin = .{ .bytes = stat.size, .from = .{ .size = from.size, .mtime_ns = from.mtime_ns } };
}

/// Put the file `made` where the project reads it, whole: whoever opens `to`
/// sees the old one or the new one. Answers why not, or null.
pub fn moveInto(arena: Allocator, io: std.Io, made: []const u8, to: []const u8) error{OutOfMemory}!?[]const u8 {
    if (std.fs.path.dirname(to)) |parent| Dir.cwd().createDirPath(io, parent) catch {};
    Dir.cwd().rename(made, Dir.cwd(), to, io) catch |err| {
        if (err == error.FileNotFound) return "the exporter wrote no file";
        // Another file system (a linked assets folder): copied, not moved.
        log.debug("{s} is copied, not moved ({s})", .{ to, @errorName(err) });
        copy_file.copyFile(Dir.cwd(), made, Dir.cwd(), to, io, .{}) catch |copy_err| {
            return try std.fmt.allocPrint(arena, "{s} could not be written ({s})", .{ to, @errorName(copy_err) });
        };
    };
    return null;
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

/// A job of this program is in the connected window, which does one at a time
/// and answers no ping meanwhile.
var window_taken: std.atomic.Value(bool) = .init(false);

/// **Run the job in the connected window.** Null when no Blender is listening
/// (no session file, or its port does not answer) or another job of ours is in
/// it; the caller then runs headless. `session_file` is `sessionFilePath`'s.
pub fn runWindow(arena: Allocator, io: std.Io, session_file: []const u8, job: Job, job_dir: []const u8) !?Outcome {
    const session = readSession(arena, io, session_file) orelse return null;
    if (window_taken.swap(true, .acq_rel)) return null;
    defer window_taken.store(false, .release);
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
    var outcome: Outcome = .{ .mode = .window, .exit_code = -1 };
    // The window is the person's: it is left to its work, or it is gone.
    const answer: []const u8 = request(arena, io, &session, "run", extra.written(), job.budget_ms) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.Timeout => {
            outcome.milliseconds = millisecondsSince(io, started);
            outcome.ended = try std.fmt.allocPrint(arena, "the open Blender window was still at work after {f}, as long as one job may take, and zigame waits no longer", .{Limit{ .ms = job.budget_ms }});
            return outcome;
        },
        else => blk: {
            log.warn("the open Blender window gave no answer ({s})", .{@errorName(err)});
            break :blk "";
        },
    };
    outcome.milliseconds = millisecondsSince(io, started);
    if (answer.len == 0) {
        outcome.ended = "the open Blender window went away before it was done";
        return outcome;
    }
    outcome.exit_code = 0;
    outcome.stdout = answer;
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
    try takeRefusal(arena, &outcome);
    return outcome;
}

test {
    _ = @import("bridge_tests.zig");
}
