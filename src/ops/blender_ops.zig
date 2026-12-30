//! **The Session's half of the art pipeline** (docs/ASSETS.md → "The art pipeline"): `blender_status`,
//! `setup_blender`, `blender_run`, `blender_render` and `blender_export` —
//! the doors the CLI (`zigame blender`), the MCP tools, `/blender` and the
//! setup card share. The stage checks and the watcher's export-on-save are
//! `art_ops.zig`.
//!
//! Every answer is an arena the caller frees; a refusal is an answer with
//! `ok = false` and the reason in `refused` (no Blender, an untrusted
//! project, a file outside `art/`, a stage nobody knows), so the tool's text
//! says what to do and the chat can open the setup card on it. Only what
//! could not be started or read at all is an `api.Error`.
//!
//! **Where Blender is looked for** is the Session's `blender_host` (`Host`):
//! the process environment by default, a sandbox in every test — the gate
//! (`gate23_tests.zig`) runs a fake Blender from a scratch PATH and installs
//! from a fake blender.org, and nothing here reaches a person's real
//! `%APPDATA%`.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const update = @import("../package/update.zig");
const discover = @import("../blender/discover.zig");
const install = @import("../blender/install.zig");
const addon = @import("../blender/addon.zig");
const scripts = @import("../blender/scripts.zig");
const bridge = @import("../blender/bridge.zig");
const seats = @import("../blender/seats.zig");
const report = @import("../blender/report.zig");
const art = @import("../blender/art.zig");
const stage_params = @import("../blender/stage_params.zig");
const stage_spawn = @import("stage_spawn.zig");
const blender_news = @import("blender_news.zig");
const gltf = @import("../assets/gltf.zig");
const newer_file = @import("../project/newer_file.zig");

const Session = ops_mod.Session;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const log = @import("../util/log.zig").scoped(.blender);

/// **The machine the art pipeline runs on**: where Blender and its user
/// folders are looked for, how a download reaches blender.org, what is
/// installed. The defaults are this machine; a test hands in a sandbox.
pub const Host = struct {
    /// Where Blender is looked for; null reads the process environment.
    env: ?discover.Env = null,
    /// How `setup_blender` downloads; null is the network (`update.HttpFetcher`).
    fetcher: ?update.Fetcher = null,
    /// The release to install; null is this engine's pin for this platform.
    pin: ?install.Pin = null,
    /// Export a saved `.blend` on the watcher's own (owner) thread, in a Blender
    /// of its own, rather than beside the frame: what tests do, so the twin is
    /// there when they look.
    synchronous_exports: bool = false,
    /// The add-on's session file; null derives it from `env`.
    session_file: ?[]const u8 = null,
    /// How long one headless job may take.
    budget_ms: u32 = bridge.default_budget_ms,
    /// How many jobs run at once; null is as many as this machine takes
    /// (`blender_background.zig`).
    at_once: ?u32 = null,
    /// What this machine has, where a test says so; null looks.
    machine: ?Machine = null,
};

/// What decides how many Blenders a machine takes.
pub const Machine = struct { threads: usize, free_bytes: u64 };

/// What every Blender tool answers when there is no Blender: who can fix it.
pub const not_set_up_sentence = "Blender is not set up on this machine, so the art pipeline cannot run. Only the person can set it up: /blender in the chat (the Set up Blender card), or `zigame blender <dir> setup`.";
/// What `blender_run` answers in an untrusted Session.
pub const untrusted_sentence = "This project is not trusted on this machine, so no Blender script runs against it. Only the person can trust it: \"Trust this project\" on the card the chat shows when the project opens.";
/// The views `blender_render` knows.
pub const views = [_][]const u8{ "front", "back", "left", "right", "top", "three_quarter", "turntable" };
/// Where renders go, project-relative.
pub const renders_folder = ".zigame/blender/renders";
/// Most turntable frames.
pub const max_turntable_frames: u32 = 72;
/// Largest picture asked for.
pub const max_render_side: u32 = 4096;

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// The environment Blender is looked for in: the host's, or the process's
/// (owned for the call).
pub const Environment = struct {
    process: ?discover.ProcessEnv = null,
    env: discover.Env,

    pub fn init(session: *const Session) error{OutOfMemory}!Environment {
        if (session.blender_host.env) |env| return .{ .env = env };
        const process = discover.ProcessEnv.init(session.allocator) catch return error.OutOfMemory;
        var self: Environment = .{ .process = process, .env = undefined };
        self.env = self.process.?.env();
        return self;
    }

    pub fn deinit(self: *Environment) void {
        if (self.process) |*process| process.deinit();
        self.* = undefined;
    }
};

/// A Blender that was found, with its version when it answered.
pub const Located = struct {
    path: []const u8,
    source: api.BlenderSource,
    version: ?discover.Version,
};

/// Find Blender and ask its version (the arena's strings).
pub fn locate(session: *const Session, arena: Allocator, env: discover.Env) error{OutOfMemory}!?Located {
    var found = (try discover.find(arena, session.io, env)) orelse return null;
    defer found.deinit(arena);
    return .{
        .path = try arena.dupe(u8, found.path),
        .source = found.source,
        .version = discover.readVersion(arena, session.io, found.path),
    };
}

/// The add-on's session file for this environment (the arena's), or null.
fn sessionFile(session: *const Session, arena: Allocator, env: discover.Env) error{OutOfMemory}!?[]const u8 {
    if (session.blender_host.session_file) |path| return path;
    return try bridge.sessionFilePath(arena, env);
}

// ─── blender_status ─────────────────────────────────────────────────────────

