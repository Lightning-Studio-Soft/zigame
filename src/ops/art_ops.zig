//! **The stage checks and `art/`'s export on save** (docs/ASSETS.md → "The art pipeline"):
//!
//! - `art_check_mesh`, `art_check_rig`, `art_check_animation` — one op,
//!   `artCheck(kind, …)`: the engine's own Blender script over the file
//!   (`src/blender/scripts/checks/`), headless with autoexec off, answering
//!   the script's JSON verbatim plus its findings as diagnostics.
//! - `onArtChanged` — the watcher's hook: a `.blend` saved under `art/` is
//!   exported to its `assets/` twin (`art.mappingFor`), so the preview
//!   hot-reloads it like any asset. Blender takes seconds, so the exports
//!   queue for one worker with its own `Io` (never the Session's
//!   single-caller one) and the frame waits for none of them (`Exporter`); a
//!   test's `synchronous_exports` runs it in place.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const blender_ops = @import("blender_ops.zig");
const watcher_mod = @import("../project/watcher.zig");
const discover = @import("../blender/discover.zig");
const scripts = @import("../blender/scripts.zig");
const bridge = @import("../blender/bridge.zig");
const report = @import("../blender/report.zig");
const art = @import("../blender/art.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const log = @import("../util/log.zig").scoped(.blender);

/// Where a check's renders go, project-relative.
pub const checks_folder = ".zigame/blender/checks";

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

fn kindName(kind: api.ArtCheckKind) []const u8 {
    return switch (kind) {
        .mesh => "check_mesh",
        .rig => "check_rig",
        .animation => "check_animation",
    };
}

/// `art_check_*`: see `api.Ops.artCheck`.
pub fn opArtCheck(ctx: *anyopaque, allocator: Allocator, kind: api.ArtCheckKind, request: api.ArtCheckRequest) api.Error!api.ArtCheckResult {
    const session = from(ctx);
    const arena = try api.newArena(allocator);
    errdefer api.freeArena(arena);
    const scratch = arena.allocator();
    var result = api.ArtCheckResult{ .arena = arena, .kind = kind };
    // A .blend a stranger committed can name images and libraries anywhere
    // on the disk (or on a server), which Blender reads even with autoexec
    // off: an untrusted project opens no .blend at all.
    if (!session.trusted) {
        result.refused = blender_ops.untrusted_sentence;
        return result;
    }
    const path = switch (try blender_ops.checkArtPath(session, scratch, request.file, true)) {
        .ok => |path| path,
        .refused => |words| {
            result.refused = words;
            return result;
        },
    };
    var environment = try blender_ops.Environment.init(session);
    defer environment.deinit();
    const located = switch (try blender_ops.requireBlender(session, scratch, environment.env)) {
        .ok => |found| found,
        .refused => |words| {
            result.refused = words;
            return result;
        },
    };
    const out_relative = try blender_ops.outputFolder(scratch, checks_folder, path.relative, @tagName(kind));
    const out_absolute = session.project.resolveForWrite(scratch, out_relative) catch return error.IoFailed;
    Dir.cwd().createDirPath(session.io, out_absolute) catch return error.IoFailed;

    const params = switch (try checkParams(scratch, request)) {
        .ok => |params| params,
        .refused => |words| {
            result.refused = words;
            return result;
        },
    };
    const outcome = blender_ops.runJob(session, scratch, environment.env, located, .{
        .kind = kindName(kind),
        .script = scripts.check(@tagName(kind)).?.source,
        .params_json = params,
        .file = path.absolute,
        .file_exists = true,
        .out = out_absolute,
        .project_root = session.project.root,
        .budget_ms = session.blender_host.budget_ms,
    }, true) catch |err| {
        log.err("art_check_{s}: {s}", .{ @tagName(kind), @errorName(err) });
        return if (err == error.OutOfMemory) error.OutOfMemory else error.IoFailed;
    };
    result.exit_code = outcome.exit_code;
    result.stderr = report.tail(outcome.stderr, 64 * 1024);
    result.milliseconds = outcome.milliseconds;
    if (outcome.exit_code != 0 or outcome.result_json == null) {
        const message = if (outcome.exit_code != 0)
            try std.fmt.allocPrint(scratch, "Blender exited with exit {d} during the {s} check: {s}", .{ outcome.exit_code, @tagName(kind), report.tail(outcome.stderr, 2000) })
        else
            try std.fmt.allocPrint(scratch, "the {s} check answered nothing", .{@tagName(kind)});
        const findings = try scratch.alloc(api.Diagnostic, 1);
        findings[0] = .{ .severity = .err, .message = message, .path = path.relative };
        result.findings = findings;
        return result;
    }
    result.report_json = outcome.result_json.?;
    const read = try report.read(scratch, result.report_json, path.relative);
    result.ok = read.ok;
    result.findings = read.findings;
    // The renders, as project-relative paths under the check's folder.
    const renders = try scratch.alloc([]const u8, read.renders.len);
    for (read.renders, renders) |name, *slot| {
        slot.* = try std.fmt.allocPrint(scratch, "{s}/{s}", .{ out_relative, std.fs.path.basename(name) });
    }
    result.renders = renders;
    log.info("art_check_{s} on {s}: {s}, {d} finding(s)", .{ @tagName(kind), path.relative, if (read.ok) "ok" else "not ok", read.findings.len });
    return result;
}

/// The check script's `zigame.params`.
/// The check's `params.json`: the request's fields, then its `params_json`
/// object's, which win (a refusal when it is not an object).
pub fn checkParams(scratch: Allocator, request: api.ArtCheckRequest) error{OutOfMemory}!union(enum) { ok: []const u8, refused: []const u8 } {
    const extra = switch (try blender_ops.checkParams(scratch, request.params_json)) {
        .ok => |text| text,
        .refused => |words| return .{ .refused = words },
    };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch, extra, .{}) catch return .{ .refused = "params must be a JSON object" };
    const given = parsed.object;
    var params: std.Io.Writer.Allocating = .init(scratch);
    var json: std.json.Stringify = .{ .writer = &params.writer };
    json.beginObject() catch return error.OutOfMemory;
    if (!given.contains("object")) {
        json.objectField("object") catch return error.OutOfMemory;
        json.write(request.object) catch return error.OutOfMemory;
    }
    if (!given.contains("triangle_budget")) {
        json.objectField("triangle_budget") catch return error.OutOfMemory;
        json.write(request.triangle_budget) catch return error.OutOfMemory;
    }
    if (!given.contains("render_poses")) {
        json.objectField("render_poses") catch return error.OutOfMemory;
        json.write(request.render_poses) catch return error.OutOfMemory;
    }
    var entries = given.iterator();
    while (entries.next()) |entry| {
        json.objectField(entry.key_ptr.*) catch return error.OutOfMemory;
        json.write(entry.value_ptr.*) catch return error.OutOfMemory;
    }
    json.endObject() catch return error.OutOfMemory;
    return .{ .ok = params.written() };
}

