//! The `zigame` command runner's shared half: how a command opens its project (trusted only once
//! the person says so, loaded or not) and the words it prints for a refusal. Split out of
//! `commands.zig`, whose `execute` dispatches here; each command opens a `Session`, calls an op or
//! two, prints the result and exits.
const std = @import("std");
const args_mod = @import("args.zig");
const api = @import("../ops/api.zig");
const picture_errors = @import("../ops/picture_errors.zig");
const ops_mod = @import("../ops/ops.zig");
const commands = @import("commands.zig");
const harness = @import("../harness/harness.zig");
const manifest_mod = @import("../project/manifest.zig");
const trusted_projects = @import("../editor/trusted_projects.zig");
const trust_open = @import("trust_open.zig");
const scene_guard = @import("../ops/scene_guard.zig");
const newer_file = @import("../project/newer_file.zig");
const project_mod = @import("../project/project.zig");
const cut_off = @import("../history/cut_off.zig");

const Session = ops_mod.Session;
const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;
const exit_failure = commands.exit_failure;

/// `"a,b,c"` as a list of names, or null when the flag was not given (which is
/// what leaves that source's bindings alone). An empty value is an empty list:
/// `--keys ""` means "nothing on the keyboard".
pub fn splitList(arena: std.mem.Allocator, value: ?[]const u8) !?[]const []const u8 {
    const text = value orelse return null;
    var count: usize = 0;
    var counter = std.mem.splitScalar(u8, text, ',');
    while (counter.next()) |part| {
        if (std.mem.trim(u8, part, " ").len != 0) count += 1;
    }
    const out = try arena.alloc([]const u8, count);
    var index: usize = 0;
    var iter = std.mem.splitScalar(u8, text, ',');
    while (iter.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " ");
        if (trimmed.len == 0) continue;
        out[index] = trimmed;
        index += 1;
    }
    return out;
}

pub fn writeNames(out: *Writer, prefix: []const u8, names: []const []const u8) !void {
    for (names) |name| try out.print(" {s}{s}", .{ prefix, name });
}

pub fn writeJsonNames(out: *Writer, field: []const u8, names: []const []const u8) !void {
    try out.print("\"{s}\":[", .{field});
    for (names, 0..) |name, index| {
        if (index > 0) try out.writeAll(",");
        try out.print("{f}", .{std.json.fmt(name, .{})});
    }
    try out.writeAll("],");
}

/// Open the project's session or explain why not (returns null after printing).
/// A headless host: no sound device (`openSessionWith` for one that is heard).
pub fn openSession(init: std.process.Init, dir: []const u8, out: *Writer) !?*Session {
    return openSessionWith(init, dir, out, .{});
}

/// The session a command that a person hears opens: `run` in a window and
/// `sound` get the platform's sound device (`Invocation.audible`,
/// docs/AUDIO.md → "Devices"), every other command none.
pub fn audibleOptions(invocation: Invocation) Session.OpenOptions {
    return .{ .audio_host = if (invocation.audible()) .window else .headless };
}

/// `--trust` on this command line, or `ZIGAME_TRUST=1` (set once in `run`).
pub var trust_flag: bool = false;

/// `openSession` with what the command says about itself.
///
/// **Opened untrusted, then asked**:
/// a folder this user has not trusted builds and loads none of its own code
/// until the person says yes at the terminal or passed `--trust`; a script is
/// never asked and stays untrusted, with one line saying how to trust it.
pub fn openSessionWith(init: std.process.Init, dir: []const u8, out: *Writer, options: Session.OpenOptions) !?*Session {
    var untrusted = options;
    untrusted.trusted = false;
    const session = (try openSessionUntrusted(init, dir, out, untrusted)) orelse return null;
    errdefer session.deinit();
    if (options.trusted) {
        try out.flush();
        const store_file = trusted_projects.filePath(init.gpa);
        defer if (store_file) |path| init.gpa.free(path);
        const stdin_file = std.Io.File.stdin();
        const interactive = stdin_file.isTty(init.io) catch false;
        var in_buffer: [256]u8 = undefined;
        var stdin = stdin_file.readerStreaming(init.io, &in_buffer);
        var err_buffer: [1024]u8 = undefined;
        var stderr = std.Io.File.stderr().writerStreaming(init.io, &err_buffer);
        _ = try trust_open.settle(init.gpa, init.io, session, .{
            .flag = trust_flag,
            .interactive = interactive,
            .store_file = store_file,
            .reader = &stdin.interface,
            .writer = &stderr.interface,
        });
    }
    return session;
}