/// `blender_status`: what this machine has, every `art/*.blend`, and Blender's
/// jobs. A call that waits is answered here once they are done
/// (`blender_wait.zig`); one made in line waits here itself.
pub fn opBlenderStatus(ctx: *anyopaque, allocator: Allocator, request: api.BlenderStatusRequest) api.Error!api.BlenderStatus {
    const session = from(ctx);
    if (request.wait) session.blender_jobs.finishAll(session);
    const arena = try api.newArena(allocator);
    errdefer api.freeArena(arena);
    const scratch = arena.allocator();
    var status = api.BlenderStatus{ .arena = arena };
    status.jobs = try session.blender_jobs.describe(scratch, session.io, request.job);
    if (request.job != 0) return status;
    var environment = try Environment.init(session);
    defer environment.deinit();
    const env = environment.env;

    const pin = session.blender_host.pin orelse install.hostPin();
    status.pinned_version = if (pin) |pinned| try scratch.dupe(u8, pinned.version) else install.pinned_version;
    status.installable = pin != null;
    if (env.tools_dir) |tools| status.install_dir = try install.installDir(scratch, tools);

    if (try locate(session, scratch, env)) |found| {
        status.found = true;
        status.executable = found.path;
        status.source = found.source;
        if (found.version) |version| {
            var text_buffer: [32]u8 = undefined;
            status.version = try scratch.dupe(u8, version.text(&text_buffer));
            var series_buffer: [16]u8 = undefined;
            if (try addon.userScriptsDir(scratch, env, version.series(&series_buffer))) |dir| {
                status.addon_dir = dir;
                status.addon_installed = addon.isInstalled(session.io, dir);
            }
        }
        if (try sessionFile(session, scratch, env)) |file| {
            if (bridge.readSession(scratch, session.io, file)) |live| status.connected = bridge.ping(scratch, session.io, &live);
        }
    } else {
        status.problem = not_set_up_sentence;
    }
    status.art = try artFiles(session, scratch);
    return status;
}

/// Every `.blend` under `art/` with its twin (`api.ArtFile`s in the arena).
fn artFiles(session: *const Session, scratch: Allocator) error{OutOfMemory}![]const api.ArtFile {
    const sources = try art.listSources(scratch, session.io, session.project.root);
    const list = try scratch.alloc(api.ArtFile, sources.len);
    for (sources, list) |source, *entry| {
        const mapping = art.mappingFor(scratch, session.io, session.project.root, source) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => art.Mapping{ .to = try art.defaultTarget(scratch, source), .from_sidecar = true },
        };
        entry.* = .{
            .path = source,
            .exports_to = if (mapping.exports) mapping.to else "",
            .exported = mapping.exports and session.project.exists(mapping.to),
            .render_only = !mapping.exports,
            .sidecar = mapping.from_sidecar,
        };
    }
    return list;
}

// ─── setup_blender ──────────────────────────────────────────────────────────

fn logProgress(context: ?*anyopaque, stage: []const u8) void {
    _ = context;
    log.info("setup_blender: {s}", .{stage});
}

/// `setup_blender` (the person's): find Blender, else install the pin and
/// write the add-on. See `api.Ops.setupBlender`.
pub fn opSetupBlender(ctx: *anyopaque, allocator: Allocator, request: api.BlenderSetupRequest) api.Error!api.BlenderSetupResult {
    const session = from(ctx);
    const arena = try api.newArena(allocator);
    errdefer api.freeArena(arena);
    const scratch = arena.allocator();
    var result = api.BlenderSetupResult{ .arena = arena };
    const started = std.Io.Clock.awake.now(session.io);
    defer result.milliseconds = @intCast(@max(started.durationTo(std.Io.Clock.awake.now(session.io)).toMilliseconds(), 0));
    var environment = try Environment.init(session);
    defer environment.deinit();
    const env = environment.env;

    if (!request.force) {
        if (try locate(session, scratch, env)) |found| {
            result.installed = true;
            result.already = true;
            result.executable = found.path;
            if (found.version) |version| {
                var text_buffer: [32]u8 = undefined;
                result.version = try scratch.dupe(u8, version.text(&text_buffer));
                try writeAddon(session, scratch, env, version, &result);
            } else {
                result.refused = "Blender was found but did not answer --version, so the add-on's folder is unknown";
            }
            return result;
        }
    }

    const tools = env.tools_dir orelse {
        result.refused = "this machine names no per-user folder (LOCALAPPDATA, XDG_DATA_HOME or HOME), so there is nowhere to install Blender for you";
        return result;
    };
    // The network: a private threaded Io, so the fetcher's timeout can race.
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    var http = update.HttpFetcher{ .allocator = std.heap.page_allocator, .io = threaded.io(), .budget_ms = install.download_budget_ms };
    const fetcher = session.blender_host.fetcher orelse http.fetcher();
    const outcome = try install.install(.{
        .allocator = session.allocator,
        .io = session.io,
        .fetcher = fetcher,
        .tools_dir = tools,
        .pin = session.blender_host.pin,
        .progress = .{ .call = logProgress },
    });
    switch (outcome) {
        .refused => |words| {
            result.refused = try scratch.dupe(u8, words.message());
            log.warn("setup_blender refused: {s}", .{result.refused});
        },
        .installed => |installed| {
            defer session.allocator.free(installed.path);
            result.installed = true;
            result.executable = try scratch.dupe(u8, installed.path);
            var text_buffer: [32]u8 = undefined;
            result.version = try scratch.dupe(u8, installed.version.text(&text_buffer));
            result.proof = try scratch.dupe(u8, installed.proof.message());
            try writeAddon(session, scratch, env, installed.version, &result);
        },
    }
    return result;
}

/// Write the add-on for `version`'s series into the user scripts folder and
/// say so on the result.
fn writeAddon(session: *const Session, scratch: Allocator, env: discover.Env, version: discover.Version, result: *api.BlenderSetupResult) error{OutOfMemory}!void {
    var series_buffer: [16]u8 = undefined;
    const dir = (try addon.userScriptsDir(scratch, env, version.series(&series_buffer))) orelse {
        result.refused = "Blender's user scripts folder is unknown (no APPDATA or HOME), so the add-on was not written";
        return;
    };
    result.addon_dir = dir;
    addon.write(scratch, session.io, dir) catch |err| {
        log.warn("the add-on could not be written into {s} ({s})", .{ dir, @errorName(err) });
        result.refused = try std.fmt.allocPrint(scratch, "Blender is installed, but the add-on could not be written into {s} ({s})", .{ dir, @errorName(err) });
        return;
    };
    result.addon_installed = addon.isInstalled(session.io, dir);
}

// ─── The common ground of run, render, export and the checks ───────────────

/// Blender ready to run a job, or the refusal.
pub const Ready = union(enum) {
    ok: Located,
    refused: []const u8,
};

/// Blender, or `not_set_up_sentence`. Its version is not asked: that starts
/// Blender once more, and a job needs only where it is (`blender_status`
/// asks it).
pub fn requireBlender(session: *const Session, scratch: Allocator, env: discover.Env) error{OutOfMemory}!Ready {
    var found = (try discover.find(scratch, session.io, env)) orelse return .{ .refused = not_set_up_sentence };
    defer found.deinit(scratch);
    return .{ .ok = .{ .path = try scratch.dupe(u8, found.path), .source = found.source, .version = null } };
}