// ─── Export on save ─────────────────────────────────────────────────────────

/// A file under `art/` changed on disk (the watcher). A `.blend` created or
/// modified is exported to its `assets/` twin; a sidecar change, a deletion
/// or any other file is only noted.
pub fn onArtChanged(session: *Session, path: []const u8, kind: watcher_mod.Kind) void {
    if (kind == .deleted or !art.isSource(path)) {
        log.info("art {s}: {s}", .{ @tagName(kind), path });
        return;
    }
    // A cloned project's .blend is a stranger's file: Blender reads the
    // images and libraries it names even with autoexec off, so an untrusted
    // project exports nothing on its own (2026-11-18).
    if (!session.trusted) {
        log.info("art {s}: not exported (the project is not trusted)", .{path});
        return;
    }
    // A render-only `.blend` (its sidecar says `"export": false`) is left
    // alone (docs/ASSETS.md → "A render-only `.blend`").
    if (renderOnly(session, path)) {
        log.info("art {s}: render-only (its sidecar says \"export\": false), not exported", .{path});
        return;
    }
    // The comptime branch first, so a single-threaded build (the browser
    // game) never analyses the worker's spawn (the watcher's own pattern).
    if (comptime builtin.single_threaded) {
        exportNow(session, path);
    } else if (session.blender_host.synchronous_exports) {
        exportNow(session, path);
    } else {
        session.art_exporter.start(session, path);
    }
}

/// Whether `path`'s sidecar says it exports nothing.
fn renderOnly(session: *Session, path: []const u8) bool {
    var arena = std.heap.ArenaAllocator.init(session.allocator);
    defer arena.deinit();
    const mapping = art.mappingFor(arena.allocator(), session.io, session.project.root, path) catch return false;
    return !mapping.exports;
}