pub fn openSessionUntrusted(init: std.process.Init, dir: []const u8, out: *Writer, options: Session.OpenOptions) !?*Session {
    // Said on stderr, as every line of the log: an answer in JSON stays one.
    if (options.side_files orelse project_mod.sideFilesDefault()) _ = cut_off.mend(init.arena.allocator(), init.io, dir);
    return Session.openWith(init.gpa, init.io, dir, options) catch |err| switch (err) {
        error.NotAProject => {
            try out.print("zigame: not a zigame project: {s} (no {s}); create one with `zigame new <dir>`\n", .{ dir, manifest_mod.file_name });
            return null;
        },
        error.InvalidManifest => {
            try explainManifest(init, dir, out);
            return null;
        },
        error.FileNotFound, error.NotDir => {
            try out.print("zigame: no such directory: {s}\n", .{dir});
            return null;
        },
        else => return err,
    };
}

/// **A refused `project.json`, with the line to fix**, in the same
/// `path:line:column: error: message` shape `check` prints, then what it
/// stops. Falls back to the old one-liner when the file cannot be read again.
pub fn explainManifest(init: std.process.Init, dir: []const u8, out: *Writer) !void {
    const arena = init.arena.allocator();
    const path = try std.fs.path.join(arena, &.{ dir, manifest_mod.file_name });
    const bytes = std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(manifest_mod.max_bytes)) catch {
        try out.print("zigame: {s}/{s} is not a valid manifest\n", .{ dir, manifest_mod.file_name });
        return;
    };
    const problem = (try manifest_mod.diagnose(arena, bytes)) orelse {
        try out.print("zigame: {s}/{s} is not a valid manifest\n", .{ dir, manifest_mod.file_name });
        return;
    };
    try out.print("{s}:{d}:{d}: error: {s}\n", .{ manifest_mod.file_name, problem.line, problem.column, problem.message });
    try out.print("zigame: {s}/{s} is not a valid manifest; fix the line above (the project cannot open until it parses)\n", .{ dir, manifest_mod.file_name });
}

/// Open the session and load its default scene (a load failure is reported and
/// leaves the world empty).
pub fn openLoaded(init: std.process.Init, dir: []const u8, out: *Writer) !?*Session {
    return openLoadedWith(init, dir, out, .{});
}

/// `openLoaded` for a command that plays, pictures or edits the start scene:
/// one that did not load is the end of the command (null, after saying why),
/// never an empty world to work on.
pub fn openScene(init: std.process.Init, dir: []const u8, out: *Writer) !?*Session {
    return openSceneWith(init, dir, out, .{});
}

/// `openScene` with what the command says about itself.
pub fn openSceneWith(init: std.process.Init, dir: []const u8, out: *Writer, options: Session.OpenOptions) !?*Session {
    const session = (try openSessionWith(init, dir, out, options)) orelse return null;
    errdefer session.deinit();
    if (try startSceneLoads(session, out)) return session;
    session.deinit();
    return null;
}

/// Load the start scene; false after saying why it did not.
pub fn startSceneLoads(session: *Session, out: *Writer) !bool {
    session.loadDefaultScene() catch |err| {
        try out.print("zigame: {s} did not load ({s}); see the log above. Nothing was changed\n", .{ session.project.defaultScenePath(), @errorName(err) });
        var buffer: [192]u8 = undefined;
        if (scene_guard.newerEngineNote(session.project.manifest().engine, &buffer)) |note| try out.print("zigame: this project was {s}\n", .{note});
        return false;
    };
    return true;
}

test "a command on the start scene ends when it does not load, and says a newer zigame made it" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    {
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Newer", .{ .git = false });
        defer project.deinit();
        try project.setManifestKey(allocator, "engine", "\"99.1.0\"");
        try project.writeFile(project.defaultScenePath(), "{\"zigame_scene\":2,\"entities\":[]}");
    }
    const session = try Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    var said = Writer.Allocating.init(allocator);
    defer said.deinit();
    try std.testing.expect(!try startSceneLoads(session, &said.writer));
    try std.testing.expect(std.mem.indexOf(u8, said.written(), "did not load") != null);
    try std.testing.expect(std.mem.indexOf(u8, said.written(), "99.1.0") != null);
}