/// **A job ready to start**: everything Blender needs and nothing of the
/// Session's, so it runs in line (the CLI, `zigame mcp`, a test) or on a
/// worker with its own `Io` (`blender_background.zig`, the editor).
pub const Launch = struct {
    job: bridge.Job,
    /// Blender's executable.
    executable: []const u8,
    /// The connected window's session file, or null: headless.
    window: ?[]const u8 = null,
    /// How a headless one is started: Blender's compiled scripts kept between
    /// runs, and who may end it.
    start: bridge.Start = .{},

    /// A copy whose strings live in `arena` (a worker's own).
    pub fn copy(self: Launch, arena: Allocator) error{OutOfMemory}!Launch {
        var job = self.job;
        job.kind = try arena.dupe(u8, job.kind);
        job.script = try arena.dupe(u8, job.script);
        job.params_json = try arena.dupe(u8, job.params_json);
        if (job.file) |file| job.file = try arena.dupe(u8, file);
        job.out = try arena.dupe(u8, job.out);
        job.views = try arena.dupe(u8, job.views);
        job.project_root = try arena.dupe(u8, job.project_root);
        if (job.twin) |twin| job.twin = .{ .to = try arena.dupe(u8, twin.to), .object = try arena.dupe(u8, twin.object) };
        return .{
            .job = job,
            .executable = try arena.dupe(u8, self.executable),
            .window = if (self.window) |window| try arena.dupe(u8, window) else null,
            .start = .{ .python_cache = try arena.dupe(u8, self.start.python_cache), .handle = self.start.handle },
        };
    }
};

/// The launch of `job`: in the connected window unless `background_only`.
pub fn launchFor(session: *const Session, scratch: Allocator, env: discover.Env, located: Located, job: bridge.Job, background_only: bool) error{OutOfMemory}!Launch {
    return .{
        .job = job,
        .executable = located.path,
        .window = if (background_only) null else try sessionFile(session, scratch, env),
        .start = .{ .python_cache = if (env.tools_dir) |tools| try std.fs.path.join(scratch, &.{ tools, python_cache_folder }) else "" },
    };
}

/// Where the Blenders of every zigame of this user's are counted
/// (`blender/seats.zig`), `allocator`'s; "" where no folder is the user's own,
/// and in a test that did not say which.
pub fn seatsFolder(session: *const Session, allocator: Allocator) error{OutOfMemory}![]const u8 {
    if (builtin.is_test and session.blender_host.env == null) return "";
    var environment = try Environment.init(session);
    defer environment.deinit();
    const tools = environment.env.tools_dir orelse return "";
    return std.fs.path.join(allocator, &.{ tools, seats.folder_name });
}

/// Where Blender's Python keeps its compiled scripts between runs, in zigame's
/// per-user tools folder (`bridge.Start.python_cache`).
pub const python_cache_folder = "blender-python-cache";

/// **Run a launch** with `io` and `arena` and no Session: the job folder
/// written, the connected window when there is one, else headless; the
/// folder removed on success (or when the script refused in words), kept for
/// reading on a failure, with what Blender said in `stderr.txt`.
pub fn runLaunch(arena: Allocator, io: std.Io, launch: Launch) !bridge.Outcome {
    const job_dir = try bridge.writeJob(arena, io, launch.job);
    var job = launch.job;
    if (job.lands_whole) job.out = try std.fs.path.join(arena, &.{ job_dir, std.fs.path.basename(job.out) });
    var outcome: ?bridge.Outcome = null;
    if (launch.window) |file| outcome = try bridge.runWindow(arena, io, file, job, job_dir);
    var done = outcome orelse try bridge.runBackground(arena, io, launch.executable, job, job_dir, launch.start);
    if (job.lands_whole and done.ok()) {
        if (try bridge.moveInto(arena, io, job.out, launch.job.out)) |problem| {
            done.result_json = null;
            done.stderr = problem;
        }
    }
    const stopped = if (launch.start.handle) |handle| handle.isEnded() else false;
    if (done.ok() or stopped or done.refused.len > 0) {
        bridge.removeJob(io, job_dir);
    } else {
        if (std.fs.path.join(arena, &.{ job_dir, "stderr.txt" })) |path| Dir.cwd().writeFile(io, .{ .sub_path = path, .data = done.stderr }) catch {} else |_| {}
        log.warn("blender job {s} kept for reading: {s} (exit {d})", .{ launch.job.kind, job_dir, done.exit_code });
    }
    return done;
}

/// What a launch that could not run becomes for its op.
fn launchError(name: []const u8, err: anyerror) api.Error {
    log.err("{s}: {s}", .{ name, @errorName(err) });
    return if (err == error.OutOfMemory) error.OutOfMemory else error.IoFailed;
}

/// A `.blend` under `art/`, checked: the relative path normalised, the
/// absolute one, whether it is there.
pub const ArtPath = struct {
    relative: []const u8,
    absolute: []const u8,
    exists: bool,
};

pub const PathCheck = union(enum) {
    ok: ArtPath,
    refused: []const u8,
};

/// Check a caller's `file`: under `art/`, a `.blend`, inside the project;
/// `must_exist` refuses one that is not there.
pub fn checkArtPath(session: *const Session, scratch: Allocator, file: []const u8, must_exist: bool) error{OutOfMemory}!PathCheck {
    if (file.len == 0) return .{ .refused = "name the .blend to work on: a project-relative path under art/ (art/hero.blend)" };
    const relative = try scratch.dupe(u8, file);
    std.mem.replaceScalar(u8, relative, '\\', '/');
    if (!art.isSource(relative) or std.mem.indexOf(u8, relative, "//") != null) {
        return .{ .refused = try std.fmt.allocPrint(scratch, "{s} is not a .blend under art/: Blender sources live in the project's art/ folder (art/<name>.blend)", .{file}) };
    }
    const absolute = session.project.resolveForWrite(scratch, relative) catch {
        return .{ .refused = try std.fmt.allocPrint(scratch, "{s} leaves the project: a source lives under art/", .{file}) };
    };
    const exists = discover.isFile(session.io, absolute);
    if (must_exist and !exists) {
        return .{ .refused = try std.fmt.allocPrint(scratch, "{s} is not there; blender_status lists every .blend under art/", .{relative}) };
    }
    return .{ .ok = .{ .relative = relative, .absolute = absolute, .exists = exists } };
}