/// Export `path` to its twin now, on this thread, through the Session's own
/// export op; the result is one log line.
fn exportNow(session: *Session, path: []const u8) void {
    var exported = blender_ops.opBlenderExport(session, session.allocator, .{ .file = path }) catch |err| {
        log.warn("art {s}: export failed ({s})", .{ path, @errorName(err) });
        return;
    };
    defer exported.deinit();
    if (exported.ok) {
        log.info("art {s} -> {s} ({d} bytes)", .{ path, exported.asset_path, exported.bytes });
    } else {
        log.warn("art {s}: not exported: {s}", .{ path, if (exported.refused.len > 0) exported.refused else report.tail(exported.stderr, 400) });
    }
}

/// **The export worker**: `.blend` files saved under `art/` wait here and one
/// thread runs Blender on them, one after another, with its own allocator and
/// `Io` (the Session's are the owner thread's). Nothing on the owner thread
/// ever waits for an export: a merge that brought fifteen `.blend` files held
/// the editor for half a minute while each one waited for the one before it
/// (the film of 2026-12-12). A file saved again before its turn is exported
/// once. `deinit` waits for the export under way and drops the rest. Lives on
/// the Session. A single-threaded build (the browser game, which edits no
/// files) gets the no-op twin, so no thread is ever named there.
pub const Exporter = if (builtin.single_threaded) struct {
    pub fn start(self: *@This(), session: *Session, source: []const u8) void {
        _ = self;
        exportNow(session, source);
    }

    pub fn join(self: *@This()) void {
        _ = self;
    }

    pub fn stop(self: *@This()) usize {
        _ = self;
        return 0;
    }

    pub fn deinit(self: *@This()) void {
        _ = self;
    }
} else struct {
    thread: ?std.Thread = null,
    /// Guards the fields below; held for a list operation, never across Blender.
    lock: std.atomic.Mutex = .unlocked,
    /// The sources waiting their turn, project-relative, oldest first.
    waiting: std.ArrayList([]u8) = .empty,
    /// A worker is taking from `waiting`; it clears this as its last act.
    running: bool = false,
    /// The session is closing: the worker takes nothing more.
    stopped: bool = false,

    /// The waiting list, the names in it and the worker's own memory: a
    /// worker's, so never the Session's allocator.
    const gpa = std.heap.page_allocator;

    fn acquire(self: *Exporter) void {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
    }

    /// What one burst of exports runs with, found on the owner thread.
    const Worker = struct {
        exporter: *Exporter,
        project_root: []u8,
        blender_path: []u8,
        budget_ms: u32,

        fn create(exporter: *Exporter, session: *const Session, blender_path: []const u8) error{OutOfMemory}!*Worker {
            const self = try gpa.create(Worker);
            errdefer gpa.destroy(self);
            const project_root = try gpa.dupe(u8, session.project.root);
            errdefer gpa.free(project_root);
            self.* = .{
                .exporter = exporter,
                .project_root = project_root,
                .blender_path = try gpa.dupe(u8, blender_path),
                .budget_ms = session.blender_host.budget_ms,
            };
            return self;
        }

        fn destroy(self: *Worker) void {
            gpa.free(self.project_root);
            gpa.free(self.blender_path);
            gpa.destroy(self);
        }

        fn run(self: *Worker) void {
            var threaded: std.Io.Threaded = .init(gpa, .{});
            defer threaded.deinit();
            // Blender is spawned from here: without the process's own
            // environment a POSIX child gets none (no HOME, no PATH).
            blocking_io.inheritProcessEnviron(&threaded);
            const exporter = self.exporter;
            while (exporter.take()) |source| {
                defer gpa.free(source);
                var arena_state = std.heap.ArenaAllocator.init(gpa);
                defer arena_state.deinit();
                exportWith(arena_state.allocator(), threaded.io(), self.project_root, source, self.blender_path, self.budget_ms) catch |err| {
                    log.warn("art {s}: export failed ({s})", .{ source, @errorName(err) });
                };
            }
            self.destroy();
        }
    };

    /// The next source to export (the caller frees it), or null: the worker
    /// is then no longer `running` and takes nothing more.
    fn take(self: *Exporter) ?[]u8 {
        self.acquire();
        defer self.lock.unlock();
        if (self.stopped or self.waiting.items.len == 0) {
            self.running = false;
            return null;
        }
        return self.waiting.orderedRemove(0);
    }

    /// Queue `source` (project-relative); false when a worker that is already
    /// running takes it, true when the caller has one to start.
    fn queue(self: *Exporter, source: []const u8) error{OutOfMemory}!bool {
        self.acquire();
        defer self.lock.unlock();
        if (self.stopped) return false;
        for (self.waiting.items) |known| {
            if (std.mem.eql(u8, known, source)) return false;
        }
        const owned = try gpa.dupe(u8, source);
        errdefer gpa.free(owned);
        try self.waiting.append(gpa, owned);
        if (self.running) return false;
        self.running = true;
        return true;
    }

    /// Export `source` (project-relative) for `session`, after the ones that
    /// came before it. Owner thread; returns at once.
    pub fn start(self: *Exporter, session: *Session, source: []const u8) void {
        const first = self.queue(source) catch return log.warn("art {s}: not exported (out of memory)", .{source});
        if (!first) return;
        // The worker before this one has taken its last: it returns at once.
        self.join();
        // Blender is found here (a few file checks with the Session's Io);
        // its version is not asked, which would be a process on the frame.
        var arena_state = std.heap.ArenaAllocator.init(session.allocator);
        defer arena_state.deinit();
        const blender_path = findBlender(session, arena_state.allocator()) catch null orelse {
            log.warn("art {s}: not exported ({s})", .{ source, blender_ops.not_set_up_sentence });
            return self.drop();
        };
        const worker = Worker.create(self, session, blender_path) catch {
            log.warn("art {s}: not exported (out of memory)", .{source});
            return self.drop();
        };
        self.thread = std.Thread.spawn(.{}, Worker.run, .{worker}) catch |err| {
            log.warn("art {s}: export worker not started ({s}); exporting in place", .{ source, @errorName(err) });
            worker.destroy();
            self.drop();
            return exportNow(session, source);
        };
    }

    /// Forget what is waiting; no worker runs.
    fn drop(self: *Exporter) void {
        self.acquire();
        defer self.lock.unlock();
        for (self.waiting.items) |source| gpa.free(source);
        self.waiting.clearRetainingCapacity();
        self.running = false;
    }

    /// Wait until every queued export is done (a no-op when none is).
    pub fn join(self: *Exporter) void {
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
    }

    /// The session closes: the export under way finishes, the waiting ones
    /// are dropped. Answers how many, so closing can say so.
    pub fn stop(self: *Exporter) usize {
        self.acquire();
        defer self.lock.unlock();
        self.stopped = true;
        const dropped = self.waiting.items.len;
        for (self.waiting.items) |source| gpa.free(source);
        self.waiting.clearRetainingCapacity();
        return dropped;
    }

    pub fn deinit(self: *Exporter) void {
        const dropped = self.stop();
        if (dropped > 0) log.warn("closing: {d} .blend file(s) under art/ were still waiting to be exported; save them again, or run blender_export, to export them", .{dropped});
        self.join();
        self.waiting.deinit(gpa);
        self.* = undefined;
    }
};

