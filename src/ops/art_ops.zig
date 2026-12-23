//! **The stage checks and `art/`'s export on save** (docs/ASSETS.md → "The art pipeline"):
//!
//! - `art_check_mesh`, `art_check_rig`, `art_check_animation` — one op,
//!   `artCheck(kind, …)`: the engine's own Blender script over the file
//!   (`src/blender/scripts/checks/`), headless with autoexec off, answering
//!   the script's JSON verbatim plus its findings as diagnostics.
//! - `onArtChanged` — the watcher's hook: a `.blend` saved under `art/` is
//!   exported to its `assets/` twin (`art.mappingFor`), so the preview
//!   hot-reloads it like any asset. Blender takes seconds, so an export joins
//!   the agent's jobs (`blender_background.Jobs`): beside each other, and the
//!   frame waits for none of them; a test's `synchronous_exports` runs it in
//!   place.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const blender_ops = @import("blender_ops.zig");
const watcher_mod = @import("../project/watcher.zig");
const scripts = @import("../blender/scripts.zig");
const bridge = @import("../blender/bridge.zig");
const report = @import("../blender/report.zig");
const art = @import("../blender/art.zig");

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

/// `art_check_*`: see `api.Ops.artCheck`. In three halves, as the ops of
/// `blender_ops.zig` are: the plan, Blender, the answer.
pub fn opArtCheck(ctx: *anyopaque, allocator: Allocator, kind: api.ArtCheckKind, request: api.ArtCheckRequest) api.Error!api.ArtCheckResult {
    const session = from(ctx);
    const arena = try api.newArena(allocator);
    errdefer api.freeArena(arena);
    var result = api.ArtCheckResult{ .arena = arena, .kind = kind };
    session.blender_jobs.finishFor(session, request.file);
    const launch = (try planCheck(session, arena.allocator(), request, &result)) orelse return result;
    const outcome = blender_ops.runLaunch(arena.allocator(), session.io, launch) catch |err| {
        log.err("art_check_{s}: {s}", .{ @tagName(kind), @errorName(err) });
        return if (err == error.OutOfMemory) error.OutOfMemory else error.IoFailed;
    };
    try finishCheck(&result, request, outcome);
    return result;
}

/// A check up to Blender: the file, the check's folder, its parameters. Null
/// when `result` says why not.
pub fn planCheck(session: *ops_mod.Session, scratch: Allocator, request: api.ArtCheckRequest, result: *api.ArtCheckResult) api.Error!?blender_ops.Launch {
    const kind = result.kind;
    // A .blend a stranger committed can name images and libraries anywhere
    // on the disk (or on a server), which Blender reads even with autoexec
    // off: an untrusted project opens no .blend at all.
    if (!session.trusted) {
        result.refused = blender_ops.untrusted_sentence;
        return null;
    }
    const path = switch (try blender_ops.checkArtPath(session, scratch, request.file, true)) {
        .ok => |path| path,
        .refused => |words| {
            result.refused = words;
            return null;
        },
    };
    var environment = try blender_ops.Environment.init(session);
    defer environment.deinit();
    const located = switch (try blender_ops.requireBlender(session, scratch, environment.env)) {
        .ok => |found| found,
        .refused => |words| {
            result.refused = words;
            return null;
        },
    };
    const out_relative = try blender_ops.outputFolder(scratch, checks_folder, path.relative, @tagName(kind));
    const out_absolute = session.project.resolveForWrite(scratch, out_relative) catch return error.IoFailed;
    Dir.cwd().createDirPath(session.io, out_absolute) catch return error.IoFailed;

    const params = switch (try checkParams(scratch, request)) {
        .ok => |params| params,
        .refused => |words| {
            result.refused = words;
            return null;
        },
    };
    return try blender_ops.launchFor(session, scratch, environment.env, located, .{
        .kind = kindName(kind),
        .script = scripts.check(@tagName(kind)).?.source,
        .params_json = params,
        .file = path.absolute,
        .file_exists = true,
        .out = out_absolute,
        .project_root = session.project.root,
        .budget_ms = session.blender_host.budget_ms,
    }, true);
}

/// A check's answer from what Blender did, its words copied into the answer's
/// arena (a worker's outcome is freed after).
pub fn finishCheck(result: *api.ArtCheckResult, request: api.ArtCheckRequest, outcome: bridge.Outcome) error{OutOfMemory}!void {
    const scratch = result.arena.allocator();
    const kind = result.kind;
    const file = try scratch.dupe(u8, request.file);
    std.mem.replaceScalar(u8, file, '\\', '/');
    result.exit_code = outcome.exit_code;
    result.stderr = try scratch.dupe(u8, report.tail(outcome.stderr, 64 * 1024));
    result.milliseconds = outcome.milliseconds;
    if (outcome.why().len > 0) {
        result.refused = try scratch.dupe(u8, outcome.why());
        return;
    }
    if (outcome.exit_code != 0 or outcome.result_json == null) {
        const message = if (outcome.exit_code != 0)
            try std.fmt.allocPrint(scratch, "Blender exited with exit {d} during the {s} check: {s}", .{ outcome.exit_code, @tagName(kind), report.tail(outcome.stderr, 2000) })
        else
            try std.fmt.allocPrint(scratch, "the {s} check answered nothing", .{@tagName(kind)});
        const findings = try scratch.alloc(api.Diagnostic, 1);
        findings[0] = .{ .severity = .err, .message = message, .path = file };
        result.findings = findings;
        return;
    }
    result.report_json = try scratch.dupe(u8, outcome.result_json.?);
    const read = try report.read(scratch, result.report_json, file);
    result.ok = read.ok;
    result.findings = read.findings;
    // The renders, as project-relative paths under the check's folder.
    const out_relative = try blender_ops.outputFolder(scratch, checks_folder, file, @tagName(kind));
    const renders = try scratch.alloc([]const u8, read.renders.len);
    for (read.renders, renders) |name, *slot| {
        slot.* = try std.fmt.allocPrint(scratch, "{s}/{s}", .{ out_relative, std.fs.path.basename(name) });
    }
    result.renders = renders;
    log.info("art_check_{s} on {s}: {s}, {d} finding(s)", .{ @tagName(kind), file, if (read.ok) "ok" else "not ok", read.findings.len });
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
    if (session.blender_host.synchronous_exports) return exportNow(session, path);
    session.blender_jobs.artChanged(session, path);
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

test {
    _ = @import("art_export_tests.zig");
}