/// Run a job: in the connected window when there is one and the caller did
/// not ask for headless, else headless; the job folder removed on success.
pub fn runJob(session: *const Session, scratch: Allocator, env: discover.Env, located: Located, job: bridge.Job, background_only: bool) !bridge.Outcome {
    return runLaunch(scratch, session.io, try launchFor(session, scratch, env, located, job, background_only));
}

/// A JSON object, or "{}" for nothing; refused words for anything else.
pub fn checkParams(scratch: Allocator, params_json: []const u8) error{OutOfMemory}!union(enum) { ok: []const u8, refused: []const u8 } {
    const trimmed = std.mem.trim(u8, params_json, " \t\r\n");
    if (trimmed.len == 0) return .{ .ok = "{}" };
    var parsed = std.json.parseFromSlice(std.json.Value, scratch, trimmed, .{}) catch {
        return .{ .refused = "params must be a JSON object" };
    };
    defer parsed.deinit();
    if (parsed.value != .object) return .{ .refused = "params must be a JSON object" };
    return .{ .ok = trimmed };
}

/// `{"object": "<name>"}`: the export job's parameters.
pub fn objectParams(scratch: Allocator, object: []const u8) error{OutOfMemory}![]const u8 {
    var params: std.Io.Writer.Allocating = .init(scratch);
    var json: std.json.Stringify = .{ .writer = &params.writer };
    json.beginObject() catch return error.OutOfMemory;
    json.objectField("object") catch return error.OutOfMemory;
    json.write(object) catch return error.OutOfMemory;
    json.endObject() catch return error.OutOfMemory;
    return params.written();
}

/// The render job's parameters.
fn renderParams(scratch: Allocator, wanted: []const []const u8, request: api.BlenderRenderRequest, frames: u32) error{OutOfMemory}![]const u8 {
    var params: std.Io.Writer.Allocating = .init(scratch);
    var json: std.json.Stringify = .{ .writer = &params.writer };
    json.beginObject() catch return error.OutOfMemory;
    json.objectField("views") catch return error.OutOfMemory;
    json.write(wanted) catch return error.OutOfMemory;
    json.objectField("width") catch return error.OutOfMemory;
    json.write(request.width) catch return error.OutOfMemory;
    json.objectField("height") catch return error.OutOfMemory;
    json.write(request.height) catch return error.OutOfMemory;
    json.objectField("object") catch return error.OutOfMemory;
    json.write(request.object) catch return error.OutOfMemory;
    json.objectField("turntable_frames") catch return error.OutOfMemory;
    json.write(frames) catch return error.OutOfMemory;
    json.endObject() catch return error.OutOfMemory;
    return params.written();
}

/// The folder a job's outputs go to, project-relative, under `.zigame/blender/`.
pub fn outputFolder(scratch: Allocator, base: []const u8, source: []const u8, sub: []const u8) error{OutOfMemory}![]const u8 {
    if (sub.len > 0) return std.fmt.allocPrint(scratch, "{s}/{s}/{s}", .{ base, art.stem(source), sub });
    return std.fmt.allocPrint(scratch, "{s}/{s}", .{ base, art.stem(source) });
}

// ─── blender_run ────────────────────────────────────────────────────────────
//
// Each job op is three halves: the plan (on the Session's thread: the checks,
// the file, Blender found, no process started), the launch (`runLaunch`, no
// Session) and the answer (on the Session's thread again). In line here; in
// the editor `blender_background.zig` runs the launch on a worker of its own,
// so the frame never waits for Blender.

/// `blender_run`: a script or a shipped stage against a `.blend` under
/// `art/` (made when missing). See `api.Ops.blenderRun`.
pub fn opBlenderRun(ctx: *anyopaque, allocator: Allocator, request: api.BlenderRunRequest) api.Error!api.BlenderRunResult {
    const session = from(ctx);
    var result = api.BlenderRunResult{ .arena = try api.newArena(allocator), .stage = request.stage };
    errdefer api.freeArena(result.arena);
    const scratch = result.arena.allocator();
    session.blender_jobs.finishFor(session, request.file);
    const launch = (try planRun(session, scratch, request, &result)) orelse return result;
    const outcome = runLaunch(scratch, session.io, launch) catch |err| return launchError("blender_run", err);
    try finishRun(session, &result, outcome);
    if (result.ok and request.spawn_json.len > 0) {
        // In line the model comes first, and it stays when a row is refused.
        const stood = try stage_spawn.stand(session, scratch, request, result.asset_path);
        result.spawned = stood.entities;
        result.spawn_note = if (stood.refused.len > 0) stood.refused else stood.note;
    }
    return result;
}

/// `blender_run` up to Blender: the trust, the script or the stage, the
/// parameters, the file, Blender found. Null when `result` says why not.
pub fn planRun(session: *Session, scratch: Allocator, request: api.BlenderRunRequest, result: *api.BlenderRunResult) api.Error!?Launch {
    if (!session.trusted) {
        result.refused = untrusted_sentence;
        return null;
    }
    // The script: the caller's, or the stage's.
    var source: []const u8 = request.script;
    if (request.stage.len > 0) {
        const stage = scripts.stage(request.stage) orelse {
            var names: [512]u8 = undefined;
            result.refused = try std.fmt.allocPrint(scratch, "no pipeline stage is named {s}; the stages are {s}", .{ request.stage, scripts.stageNames(&names) });
            return null;
        };
        source = stage.source;
    } else if (std.mem.trim(u8, source, " \t\r\n").len == 0) {
        result.refused = "give a script (Python with zigame.params and zigame.result in scope) or a stage to run";
        return null;
    }
    var params = switch (try checkParams(scratch, request.params_json)) {
        .ok => |text| text,
        .refused => |words| {
            result.refused = words;
            return null;
        },
    };
    const path = switch (try checkArtPath(session, scratch, request.file, false)) {
        .ok => |path| path,
        .refused => |words| {
            result.refused = words;
            return null;
        },
    };
    if (request.stage.len > 0) {
        if (try stageRefusal(scratch, request.stage, params)) |words| {
            result.refused = words;
            return null;
        }
        params = try stage_params.withoutNulls(scratch, params);
    }
    result.file = path.relative;
    if (scripts.stage(request.stage)) |stage| result.to = try stageTarget(scratch, stage, path.relative, params);
    var environment = try Environment.init(session);
    defer environment.deinit();
    const located = switch (try requireBlender(session, scratch, environment.env)) {
        .ok => |found| found,
        .refused => |words| {
            result.refused = words;
            return null;
        },
    };
    if (!path.exists) {
        if (std.fs.path.dirname(path.absolute)) |parent| Dir.cwd().createDirPath(session.io, parent) catch {};
    }
    if (request.stage.len == 0) result.script_path = try keepScript(session, scratch, path.relative, source);
    // What stands in the scene needs its `.glb`, whoever exports the others.
    const twin = if (request.save) try twinOf(session, scratch, path.relative, request.spawn_json.len > 0) else null;
    if (twin) |kept| result.asset_path = kept.relative;
    return try launchFor(session, scratch, environment.env, located, .{
        .kind = if (request.stage.len > 0) "stage" else "run",
        .script = source,
        .params_json = params,
        .file = path.absolute,
        .file_exists = path.exists,
        .save = request.save,
        .project_root = session.project.root,
        .budget_ms = session.blender_host.budget_ms,
        .twin = if (twin) |kept| kept.twin else null,
    }, request.background);
}