/// The Blender this machine has (the arena's path), or null.
fn findBlender(session: *const Session, arena: Allocator) error{OutOfMemory}!?[]const u8 {
    var environment = try blender_ops.Environment.init(session);
    defer environment.deinit();
    const found = (try discover.find(arena, session.io, environment.env)) orelse return null;
    return found.path;
}

/// Export `source` in `project_root` with the Blender at `blender_path`,
/// headless, with `io` and `arena` — no Session (the worker's path; also
/// what a host without one could call).
pub fn exportWith(arena: Allocator, io: std.Io, project_root: []const u8, source: []const u8, blender_path: []const u8, budget_ms: u32) !void {
    const mapping = try art.mappingFor(arena, io, project_root, source);
    if (!mapping.exports) return;
    const absolute_source = try std.fs.path.join(arena, &.{ project_root, source });
    const out_absolute = try std.fs.path.join(arena, &.{ project_root, mapping.to });
    if (!project_mod.writableUnder(io, project_root, out_absolute) or !project_mod.writableUnder(io, project_root, absolute_source)) {
        return error.PathEscapesProject;
    }
    if (std.fs.path.dirname(out_absolute)) |parent| try Dir.cwd().createDirPath(io, parent);
    const job: bridge.Job = .{
        .kind = "export",
        .script = scripts.job("export").?.source,
        .params_json = try blender_ops.objectParams(arena, mapping.object),
        .file = absolute_source,
        .file_exists = true,
        .out = out_absolute,
        .project_root = project_root,
        .budget_ms = budget_ms,
        .waited_on_close = true,
    };
    const job_dir = try bridge.writeJob(arena, io, job);
    const outcome = try bridge.runBackground(arena, io, blender_path, job, job_dir);
    if (outcome.ok()) {
        bridge.removeJob(io, job_dir);
        log.info("art {s} -> {s}", .{ source, mapping.to });
    } else {
        log.warn("art {s}: Blender exited with exit {d}: {s}", .{ source, outcome.exit_code, report.tail(outcome.stderr, 400) });
    }
}

test {
    _ = @import("art_export_tests.zig");
}
