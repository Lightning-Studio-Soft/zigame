//! **One engine plays the copy** (`upgrade_ops.zig`; docs/PACKAGING.md →
//! "Upgrading a project"). A `Player` makes an `upgrade.Record` of a project's
//! copy; the real one, `ProgramPlayer`, starts an engine's own program with
//! the commands every zigame since 1.0.0 has, one at a time, and reads what
//! it prints:
//!
//! | what | command |
//! | --- | --- |
//! | a picture of each scene | `screenshot <copy> --out <png> --size 640x360`, with the copy's `default_scene` set to it and put back after |
//! | each screen's layout | `screen <copy> ls --json`, then `screen <copy> layout <name> --size 1280x720 --json` |
//! | the play tests | `test <copy> --json` |
//! | each `.replay` | `run <copy> --headless --replay <file> --digest` |
//! | frame time and memory | `bench <copy> --frames 120 --json`, and the most memory its process held |
//!
//! The program started is marked as one zigame started (`ZIGAME_ENGINE_LAUNCH`),
//! so it never hands the copy to another version; it is told the project is
//! trusted (`ZIGAME_TRUST=1`) only when the person trusts it. A test hands in
//! its own `Player` and starts no engine.
const std = @import("std");
const builtin = @import("builtin");
const upgrade = @import("../project/upgrade.zig");
const files_mod = @import("../project/upgrade_files.zig");
const json_patch = @import("../project/json_patch.zig");
const manifest_mod = @import("../project/manifest.zig");
const engine_store = @import("../package/engine_store.zig");
const engine_start = @import("../package/engine_store_start.zig");
const program_path = @import("../util/program_path.zig");
const child_run = @import("../util/child_run.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const log = @import("../util/log.zig").scoped(.ops);

/// What one side is asked to play.
pub const Request = struct {
    /// The engine's program, absolute.
    program: []const u8,
    /// The version it is.
    version: []const u8,
    /// The copy it plays, absolute.
    dir: []const u8,
    /// Where its pictures go, absolute.
    out: []const u8,
    /// The person trusts the project, so its own code may run.
    trusted: bool,
    /// True from another thread: stop at the next command.
    cancelled: *const std.atomic.Value(bool),
};

/// How a side plays the copy. Everything answered lives in `arena`.
pub const Player = struct {
    ctx: *anyopaque,
    recordFn: *const fn (ctx: *anyopaque, arena: Allocator, io: std.Io, request: Request) Allocator.Error!upgrade.Record,

    pub fn record(self: Player, arena: Allocator, io: std.Io, request: Request) Allocator.Error!upgrade.Record {
        return self.recordFn(self.ctx, arena, io, request);
    }
};

/// At most this many scenes are pictured; the report says when there were more.
pub const max_scenes = 40;
/// Frames the bench measures.
pub const bench_frames = "120";

/// **The engine's own program plays it.**
pub const ProgramPlayer = struct {
    pub fn player(self: *ProgramPlayer) Player {
        return .{ .ctx = self, .recordFn = recordFn };
    }

    fn recordFn(ctx: *anyopaque, arena: Allocator, io: std.Io, request: Request) Allocator.Error!upgrade.Record {
        _ = ctx;
        var engine: Engine = .{ .arena = arena, .io = io, .request = request, .environ = try environFor(arena, request) };
        Dir.cwd().createDirPath(io, request.out) catch {};
        var record: upgrade.Record = .{ .engine = request.version };
        record.pictures = try engine.pictures();
        record.screens = try engine.screens();
        record.tests = try engine.tests();
        record.replays = try engine.replays();
        record.bench = try engine.bench();
        return record;
    }
};

/// The environment the engine is started with: this one, marked.
fn environFor(arena: Allocator, request: Request) Allocator.Error!std.process.Environ.Map {
    var environ: std.process.Environ.Map = if (builtin.os.tag == .windows)
        (try program_path.childEnviron(arena)) orelse .init(arena)
    else if (std.Options.debug_threaded_io) |process_io|
        process_io.environ.process_environ.createMap(arena) catch return error.OutOfMemory
    else
        .init(arena);
    var id_buffer: [20]u8 = undefined;
    try environ.put(engine_start.launch_env, std.fmt.bufPrint(&id_buffer, "{d}", .{engine_start.ownId()}) catch unreachable);
    if (request.trusted) try environ.put("ZIGAME_TRUST", "1") else _ = environ.swapRemove("ZIGAME_TRUST");
    return environ;
}

/// What one command printed and how it ended.
pub const Ran = struct {
    ok: bool,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    /// The most memory the process held, in bytes; 0 when not known.
    peak_bytes: u64 = 0,
    /// Why it did not run or end well, in words; "" when it exited 0.
    problem: []const u8 = "",
};

const Engine = struct {
    arena: Allocator,
    io: std.Io,
    request: Request,
    environ: std.process.Environ.Map,

    fn cancelled(self: *const Engine) bool {
        return self.request.cancelled.load(.acquire);
    }

    /// `<program> <words…>`, waited for at most `seconds`.
    fn run(self: *Engine, words: []const []const u8, seconds: i64) Allocator.Error!Ran {
        if (self.cancelled()) return .{ .ok = false, .problem = "stopped" };
        const argv = try self.arena.alloc([]const u8, words.len + 1);
        argv[0] = self.request.program;
        @memcpy(argv[1..], words);
        return runProgram(self.arena, self.io, argv, self.request.dir, &self.environ, seconds);
    }

    fn pictures(self: *Engine) Allocator.Error![]const upgrade.Picture {
        const scenes = try listUnder(self.arena, self.io, self.request.dir, "scenes", ".json");
        const manifest_path = try std.fs.path.join(self.arena, &.{ self.request.dir, manifest_mod.file_name });
        const original = Dir.cwd().readFileAlloc(self.io, manifest_path, self.arena, .limited(manifest_mod.max_bytes)) catch
            return self.arena.dupe(upgrade.Picture, &.{.{ .scene = manifest_mod.file_name, .problem = "the copy has no project.json" }});
        // The copy's `project.json` as it was, whatever happens below.
        defer engine_store.writeWhole(self.arena, self.io, manifest_path, original) catch |err| log.warn("upgrade: the copy's project.json was not put back: {s}", .{@errorName(err)});
        var found: std.ArrayList(upgrade.Picture) = .empty;
        for (scenes, 0..) |scene, index| {
            if (index == max_scenes) break;
            const patch = try std.fmt.allocPrint(self.arena, "{{\"default_scene\":{f}}}", .{std.json.fmt(scene, .{})});
            const switched = json_patch.mergeBytes(self.arena, original, patch) catch {
                try found.append(self.arena, .{ .scene = scene, .problem = "project.json does not parse" });
                continue;
            };
            engine_store.writeWhole(self.arena, self.io, manifest_path, switched) catch {
                try found.append(self.arena, .{ .scene = scene, .problem = "the copy's project.json could not be written" });
                continue;
            };
            const png = try std.fmt.allocPrint(self.arena, "{s}{c}{d:0>3}.png", .{ self.request.out, std.fs.path.sep, index });
            var size_buffer: [24]u8 = undefined;
            const size = std.fmt.bufPrint(&size_buffer, "{d}x{d}", .{ upgrade.picture_size[0], upgrade.picture_size[1] }) catch unreachable;
            const ran = try self.run(&.{ "screenshot", self.request.dir, "--out", png, "--size", size }, 120);
            if (ran.ok and exists(self.io, png)) {
                try found.append(self.arena, .{ .scene = scene, .path = png });
            } else {
                try found.append(self.arena, .{ .scene = scene, .problem = if (ran.ok) "no picture was written" else ran.problem });
            }
        }
        return found.items;
    }

    fn screens(self: *Engine) Allocator.Error![]const upgrade.Screen {
        const listed = try self.run(&.{ "screen", self.request.dir, "ls", "--json" }, 60);
        if (!listed.ok) return &.{};
        const names = parseScreenNames(self.arena, listed.stdout) orelse return &.{};
        var found: std.ArrayList(upgrade.Screen) = .empty;
        var size_buffer: [24]u8 = undefined;
        const size = std.fmt.bufPrint(&size_buffer, "{d}x{d}", .{ upgrade.screen_size[0], upgrade.screen_size[1] }) catch unreachable;
        for (names) |name| {
            const laid = try self.run(&.{ "screen", self.request.dir, "layout", name, "--size", size, "--json" }, 60);
            const widgets = if (laid.ok) parseLayout(self.arena, laid.stdout) else null;
            try found.append(self.arena, if (widgets) |list|
                .{ .name = name, .widgets = list }
            else
                .{ .name = name, .problem = if (laid.ok) "its layout did not parse" else laid.problem });
        }
        return found.items;
    }

    fn tests(self: *Engine) Allocator.Error!?upgrade.Tests {
        const folder = try std.fs.path.join(self.arena, &.{ self.request.dir, "tests" });
        if (!isDir(self.io, folder)) return null;
        // A failing test ends the command with 1; what it printed is the answer.
        const ran = try self.run(&.{ "test", self.request.dir, "--json" }, 900);
        if (parseTests(self.arena, ran.stdout)) |cases| return .{ .cases = cases };
        return .{ .problem = if (ran.problem.len > 0) ran.problem else "its answer did not parse" };
    }

    fn replays(self: *Engine) Allocator.Error![]const upgrade.Replay {
        const names = try listUnder(self.arena, self.io, self.request.dir, "replays", ".replay");
        var found: std.ArrayList(upgrade.Replay) = .empty;
        for (names) |name| {
            // A replay that leaves its recording ends with 1 and still printed
            // every digest.
            const ran = try self.run(&.{ "run", self.request.dir, "--headless", "--replay", name, "--digest" }, 600);
            var replay = parseReplay(self.arena, name, ran.stdout);
            if (replay.digests.len == 0) replay.problem = if (ran.problem.len > 0) ran.problem else "it printed no digest";
            try found.append(self.arena, replay);
        }
        return found.items;
    }

    fn bench(self: *Engine) Allocator.Error!?upgrade.Bench {
        const ran = try self.run(&.{ "bench", self.request.dir, "--frames", bench_frames, "--json" }, 300);
        var result = parseBench(self.arena, ran.stdout) orelse return .{ .problem = if (ran.problem.len > 0) ran.problem else "its answer did not parse" };
        result.peak_bytes = ran.peak_bytes;
        return result;
    }
};

/// **Run one program and read what it prints**, waiting at most `seconds`.
/// A program that does not start, or is ended for taking too long, is a
/// `problem`, never an error.
pub fn runProgram(arena: Allocator, io: std.Io, argv: []const []const u8, cwd: []const u8, environ: *const std.process.Environ.Map, seconds: i64) Allocator.Error!Ran {
    // Ended with the editor when it closes (`util/child_run.zig`).
    var started = child_run.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = environ,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
        .request_resource_usage_statistics = true,
    }) catch |err| return .{ .ok = false, .problem = try std.fmt.allocPrint(arena, "{s} did not start: {s}", .{ std.fs.path.basename(argv[0]), @errorName(err) }) };
    defer started.kill(io);
    var buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var reader: std.Io.File.MultiReader = undefined;
    reader.init(arena, io, buffer.toStreams(), &.{ started.child.stdout.?, started.child.stderr.? });
    defer reader.deinit();
    const timeout: std.Io.Timeout = (std.Io.Timeout{ .duration = .{ .raw = .fromSeconds(seconds), .clock = .awake } }).toDeadline(io);
    while (reader.fill(64, timeout)) |_| {} else |err| switch (err) {
        error.EndOfStream => {},
        error.Timeout => return .{ .ok = false, .problem = try std.fmt.allocPrint(arena, "it took longer than {d} s and was stopped", .{seconds}) },
        else => return .{ .ok = false, .problem = try std.fmt.allocPrint(arena, "its output could not be read: {s}", .{@errorName(err)}) },
    }
    const term = started.wait(io) catch |err| return .{ .ok = false, .problem = try std.fmt.allocPrint(arena, "it could not be waited for: {s}", .{@errorName(err)}) };
    const stdout = reader.toOwnedSlice(0) catch return error.OutOfMemory;
    const stderr = reader.toOwnedSlice(1) catch return error.OutOfMemory;
    const peak: u64 = started.child.resource_usage_statistics.getMaxRss() orelse 0;
    const ok = term == .exited and term.exited == 0;
    return .{
        .ok = ok,
        .stdout = stdout,
        .stderr = stderr,
        .peak_bytes = peak,
        .problem = if (ok) "" else try lastWords(arena, term, stdout, stderr),
    };
}