/// The `.glb` a save of `source` keeps up to date, or null: this host exports
/// no saved file by itself (a one-shot command, a test), or the file's sidecar
/// says it exports nothing or cannot be read (the export says so when asked).
fn twinOf(session: *Session, scratch: Allocator, source: []const u8, wanted: bool) error{OutOfMemory}!?struct { relative: []const u8, twin: bridge.Twin } {
    if (!wanted and !exportsOnSave(session)) return null;
    const mapping = art.mappingFor(scratch, session.io, session.project.root, source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (!mapping.exports) return null;
    const absolute = session.project.resolveForWrite(scratch, mapping.to) catch return null;
    return .{ .relative = mapping.to, .twin = .{ .to = absolute, .object = mapping.object } };
}

/// The `.glb` a save of `source` is exported to, project-relative; "" when its
/// sidecar says none or does not read (the export says so when it is made).
pub fn exportTarget(session: *const Session, scratch: Allocator, source: []const u8) []const u8 {
    const mapping = art.mappingFor(scratch, session.io, session.project.root, source) catch return "";
    return if (mapping.exports) mapping.to else "";
}

/// Whether a `.blend` saved in this session's project is exported by itself:
/// the watcher sees it (`art_ops.onArtChanged`), and does not export it in line.
pub fn exportsOnSave(session: *const Session) bool {
    return session.watcher != null and session.trusted and !session.blender_host.synchronous_exports;
}

/// `blender_run`'s answer from what Blender did, its words copied into the
/// answer's arena (a worker's outcome is freed after).
pub fn finishRun(session: *const Session, result: *api.BlenderRunResult, outcome: bridge.Outcome) error{OutOfMemory}!void {
    const scratch = result.arena.allocator();
    result.started = false;
    if (outcome.twin) |twin| {
        result.asset_bytes = twin.bytes;
    } else if (outcome.mode == .background or !exportsOnSave(session)) {
        // In the connected window the watcher exports the file once it is saved.
        result.asset_path = "";
        result.asset_problem = try scratch.dupe(u8, outcome.twin_problem);
    }
    result.ok = outcome.ok();
    if (!result.ok) result.to = "";
    result.exit_code = outcome.exit_code;
    result.result_json = if (outcome.result_json) |json| try scratch.dupe(u8, json) else "";
    result.stdout = try scratch.dupe(u8, report.tail(outcome.stdout, 64 * 1024));
    result.stderr = try scratch.dupe(u8, report.tail(if (result.stage.len > 0) try stageWords(scratch, outcome.stderr) else outcome.stderr, 64 * 1024));
    result.milliseconds = outcome.milliseconds;
    result.mode = outcome.mode;
    if (outcome.ended.len > 0) {
        result.refused = try scratch.dupe(u8, outcome.ended);
    } else if (outcome.refused.len > 0) {
        result.refused = try std.fmt.allocPrint(scratch, "stage {s}: {s}", .{ result.stage, outcome.refused });
    } else if (!result.ok and result.refused.len == 0 and outcome.result_json == null and outcome.exit_code == 0) {
        result.refused = "Blender ran but the script answered nothing (it did not reach zigame.result)";
    }
    log.info("blender_run {s} on {s}: exit {d} ({s}, {d} ms)", .{ if (result.stage.len > 0) result.stage else "script", result.file, outcome.exit_code, @tagName(outcome.mode), outcome.milliseconds });
}

/// What Blender said about a stage. A stage is the engine's own script: where in
/// it Python stopped says nothing to whoever gave the parameters, the line under
/// the traceback does. The whole is kept with the job (`runLaunch`).
fn stageWords(scratch: Allocator, stderr: []const u8) error{OutOfMemory}![]const u8 {
    const at = std.mem.indexOf(u8, stderr, "Traceback (most recent call last):") orelse return stderr;
    return std.fmt.allocPrint(scratch, "{s}{s}\n", .{ stderr[0..at], blender_news.lastWords(stderr[at..], "") });
}

/// Why `params_json` does not suit the shipped stage `stage_name`, or null
/// (docs/ASSETS.md → "A stage's parameters"): a key its header does not
/// say, a value of another type or out of its range, a preset turned into a
/// kind it has no numbers for (`stage_params.refusal`), or a `to` (export,
/// lods) outside the project's `assets/`. A stage
/// runs only the engine's own script, so this is all that is checked before
/// `blender_stage` runs one without asking.
fn stageRefusal(scratch: Allocator, stage_name: []const u8, params_json: []const u8) error{OutOfMemory}!?[]const u8 {
    if (stage_params.refusal(scratch, stage_name, params_json)) |words| {
        if (words) |text| return text;
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // The engine's own header, held by `stage_params_tests.zig`.
        error.NoHeader, error.BadHeader => log.warn("stage {s}: its params header does not read ({s})", .{ stage_name, @errorName(err) }),
    }
    const value = std.json.parseFromSliceLeaky(std.json.Value, scratch, params_json, .{}) catch return null;
    if (value != .object) return null;
    const to = value.object.get("to") orelse return null;
    const ok = switch (to) {
        .string => |text| text.len == 0 or if (art.checkTarget(scratch, text)) |_| true else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => false,
        },
        else => false,
    };
    if (ok) return null;
    return try std.fmt.allocPrint(scratch, "stage {s}'s to must be assets/<name>.glb inside the project", .{stage_name});
}