/// `openLoaded` with what the command says about itself.
pub fn openLoadedWith(init: std.process.Init, dir: []const u8, out: *Writer, options: Session.OpenOptions) !?*Session {
    const session = (try openSessionWith(init, dir, out, options)) orelse return null;
    session.loadDefaultScene() catch |err| {
        try out.print("zigame: default scene {s} not loaded ({s}); see the log above\n", .{ session.project.defaultScenePath(), @errorName(err) });
    };
    return session;
}

/// One `path:line: severity: message` line (shared by `check` and `build`).
pub fn printDiagnostic(out: *Writer, diagnostic: api.Diagnostic) !void {
    if (diagnostic.path) |path| {
        try out.print("{s}:", .{path});
        if (diagnostic.line) |line| try out.print("{d}:", .{line});
        try out.writeByte(' ');
    }
    try out.print("{s}: {s}\n", .{ severityName(diagnostic.severity), diagnostic.message });
}

pub fn severityName(severity: api.Severity) []const u8 {
    return switch (severity) {
        .err => "error",
        .warn => "warning",
        .info => "info",
    };
}

pub fn parseEntity(text: []const u8, out: *Writer) !?api.Entity {
    return std.fmt.parseInt(api.Entity, text, 10) catch {
        try out.print("zigame: entity id must be a number, got \"{s}\"\n", .{text});
        return null;
    };
}

pub fn describeOpsError(err: api.Error, out: *Writer) !u8 {
    const text: []const u8 = switch (err) {
        error.PlayInProgress => "stop the preview before applying project simulation or audio settings",
        error.NotFound => "not found (entity, component, scene or file)",
        error.InvalidComponent => "unknown component name (see `zigame schema <dir>`)",
        error.InvalidField => "a field or setting is not valid (the log above says which, and why)",
        error.InvalidJson => "malformed JSON",
        error.NewerFile => "a newer zigame wrote that file (see the log above); it is left as it is",
        error.IoFailed => "file system failure (see the log above)",
        error.NotSupported => "not supported by this host",
        error.RenderFailed => "render failed",
        error.CardRefused => picture_errors.refused,
        error.GitFailed => "git failed (see the log above)",
        error.OutOfMemory => "out of memory",
    };
    try out.print("zigame: {s}\n", .{text});
    return exit_failure;
}

/// An output flag's path by the one rule every run and bench output follows —
/// absolute as given, relative under the project, never `..` out of it
/// (docs/TESTING.md -> "Where output files go") — or null after saying why not.
pub fn outputPath(arena: std.mem.Allocator, project_root: []const u8, flag: []const u8, path: []const u8, out: *Writer) !?[]const u8 {
    return harness.output_file.resolvePath(arena, project_root, path) catch |err| switch (err) {
        error.PathEscapesProject => {
            try out.print("zigame: {s} {s} climbs out of the project with `..`; give an absolute path to write outside it\n", .{ flag, path });
            return null;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
}

/// `outputPath` of a recording. Null (having said why) when a newer zigame's
/// recording is there: it is left as it is.
pub fn recordingPath(arena: std.mem.Allocator, io: std.Io, project_root: []const u8, path: []const u8, out: *Writer) !?[]const u8 {
    const absolute = (try outputPath(arena, project_root, "--record", path, out)) orelse return null;
    var words: [newer_file.max_words]u8 = undefined;
    const why = newer_file.why(arena, io, .replay, absolute, &words) orelse return absolute;
    try out.print("zigame: --record {s}: {s}\n", .{ path, why });
    return null;
}

test "a recording is not made over one a newer zigame made, and that is said before the run" {
    const allocator = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "newer.replay", .data = "{\"zigame_replay\":7}\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "own.replay", .data = "{\"zigame_replay\":1}\n" });
    var said = Writer.Allocating.init(allocator);
    defer said.deinit();
    for ([_][]const u8{ "own.replay", "none.replay" }) |path| {
        try std.testing.expect(try recordingPath(arena.allocator(), std.testing.io, root, path, &said.writer) != null);
    }
    try std.testing.expectEqualStrings("", said.written());
    try std.testing.expect(try recordingPath(arena.allocator(), std.testing.io, root, "newer.replay", &said.writer) == null);
    try std.testing.expect(std.mem.indexOf(u8, said.written(), "--record newer.replay: a newer zigame wrote this replay (its zigame_replay is 7") != null);
}

/// The seven characters everything shows instead of a sha.
pub fn shortSha(sha: []const u8) []const u8 {
    return sha[0..@min(sha.len, 7)];
}