/// The last line it printed, with how it ended: what a person reads first.
fn lastWords(arena: Allocator, term: std.process.Child.Term, stdout: []const u8, stderr: []const u8) Allocator.Error![]const u8 {
    const text = std.mem.trim(u8, if (std.mem.trim(u8, stderr, " \r\n\t").len > 0) stderr else stdout, " \r\n\t");
    const line = if (std.mem.lastIndexOfScalar(u8, text, '\n')) |at| std.mem.trim(u8, text[at + 1 ..], " \r\t") else text;
    const ended = switch (term) {
        .exited => |code| try std.fmt.allocPrint(arena, "exited {d}", .{code}),
        .signal => |signal| try std.fmt.allocPrint(arena, "ended by signal {d}", .{@backingInt(signal)}),
        else => "ended",
    };
    if (line.len == 0) return ended;
    return std.fmt.allocPrint(arena, "{s} ({s})", .{ line[0..@min(line.len, 300)], ended });
}

/// Every file under `<root>/<folder>` ending in `suffix`, project-relative
/// with `/`, sorted. Lives in `arena`.
pub fn listUnder(arena: Allocator, io: std.Io, root: []const u8, folder: []const u8, suffix: []const u8) Allocator.Error![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    const listed = files_mod.files(arena, io, root) catch return found.items;
    for (listed) |file| {
        if (!std.mem.startsWith(u8, file.path, folder) or file.path.len <= folder.len or file.path[folder.len] != '/') continue;
        if (!std.mem.endsWith(u8, file.path, suffix)) continue;
        try found.append(arena, file.path);
    }
    return found.items;
}