/// The `.glb` a run of `stage` on `source` writes itself, project-relative: its
/// `to`, or the one its script takes by itself; "" for a stage that only saves
/// its file.
fn stageTarget(scratch: Allocator, stage: *const scripts.Named, source: []const u8, params_json: []const u8) error{OutOfMemory}![]const u8 {
    if (stage.writes.len == 0) return "";
    const own = try std.fmt.allocPrint(scratch, "assets/models/{s}{s}", .{ art.stem(source), stage.writes });
    const value = std.json.parseFromSliceLeaky(std.json.Value, scratch, params_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return own,
    };
    const to = if (value == .object) value.object.get("to") orelse return own else return own;
    if (to != .string or to.string.len == 0) return own;
    return art.checkTarget(scratch, to.string) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Refused before this (`stageRefusal`).
        else => "",
    };
}

/// Where a `blender_run` script is kept (docs/ASSETS.md → "A script is
/// kept"): `art/scripts/<blend's stem>-<n>.py`.
pub const scripts_folder = "art/scripts";

/// Keep the script a run is about to run in the project, numbered after the
/// `.blend` it runs on (`art/scripts/hero-3.py`), so the person can read it
/// and run it again; the same script as the latest one is not written twice.
/// Answers the project-relative path, or "" when it could not be written
/// (logged; the run goes on).
fn keepScript(session: *Session, scratch: Allocator, blend: []const u8, script: []const u8) error{OutOfMemory}![]const u8 {
    const name = art.stem(blend);
    const folder = session.project.resolveForWrite(scratch, scripts_folder) catch return "";
    Dir.cwd().createDirPath(session.io, folder) catch |err| {
        log.warn("cannot keep the script under {s}: {s}", .{ scripts_folder, @errorName(err) });
        return "";
    };
    var dir = Dir.cwd().openDir(session.io, folder, .{ .iterate = true }) catch |err| {
        log.warn("cannot keep the script under {s}: {s}", .{ scripts_folder, @errorName(err) });
        return "";
    };
    defer dir.close(session.io);
    var highest: u32 = 0;
    var it = dir.iterate();
    while (it.next(session.io) catch null) |entry| {
        if (entry.kind != .file) continue;
        highest = @max(highest, scriptNumber(entry.name, name) orelse continue);
    }
    if (highest > 0) {
        const latest = try std.fmt.allocPrint(scratch, "{s}-{d}.py", .{ name, highest });
        if (dir.readFileAlloc(session.io, latest, scratch, .limited(script.len + 1))) |bytes| {
            if (std.mem.eql(u8, bytes, script)) return try std.fmt.allocPrint(scratch, "{s}/{s}", .{ scripts_folder, latest });
        } else |_| {}
    }
    const file_name = try std.fmt.allocPrint(scratch, "{s}-{d}.py", .{ name, highest + 1 });
    dir.writeFile(session.io, .{ .sub_path = file_name, .data = script }) catch |err| {
        log.warn("cannot keep the script as {s}/{s}: {s}", .{ scripts_folder, file_name, @errorName(err) });
        return "";
    };
    return try std.fmt.allocPrint(scratch, "{s}/{s}", .{ scripts_folder, file_name });
}

/// `hero-12.py` is script 12 of `hero`; anything else is null.
pub fn scriptNumber(file_name: []const u8, stem: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, file_name, stem)) return null;
    const rest = file_name[stem.len..];
    if (rest.len < "-1.py".len or rest[0] != '-' or !std.mem.endsWith(u8, rest, ".py")) return null;
    return std.fmt.parseInt(u32, rest[1 .. rest.len - ".py".len], 10) catch null;
}

// ─── blender_stages ─────────────────────────────────────────────────────────

/// `blender_stages`, on the vtable: it needs no Session (and no Blender), so
/// the mailbox calls it in place.
pub fn opBlenderStages(ctx: *anyopaque, allocator: Allocator, request: api.BlenderStagesRequest) api.Error!api.BlenderStagesResult {
    _ = ctx;
    return blenderStages(allocator, request);
}

/// **What the shipped stages are** (`blender/scripts.zig`), each with its
/// line; or, for one stage, every parameter its script's header says, with
/// its type, default and what it does (`blender/stage_params.zig`).
pub fn blenderStages(allocator: Allocator, request: api.BlenderStagesRequest) api.Error!api.BlenderStagesResult {
    const arena = try api.newArena(allocator);
    errdefer api.freeArena(arena);
    const scratch = arena.allocator();
    var result: api.BlenderStagesResult = .{ .arena = arena };
    if (request.stage.len == 0) {
        const list = try scratch.alloc(api.BlenderStageInfo, scripts.stages.len);
        for (&scripts.stages, list) |*named, *info| info.* = .{ .name = named.name, .summary = named.summary };
        result.stages = list;
        return result;
    }
    const named = scripts.stage(request.stage) orelse {
        var names: [512]u8 = undefined;
        result.refused = try std.fmt.allocPrint(scratch, "no pipeline stage is named {s}; the stages are {s}", .{ request.stage, scripts.stageNames(&names) });
        return result;
    };
    const header = stage_params.parse(scratch, named.source) catch |err| return headerError(named.name, err);
    const params = (stage_params.paramsOf(scratch, named.name) catch |err| return headerError(named.name, err)).?;
    const info = try scratch.alloc(api.BlenderStageInfo, 1);
    info[0] = .{ .name = named.name, .summary = named.summary, .params = try listedParams(scratch, params), .runs = header.from };
    result.stages = info;
    return result;
}

fn listedParams(scratch: Allocator, params: []const stage_params.Param) error{OutOfMemory}![]const api.BlenderStageParam {
    const out = try scratch.alloc(api.BlenderStageParam, params.len);
    for (params, out) |param, *entry| {
        entry.* = .{ .name = param.name, .kind = param.kind, .default = param.default, .about = param.about, .keys = try listedParams(scratch, param.parts) };
    }
    return out;
}

fn headerError(stage_name: []const u8, err: stage_params.ParseError) api.Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    log.err("stage {s}: its params header does not read ({s})", .{ stage_name, @errorName(err) });
    return error.InvalidJson;
}

// ─── blender_render ─────────────────────────────────────────────────────────

fn knownView(name: []const u8) bool {
    for (views) |view| {
        if (std.mem.eql(u8, view, name)) return true;
    }
    return false;
}

/// The views a render makes: the request's, else front and three-quarter.
fn wantedViews(request: api.BlenderRenderRequest) []const []const u8 {
    return if (request.views.len == 0) &.{ "front", "three_quarter" } else request.views;
}

fn turntableFrames(request: api.BlenderRenderRequest) u32 {
    return @min(@max(request.turntable_frames, 1), max_turntable_frames);
}

/// `blender_render`: named views to PNGs under `.zigame/blender/renders/`.
pub fn opBlenderRender(ctx: *anyopaque, allocator: Allocator, request: api.BlenderRenderRequest) api.Error!api.BlenderRenderResult {
    const session = from(ctx);
    var result = api.BlenderRenderResult{ .arena = try api.newArena(allocator) };
    errdefer api.freeArena(result.arena);
    const scratch = result.arena.allocator();
    session.blender_jobs.finishFor(session, request.file);
    const launch = (try planRender(session, scratch, request, &result)) orelse return result;
    const outcome = runLaunch(scratch, session.io, launch) catch |err| return launchError("blender_render", err);
    try finishRender(session, &result, request, outcome);
    return result;
}

/// `blender_render` up to Blender: the views, the size, the file, the
/// folder. Null when `result` says why not.
pub fn planRender(session: *Session, scratch: Allocator, request: api.BlenderRenderRequest, result: *api.BlenderRenderResult) api.Error!?Launch {
    // A stranger's .blend names images and libraries Blender reads with
    // autoexec off (a host file, a UNC share): never in an untrusted project.
    if (!session.trusted) {
        result.refused = untrusted_sentence;
        return null;
    }
    const wanted = wantedViews(request);
    for (wanted) |view| {
        if (!knownView(view)) {
            result.refused = try std.fmt.allocPrint(scratch, "no view is called {s}: the views are front, back, left, right, top, three_quarter and turntable", .{view});
            return null;
        }
    }
    if (request.width == 0 or request.height == 0 or request.width > max_render_side or request.height > max_render_side) {
        result.refused = try std.fmt.allocPrint(scratch, "a render is 1 to {d} pixels a side", .{max_render_side});
        return null;
    }
    const path = switch (try checkArtPath(session, scratch, request.file, true)) {
        .ok => |path| path,
        .refused => |words| {
            result.refused = words;
            return null;
        },
    };
    var environment = try Environment.init(session);
    defer environment.deinit();
    const located = switch (try requireBlender(session, scratch, environment.env)) {
        .ok => |found| found,
        .refused => |words| {
            result.refused = words;
            return null;
        },
    };
    const out_relative = if (request.out_dir.len > 0) blk: {
        const cleaned = try scratch.dupe(u8, request.out_dir);
        std.mem.replaceScalar(u8, cleaned, '\\', '/');
        if (!std.mem.startsWith(u8, cleaned, ".zigame/blender/") or std.mem.indexOf(u8, cleaned, "..") != null) {
            result.refused = "renders go under .zigame/blender/ (never project content)";
            return null;
        }
        break :blk std.mem.trimEnd(u8, cleaned, "/");
    } else try outputFolder(scratch, renders_folder, path.relative, "");
    result.out_dir = out_relative;
    const out_absolute = session.project.resolveForWrite(scratch, out_relative) catch return error.IoFailed;
    Dir.cwd().createDirPath(session.io, out_absolute) catch return error.IoFailed;

    // The parameters the render script reads, and `--views` for the argv.
    const params = try renderParams(scratch, wanted, request, turntableFrames(request));
    const views_arg = try std.mem.join(scratch, ",", wanted);
    return try launchFor(session, scratch, environment.env, located, .{
        .kind = "render",
        .script = scripts.job("render").?.source,
        .params_json = params,
        .file = path.absolute,
        .file_exists = true,
        .out = out_absolute,
        .views = views_arg,
        .project_root = session.project.root,
        .budget_ms = session.blender_host.budget_ms,
    }, true);
}

/// `blender_render`'s answer: every picture asked for, each checked to be there.
pub fn finishRender(session: *Session, result: *api.BlenderRenderResult, request: api.BlenderRenderRequest, outcome: bridge.Outcome) error{OutOfMemory}!void {
    const scratch = result.arena.allocator();
    const frames = turntableFrames(request);
    result.exit_code = outcome.exit_code;
    result.stderr = try scratch.dupe(u8, report.tail(outcome.stderr, 64 * 1024));
    result.milliseconds = outcome.milliseconds;
    // The pictures, by construction, each checked to be there.
    var paths: std.ArrayList([]const u8) = .empty;
    var all_there = true;
    for (wantedViews(request)) |view| {
        if (std.mem.eql(u8, view, "turntable")) {
            for (0..frames) |frame| {
                const relative = try std.fmt.allocPrint(scratch, "{s}/turntable_{d:0>2}.png", .{ result.out_dir, frame });
                if (!session.project.exists(relative)) all_there = false;
                try paths.append(scratch, relative);
            }
            continue;
        }
        const relative = try std.fmt.allocPrint(scratch, "{s}/{s}.png", .{ result.out_dir, view });
        if (!session.project.exists(relative)) all_there = false;
        try paths.append(scratch, relative);
    }
    if (outcome.why().len > 0) {
        result.refused = try scratch.dupe(u8, outcome.why());
        return;
    }
    result.paths = try paths.toOwnedSlice(scratch);
    result.ok = outcome.ok() and all_there;
    if (!result.ok and outcome.exit_code == 0 and !all_there) result.refused = "Blender ran but not every picture was written; its output says why";
}

// ─── blender_export ─────────────────────────────────────────────────────────

/// `blender_export`: a `.blend` to glTF under `assets/`, read back.
pub fn opBlenderExport(ctx: *anyopaque, allocator: Allocator, request: api.BlenderExportRequest) api.Error!api.BlenderExportResult {
    const session = from(ctx);
    var result = api.BlenderExportResult{ .arena = try api.newArena(allocator) };
    errdefer api.freeArena(result.arena);
    const scratch = result.arena.allocator();
    session.blender_jobs.finishFor(session, request.file);
    const launch = (try planExport(session, scratch, request, &result)) orelse return result;
    const outcome = runLaunch(scratch, session.io, launch) catch |err| return launchError("blender_export", err);
    try finishExport(session, &result, request.file, outcome);
    return result;
}