fn exists(io: std.Io, path: []const u8) bool {
    _ = Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

fn isDir(io: std.Io, path: []const u8) bool {
    const stat = Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .directory;
}

// ─── Reading what 1.0.0's commands print ─────────────────────────────────

/// `screen <dir> ls --json`: the names, in its order.
pub fn parseScreenNames(arena: Allocator, text: []const u8) ?[]const []const u8 {
    const Row = struct { name: []const u8 };
    const rows = std.json.parseFromSliceLeaky([]const Row, arena, std.mem.trim(u8, text, " \r\n\t"), .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return null;
    const names = arena.alloc([]const u8, rows.len) catch return null;
    for (rows, names) |row, *name| name.* = row.name;
    return names;
}

/// `screen <dir> layout <name> --json`: its widgets.
pub fn parseLayout(arena: Allocator, text: []const u8) ?[]const upgrade.Widget {
    const Laid = struct {
        widgets: []const struct {
            entity: u64 = 0,
            kind: []const u8 = "",
            name: []const u8 = "",
            rect: [4]f64 = .{ 0, 0, 0, 0 },
            text: []const u8 = "",
        },
    };
    const laid = std.json.parseFromSliceLeaky(Laid, arena, std.mem.trim(u8, text, " \r\n\t"), .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return null;
    const widgets = arena.alloc(upgrade.Widget, laid.widgets.len) catch return null;
    for (laid.widgets, widgets) |from, *widget| widget.* = .{
        .entity = from.entity,
        .kind = from.kind,
        .name = from.name,
        .x = from.rect[0],
        .y = from.rect[1],
        .width = from.rect[2],
        .height = from.rect[3],
        .text = from.text,
    };
    return widgets;
}

/// `test <dir> --json`: its cases.
pub fn parseTests(arena: Allocator, text: []const u8) ?[]const upgrade.Case {
    const Run = struct {
        cases: []const struct {
            name: []const u8,
            file: []const u8 = "",
            outcome: []const u8,
            message: []const u8 = "",
        },
    };
    // Anything printed before the answer (a build's words) is skipped.
    const start = std.mem.indexOfScalar(u8, text, '{') orelse return null;
    const run = std.json.parseFromSliceLeaky(Run, arena, std.mem.trim(u8, text[start..], " \r\n\t"), .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return null;
    const cases = arena.alloc(upgrade.Case, run.cases.len) catch return null;
    for (run.cases, cases) |from, *case| case.* = .{
        .name = from.name,
        .file = from.file,
        .outcome = std.meta.stringToEnum(upgrade.Outcome, from.outcome) orelse .failed,
        .message = from.message,
    };
    return cases;
}

/// `run <dir> --headless --replay <file> --digest`: a `<frame> <hex>` line
/// per frame, then `frame N: digest …, the recording says …` when it left
/// the recording.
pub fn parseReplay(arena: Allocator, name: []const u8, text: []const u8) upgrade.Replay {
    var digests: std.ArrayList(u64) = .empty;
    var replay: upgrade.Replay = .{ .name = name };
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (std.mem.startsWith(u8, line, "frame ")) {
            const rest = line["frame ".len..];
            const end = std.mem.indexOfScalar(u8, rest, ':') orelse continue;
            if (std.mem.indexOf(u8, rest, "the recording says") == null) continue;
            replay.left_recording = std.fmt.parseInt(u64, rest[0..end], 10) catch null;
            continue;
        }
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const frame = std.fmt.parseInt(u64, line[0..space], 10) catch continue;
        const digest = std.fmt.parseInt(u64, line[space + 1 ..], 16) catch continue;
        if (frame != digests.items.len) continue;
        digests.append(arena, digest) catch break;
    }
    replay.digests = digests.items;
    replay.frames = digests.items.len;
    return replay;
}

/// `bench <dir> --json`.
pub fn parseBench(arena: Allocator, text: []const u8) ?upgrade.Bench {
    const Answer = struct { frames: u64 = 0, ms_per_frame: f64 = 0, worst_frame_ms: f64 = 0 };
    const start = std.mem.indexOfScalar(u8, text, '{') orelse return null;
    const answer = std.json.parseFromSliceLeaky(Answer, arena, std.mem.trim(u8, text[start..], " \r\n\t"), .{ .ignore_unknown_fields = true }) catch return null;
    return .{ .frames = answer.frames, .ms_per_frame = answer.ms_per_frame, .worst_frame_ms = answer.worst_frame_ms };
}

test {
    _ = @import("upgrade_ops_play_tests.zig");
}