/// `blender_export` up to Blender: the file, where it goes (`to`, the
/// sidecar, the convention), Blender found. Null when `result` says why not.
pub fn planExport(session: *Session, scratch: Allocator, request: api.BlenderExportRequest, result: *api.BlenderExportResult) api.Error!?Launch {
    // As `planRender`: an export packs whatever images the file names.
    if (!session.trusted) {
        result.refused = untrusted_sentence;
        return null;
    }
    const path = switch (try checkArtPath(session, scratch, request.file, true)) {
        .ok => |path| path,
        .refused => |words| {
            result.refused = words;
            return null;
        },
    };
    var target: []const u8 = undefined;
    var object: []const u8 = request.object;
    if (request.to.len > 0) {
        target = art.checkTarget(scratch, request.to) catch {
            result.refused = try std.fmt.allocPrint(scratch, "{s} is not a .glb under assets/: an export lands in the project's assets/ folder", .{request.to});
            return null;
        };
    } else {
        const mapping = art.mappingFor(scratch, session.io, session.project.root, path.relative) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadSidecar => {
                const sidecar = try std.fmt.allocPrint(scratch, "{s}{s}", .{ path.relative, art.sidecar_suffix });
                var words: [newer_file.max_words]u8 = undefined;
                result.refused = if (newer_file.why(scratch, session.io, .art_export, session.project.resolve(scratch, sidecar) catch "", &words)) |why|
                    try std.fmt.allocPrint(scratch, "{s}: {s}", .{ sidecar, why })
                else
                    try std.fmt.allocPrint(scratch, "{s} is not the JSON it should be ({{\"to\": \"assets/….glb\", \"object\": \"…\"}}, or {{\"export\": false}} for a render-only file)", .{sidecar});
                return null;
            },
            error.BadTarget => {
                result.refused = try std.fmt.allocPrint(scratch, "{s}{s} names a target that is not a .glb under assets/", .{ path.relative, art.sidecar_suffix });
                return null;
            },
        };
        if (!mapping.exports) {
            result.refused = try std.fmt.allocPrint(scratch, "{s} is render-only: {s}{s} says \"export\": false, so it exports nothing; give to (assets/….glb) to export it anyway", .{ path.relative, path.relative, art.sidecar_suffix });
            return null;
        }
        target = mapping.to;
        if (object.len == 0) object = mapping.object;
    }
    result.asset_path = target;
    var environment = try Environment.init(session);
    defer environment.deinit();
    const located = switch (try requireBlender(session, scratch, environment.env)) {
        .ok => |found| found,
        .refused => |words| {
            result.refused = words;
            return null;
        },
    };
    const out_absolute = session.project.resolveForWrite(scratch, target) catch return error.IoFailed;
    if (std.fs.path.dirname(out_absolute)) |parent| Dir.cwd().createDirPath(session.io, parent) catch return error.IoFailed;
    return try launchFor(session, scratch, environment.env, located, .{
        .kind = "export",
        .script = scripts.job("export").?.source,
        .params_json = try objectParams(scratch, object),
        .file = path.absolute,
        .file_exists = true,
        .out = out_absolute,
        .lands_whole = true,
        .project_root = session.project.root,
        .budget_ms = session.blender_host.budget_ms,
    }, true);
}

/// `blender_export`'s answer: what the engine reads in the file it wrote from
/// `source`.
pub fn finishExport(session: *Session, result: *api.BlenderExportResult, source: []const u8, outcome: bridge.Outcome) error{OutOfMemory}!void {
    const scratch = result.arena.allocator();
    const target = result.asset_path;
    result.exit_code = outcome.exit_code;
    result.stderr = try scratch.dupe(u8, report.tail(outcome.stderr, 64 * 1024));
    result.milliseconds = outcome.milliseconds;
    if (!outcome.ok()) {
        result.refused = if (outcome.why().len > 0) try scratch.dupe(u8, outcome.why()) else if (outcome.exit_code == 0) try std.fmt.allocPrint(scratch, "Blender ran but {s}", .{if (outcome.stderr.len > 0 and outcome.stderr.len < 200) outcome.stderr else "the exporter answered nothing"}) else try std.fmt.allocPrint(scratch, "Blender exited with exit {d}; its output says why", .{outcome.exit_code});
        return;
    }
    // What the engine reads in it.
    const bytes = session.project.readFile(scratch, target, 512 << 20) catch {
        result.refused = try std.fmt.allocPrint(scratch, "Blender said it exported, but {s} is not there", .{target});
        return;
    };
    result.bytes = bytes.len;
    var warnings: std.ArrayList([]const u8) = .empty;
    var diag = gltf.Diag{};
    if (gltf.parse(scratch, bytes, null, &diag)) |*model| {
        defer @constCast(model).deinit();
        result.primitives = @intCast(model.primitives.len);
        result.skins = @intCast(model.skins.len);
        result.animations = @intCast(model.animations.len);
        var most: usize = 0;
        for (model.primitives) |primitive| {
            if (primitive.morph) |morph| most = @max(most, morph.targets.len);
        }
        result.morph_targets = @intCast(most);
        result.ok = true;
    } else |err| {
        try warnings.append(scratch, try std.fmt.allocPrint(scratch, "the engine cannot read {s}: {s} {s}", .{ target, @errorName(err), diag.message() }));
        result.refused = warnings.items[warnings.items.len - 1];
    }
    result.warnings = try warnings.toOwnedSlice(scratch);
    log.info("blender_export {s} -> {s}: {d} bytes, {d} primitives, {d} skins, {d} clips", .{ source, target, result.bytes, result.primitives, result.skins, result.animations });
}

test {
    _ = @import("gate23_tests.zig");
    // Swarmfall's swarmling, rebuilt from its description by a real Blender.
    _ = @import("swarmling_art_tests.zig");
    // The jobs off the frame (the editor's Blender card) and their tests.
    _ = @import("blender_background.zig");
    // Run 6: a stage's parameters, blender_stage, a script kept, render-only.
    _ = @import("blender_stage_tests.zig");
}
